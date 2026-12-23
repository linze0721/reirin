//! Window-local file navigation. The daemon supplies both native directory rows and
//! indexed search matches; nothing here resolves or reads a workspace path locally.

use std::collections::{BTreeMap, BTreeSet};
use std::time::{Duration, Instant};

use rune::{El, Icon, TextEdit, Tx, edit_access, el, icon, row, text};
use rune_kit::shell::Sidebar;
use rune_kit::{Kit, TextInput, glyphs};
use serde_json::{Value, json};

use super::paper::{self, IconButton, Size, Variant};
use crate::app::{Action, State};
use crate::theme::Paper;

pub(crate) const METHOD: &str = "_reirin/complete";
const LIMIT: usize = 64; // Host file_index.max_search_results; the method has no pagination.
const POLL: Duration = Duration::from_millis(75);
const DEBOUNCE: Duration = Duration::from_millis(140);

static FILE: Icon = Icon {
    name: "reirin-explorer-file",
    view: 16.0,
    body: r#"<path d="M4 2.5h5l3 3v8H4zM9 2.5v3h3" stroke="currentColor" stroke-width="1.2" stroke-linejoin="round" fill="none"/>"#,
};

/// Use the picker's open quoted token grammar. The caret is at the end of the query,
/// so a closing quote would make the host treat it as literal search text instead.
fn marked_query(path: &str) -> String {
    let mut query = String::from("@\"");
    for c in path.chars() {
        if matches!(c, '\\' | '"') {
            query.push('\\');
        }
        query.push(c);
    }
    query
}

/// Paths are the daemon's labels, prefixed by `./` since the root query. Never join
/// with a local Path: the daemon may be on another machine, with a different OS.
fn directory_query(path: &str) -> String {
    debug_assert!(path.is_empty() || path.starts_with("./"));
    marked_query(if path.is_empty() { "./" } else { path })
}

/// Any slash makes the host take the explicit-path route instead of searching the index.
/// Accept pasted paths by looking up their last component, never as a directory query.
fn filter_term(input: &str) -> Option<&str> {
    let term = input
        .trim()
        .trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()?
        .trim();
    (!matches!(term, "" | "." | ".." | "~") && !term.chars().any(char::is_control)).then_some(term)
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Query {
    Directory(String),
    Indexed(String), // Empty for the generation/readiness probe, not shown as search results.
}

#[derive(Debug)]
pub(crate) struct Request {
    pub(crate) session: String,
    serial: u64,
    query: Query,
    refresh: bool,
}

impl Request {
    pub(crate) fn params(&self) -> Value {
        let query = match &self.query {
            Query::Directory(path) => directory_query(path),
            Query::Indexed(term) if term.is_empty() => String::new(),
            Query::Indexed(term) => marked_query(term),
        };
        json!({ "session_id": self.session, "kind": "file", "query": query, "limit": LIMIT,
                "refresh": self.refresh })
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Entry {
    label: String,
    target: Target,
}

#[derive(Debug, PartialEq, Eq)]
enum Target {
    Directory(String),
    Mention(String),
}

impl Entry {
    fn from_wire(value: &Value) -> Option<Self> {
        let label = value["label"].as_str().filter(|label| !label.is_empty())?;
        let target = match value["detail"].as_str()? {
            "directory" => Target::Directory(format!("{label}/")),
            "file" => Target::Mention(
                value["insert"]
                    .as_str()
                    .filter(|mention| mention.starts_with('@'))?
                    .to_owned(),
            ),
            _ => return None,
        };
        Some(Self {
            label: label.to_owned(),
            target,
        })
    }

    fn directory_path(&self) -> Option<&str> {
        match &self.target {
            Target::Directory(path) => Some(path),
            Target::Mention(_) => None,
        }
    }
}

#[derive(Default)]
struct Listing {
    rows: Vec<Entry>,
    loading: bool,
    unavailable: bool,
    retry_at: Option<Instant>,
    limited: bool,
}

impl Listing {
    fn update(&mut self, query: &Query, value: Option<&Value>, now: Instant) {
        let Some(value) = value.filter(|v| {
            v["indexed"].as_bool() == Some(matches!(query, Query::Indexed(_)))
                && v["items"].is_array()
        }) else {
            *self = Self {
                unavailable: true,
                ..Self::default()
            };
            return;
        };
        self.loading = value["loading"] == true;
        self.unavailable = value["unavailable"] == true;
        self.retry_at = self.loading.then_some(now + POLL);
        self.limited = value["items"]
            .as_array()
            .is_some_and(|rows| rows.len() == LIMIT);
        if self.unavailable {
            self.rows.clear();
            return;
        }
        let mut rows: Vec<_> = value["items"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Entry::from_wire)
            .filter(|entry| match query {
                Query::Indexed(_) => entry.directory_path().is_none(),
                Query::Directory(path) => {
                    let prefix = if path.is_empty() { "./" } else { path };
                    entry
                        .label
                        .strip_prefix(prefix)
                        .is_some_and(|name| !matches!(name, "" | "." | "..") && !name.contains('/'))
                }
            })
            .collect();
        if matches!(query, Query::Directory(_)) {
            rows.sort_unstable_by(|a, b| {
                b.directory_path()
                    .is_some()
                    .cmp(&a.directory_path().is_some())
                    .then(a.label.cmp(&b.label))
            });
        }
        // Loading can publish a partial list. Keep the last rows if the readiness poll
        // returns none; a settled empty reply always replaces them.
        if !self.loading || !rows.is_empty() {
            self.rows = rows;
        }
    }

    fn needs_request(&self, now: Instant, wake: &mut Option<Instant>) -> bool {
        self.retry_at.is_some_and(|at| due(at, now, wake))
    }
}

fn due(at: Instant, now: Instant, wake: &mut Option<Instant>) -> bool {
    if at <= now {
        return true;
    }
    *wake = Some(wake.map_or(at, |earlier| earlier.min(at)));
    false
}

#[derive(Default)]
struct Tree {
    workspace: String,
    expanded: BTreeSet<String>,
    directories: BTreeMap<String, Listing>,
    filter: TextEdit,
    matches: Option<(String, Listing)>,
    filter_due: Option<Instant>,
    generation: Option<u64>,
    probe: Option<Listing>,
    refresh: bool,
    pending: Option<u64>,
}

impl Tree {
    fn begin_episode(&mut self) {
        self.directories.clear();
        self.probe = None;
        self.matches = None;
        self.refresh = true;
        self.pending = None;
    }

    fn toggle(&mut self, path: &str) {
        if !self.expanded.remove(path) {
            self.expanded.insert(path.to_owned());
        }
    }

    fn term(&self) -> Option<&str> {
        filter_term(&self.filter.text)
    }

    fn next_directory(
        &self,
        path: &str,
        now: Instant,
        wake: &mut Option<Instant>,
    ) -> Option<Query> {
        let Some(listing) = self.directories.get(path) else {
            return Some(Query::Directory(path.into()));
        };
        if listing.needs_request(now, wake) {
            return Some(Query::Directory(path.into()));
        }
        listing
            .rows
            .iter()
            .filter_map(Entry::directory_path)
            .filter(|path| self.expanded.contains(*path))
            .find_map(|path| self.next_directory(path, now, wake))
    }

    fn next(&self, now: Instant, wake: &mut Option<Instant>) -> Option<Query> {
        if self.pending.is_some() {
            return None;
        }
        if let Some(term) = self.term() {
            if self.filter_due.is_some_and(|at| !due(at, now, wake)) {
                return None;
            }
            return self
                .matches
                .as_ref()
                .is_none_or(|(last, listing)| last != term || listing.needs_request(now, wake))
                .then(|| Query::Indexed(term.into()));
        }
        if self.filter.text.trim().is_empty()
            && let Some(query) = self.next_directory("", now, wake)
        {
            return Some(query);
        }
        // If a filter already consumed the refresh, it also handled index readiness.
        (self.refresh
            || self
                .probe
                .as_ref()
                .is_some_and(|l| l.needs_request(now, wake)))
        .then(|| Query::Indexed(String::new()))
    }

    fn apply(&mut self, request: &Request, value: Option<&Value>, now: Instant) {
        if self.pending != Some(request.serial) {
            return;
        }
        self.pending = None;
        if let Query::Indexed(term) = &request.query {
            if let Some(generation) = value
                .filter(|v| v["indexed"] == true)
                .and_then(|v| v["generation"].as_u64())
                .filter(|n| *n != 0)
                && self
                    .generation
                    .replace(generation)
                    .is_some_and(|last| last != generation)
            {
                // Explicit replies have their own per-request generation counter. Only a new
                // index publication invalidates cached directory rows, not every expansion.
                self.directories.clear();
                self.matches = None;
            }
            if term.is_empty() {
                let listing = self.probe.get_or_insert_with(Listing::default);
                listing.update(&request.query, value, now);
                listing.rows.clear(); // This is a readiness probe, not a ranked search.
            } else if self.term() == Some(term) {
                if self.matches.as_ref().is_none_or(|(last, _)| last != term) {
                    self.matches = Some((term.clone(), Listing::default()));
                }
                if let Some((_, listing)) = &mut self.matches {
                    listing.update(&request.query, value, now);
                }
            }
        } else if let Query::Directory(path) = &request.query {
            self.directories
                .entry(path.clone())
                .or_default()
                .update(&request.query, value, now);
        }
    }
}

#[derive(Default)]
pub(crate) struct Explorer {
    pub(crate) files: bool,
    visible_session: Option<String>,
    sessions: BTreeMap<String, Tree>,
    serial: u64,
}

impl Explorer {
    pub(crate) fn disconnected(&mut self) {
        self.visible_session = None;
        for tree in self.sessions.values_mut() {
            tree.begin_episode();
        }
    }

    pub(crate) fn retire(&mut self, session: &str) {
        self.sessions.remove(session);
    }

    pub(crate) fn next(
        &mut self,
        visible: bool,
        session: Option<(&str, &str)>,
        now: Instant,
        tx: &mut Tx,
    ) -> Option<Request> {
        let Some((id, workspace)) = session.filter(|_| visible && self.files) else {
            self.visible_session = None;
            return None;
        };
        let tree = self.sessions.entry(id.into()).or_default();
        if tree.workspace != workspace {
            *tree = Tree {
                workspace: workspace.into(),
                ..Tree::default()
            };
        }
        if self.visible_session.as_deref() != Some(id) {
            tree.begin_episode();
            self.visible_session = Some(id.into());
        }
        let mut wake = None;
        let query = tree.next(now, &mut wake);
        if let Some(at) = wake {
            tx.wake_after(at.saturating_duration_since(now));
        }
        let query = query?;
        let refresh = matches!(query, Query::Indexed(_)) && std::mem::take(&mut tree.refresh);
        self.serial += 1;
        tree.pending = Some(self.serial);
        Some(Request {
            session: id.to_owned(),
            serial: self.serial,
            query,
            refresh,
        })
    }

    pub(crate) fn apply(&mut self, request: &Request, value: Option<&Value>) {
        if let Some(tree) = self.sessions.get_mut(&request.session) {
            tree.apply(request, value, Instant::now());
        }
    }
}

pub(super) fn populate(s: &State, mut sidebar: Sidebar, k: &Kit, p: Paper) -> Sidebar {
    let Some(session) = &s.active else {
        return sidebar.child(message(s, k, p, "explorer.no_session"));
    };
    let tree = s.explorer.sessions.get(session);
    let root = s.snapshot()["session"]["workspace_root"].as_str();
    let Some(root) = root.filter(|root| !root.is_empty()) else {
        return sidebar.child(message(
            s,
            k,
            p,
            if s.snapshot().is_null() {
                "explorer.loading"
            } else {
                "explorer.no_workspace"
            },
        ));
    };
    let blank = TextEdit::new("");
    let edit = tree.map_or(&blank, |tree| &tree.filter);
    let id = session.clone();
    let mut input = TextInput::new(edit)
        .placeholder(s.tr("explorer.filter"))
        .label(s.tr("explorer.filter"))
        .height(28.0)
        .text_style(k.ty.ui_compact)
        .width(None)
        .on_edit(edit_access(move |s: &mut State| {
            &mut s.explorer.sessions.entry(id.clone()).or_default().filter
        }))
        .on_change(filter_changed);
    if !edit.text.is_empty() {
        input = input.trailing(
            IconButton::new(k.glyph.clear)
                .variant(Variant::Quiet)
                .size(Size::Small)
                .label(s.tr("explorer.clear_filter"))
                .on_press_tx(|s: &mut State, tx| {
                    if let Some(tree) = s
                        .active
                        .as_ref()
                        .and_then(|id| s.explorer.sessions.get_mut(id))
                    {
                        tree.filter.clear();
                    }
                    filter_changed(s, tx);
                })
                .build(k)
                .key("explorer-filter-clear"),
        );
    }
    sidebar = sidebar.header(paper::search_field(k, edit.focused, input).key("explorer-filter"));
    let folder = root
        .trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .filter(|part| !part.is_empty())
        .unwrap_or(root);
    let filtering = !edit.text.trim().is_empty();
    sidebar = sidebar.child(
        row()
            .key("explorer-workspace")
            .w_full()
            .px(8.0)
            .py(4.0)
            .gap(7.0)
            .center_y()
            .help(root.to_owned())
            .child(
                icon(
                    if filtering {
                        k.glyph.search
                    } else {
                        &glyphs::FOLDER
                    },
                    14.0,
                )
                .color(p.muted)
                .a11y_hidden(),
            )
            .child(
                text(if filtering {
                    s.tr("explorer.results")
                } else {
                    folder
                })
                .font(k.ty.small_medium)
                .color(p.secondary)
                .grow(1.0)
                .shrink()
                .min_w(0.0)
                .truncate(),
            ),
    );
    if !s.connected && !s.demo {
        return sidebar.child(message(s, k, p, "explorer.unavailable"));
    }
    let Some(tree) = tree.filter(|tree| tree.workspace == root) else {
        return sidebar.child(message(s, k, p, "explorer.loading"));
    };
    let mut rows = Vec::new();
    if filtering {
        if let Some(term) = tree.term() {
            let listing = tree
                .matches
                .as_ref()
                .filter(|(last, _)| last == term)
                .map(|(_, listing)| listing);
            listing_rows(s, k, p, tree, listing, 0, true, &mut rows);
        } else {
            rows.push(message(s, k, p, "explorer.search_name"));
        }
    } else {
        listing_rows(s, k, p, tree, tree.directories.get(""), 0, false, &mut rows);
    }
    // The source list above follows selection, but focusing a file must not insert it.
    sidebar.child(
        rune::col()
            .key("explorer-rows")
            .w_full()
            .focus_group()
            .children(rows),
    )
}

pub(super) fn demo(s: &mut State, session: &str, filtered: bool) {
    let workspace = s.snapshot()["session"]["workspace_root"]
        .as_str()
        .unwrap_or("")
        .to_owned();
    let mut tree = Tree {
        workspace,
        ..Tree::default()
    };
    tree.toggle("./docs/");
    tree.toggle("./docs/desktop/");
    if filtered {
        tree.filter.replace_text("protocol");
    }
    s.explorer.files = true;
    s.explorer.sessions.insert(session.to_owned(), tree);
}

fn filter_changed(s: &mut State, tx: &mut Tx) {
    if let Some(tree) = s
        .active
        .as_ref()
        .and_then(|id| s.explorer.sessions.get_mut(id))
    {
        let delay = if s.demo { Duration::ZERO } else { DEBOUNCE };
        tree.filter_due = Some(Instant::now() + delay);
        tree.matches = None;
        tx.wake_after(delay);
    }
}

fn message(s: &State, k: &Kit, p: Paper, key: &str) -> El {
    text(s.tr(key))
        .font(k.ty.small)
        .color(p.muted)
        .wrap()
        .w_full()
        .px(8.0)
        .py(5.0)
}

#[allow(clippy::too_many_arguments)]
fn listing_rows(
    s: &State,
    k: &Kit,
    p: Paper,
    tree: &Tree,
    listing: Option<&Listing>,
    depth: usize,
    indexed: bool,
    rows: &mut Vec<El>,
) {
    let msg = match listing {
        None => Some("explorer.loading"),
        Some(listing) if listing.loading => Some("explorer.loading"),
        Some(listing) if listing.unavailable => Some("explorer.unavailable"),
        Some(listing) if listing.rows.is_empty() => Some(if indexed {
            "explorer.no_results"
        } else {
            "explorer.empty"
        }),
        Some(listing) if listing.limited => Some("explorer.limited"),
        _ => None,
    };
    for entry in listing.into_iter().flat_map(|listing| &listing.rows) {
        let path = entry.directory_path();
        let expanded = path.is_some_and(|path| tree.expanded.contains(path));
        rows.push(file_row(s, k, p, entry, depth, expanded, indexed));
        if let Some(path) = path.filter(|_| expanded) {
            listing_rows(
                s,
                k,
                p,
                tree,
                tree.directories.get(path),
                depth + 1,
                false,
                rows,
            );
        }
    }
    if let Some(key) = msg {
        rows.push(message(s, k, p, key).pl(8.0 + 12.0 * depth.min(5) as f32));
    }
}

fn file_row(
    s: &State,
    k: &Kit,
    p: Paper,
    entry: &Entry,
    depth: usize,
    expanded: bool,
    indexed: bool,
) -> El {
    let (parent, name) = entry.label.rsplit_once('/').unwrap_or(("", &entry.label));
    let parent = (indexed && !parent.is_empty()).then_some(parent);
    let glyph = match &entry.target {
        Target::Directory(_) if expanded => &glyphs::FOLDER_OPEN,
        Target::Directory(_) => &glyphs::FOLDER,
        Target::Mention(_) => &FILE,
    };
    let gutter = if entry.directory_path().is_some() {
        icon(
            if expanded {
                k.glyph.triangle_down
            } else {
                k.glyph.triangle_right
            },
            11.0,
        )
        .color(p.muted)
    } else {
        el().size(11.0, 11.0)
    };
    let content = row()
        .grow(1.0)
        .min_w(0.0)
        .gap(6.0)
        .center_y()
        .pl(depth.min(5) as f32 * 12.0)
        .child(gutter.a11y_hidden())
        .child(
            icon(glyph, 15.0)
                .color(if expanded { p.accent } else { p.muted })
                .a11y_hidden(),
        )
        .child(
            rune::col()
                .grow(1.0)
                .shrink()
                .min_w(0.0)
                .child(
                    text(name)
                        .font(k.ty.ui_compact)
                        .color(p.text)
                        .truncate()
                        .a11y_hidden(),
                )
                .children(parent.map(|parent| {
                    text(parent)
                        .font(k.ty.small)
                        .color(p.muted)
                        .truncate_head()
                        .a11y_hidden()
                })),
        );
    let item = paper::list_row(k, false, content)
        .key(format!("explorer-entry-{}", entry.label))
        .focusable(true)
        .label(if indexed { &entry.label } else { name })
        .help(entry.label.clone());
    match &entry.target {
        Target::Directory(path) => {
            let path = path.clone();
            item.expanded(expanded).on_press(move |s: &mut State| {
                if let Some(tree) = s
                    .active
                    .as_ref()
                    .and_then(|id| s.explorer.sessions.get_mut(id))
                {
                    tree.toggle(&path);
                }
            })
        }
        Target::Mention(mention) => {
            let mention = mention.clone();
            let session = s.active.clone();
            item.description(s.tr("explorer.insert_mention"))
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    if s.active == session {
                        s.dispatch(Action::InsertFileMention(mention.clone()), tx);
                    }
                })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn result(indexed: bool, generation: u64, loading: bool, rows: &[(&str, bool)]) -> Value {
        let rows: Vec<_> = rows.iter().map(|(label, dir)| json!({
            "label": label, "insert": format!("@{label}"), "detail": if *dir { "directory" } else { "file" },
        })).collect();
        json!({"indexed":indexed,"generation":generation,"loading":loading,"unavailable":false,"items":rows})
    }

    struct Fixture {
        explorer: Explorer,
        now: Instant,
    }
    impl Fixture {
        fn new() -> Self {
            Self {
                explorer: Explorer {
                    files: true,
                    ..Explorer::default()
                },
                now: Instant::now(),
            }
        }
        fn next(&mut self) -> Option<Request> {
            self.explorer.next(
                true,
                Some(("s", "/workspace")),
                self.now,
                &mut Tx::default(),
            )
        }
        fn reply(&mut self, request: Request, value: Value) {
            self.explorer
                .sessions
                .get_mut("s")
                .unwrap()
                .apply(&request, Some(&value), self.now);
        }
        fn tree(&mut self) -> &mut Tree {
            self.explorer.sessions.get_mut("s").unwrap()
        }
    }

    #[test]
    fn native_queries_are_relative_explicit_and_preserve_literal_names() {
        assert_eq!(directory_query(""), "@\"./");
        assert_eq!(directory_query("./src/"), "@\"./src/");
        assert_eq!(
            directory_query("./資料/space \"and\\ slash/"),
            "@\"./資料/space \\\"and\\\\ slash/"
        );
    }

    #[test]
    fn expands_lazily_and_collapsing_hides_descendants_without_requerying() {
        let mut f = Fixture::new();
        let root = f.next().unwrap();
        assert_eq!(root.query, Query::Directory(String::new()));
        f.reply(
            root,
            result(false, 1, false, &[("./src", true), ("./README.md", false)]),
        );
        let probe = f.next().unwrap();
        assert!(probe.refresh);
        f.reply(probe, result(true, 7, false, &[]));
        assert!(f.next().is_none());
        f.tree().toggle("./src/");
        let src = f.next().unwrap();
        assert_eq!(src.query, Query::Directory("./src/".into()));
        assert!(!src.refresh);
        f.reply(src, result(false, 2, false, &[("./src/nested", true)]));
        f.tree().toggle("./src/nested/");
        f.tree().toggle("./src/");
        assert!(f.next().is_none());
        f.tree().toggle("./src/");
        assert_eq!(
            f.next().unwrap().query,
            Query::Directory("./src/nested/".into())
        );
    }

    #[test]
    fn changed_index_generation_reloads_visible_directories_not_expansion_state() {
        let mut f = Fixture::new();
        let root = f.next().unwrap();
        f.reply(root, result(false, 1, false, &[("./src", true)]));
        f.tree().toggle("./src/");
        let src = f.next().unwrap();
        f.reply(src, result(false, 2, false, &[]));
        let probe = f.next().unwrap();
        f.reply(probe, result(true, 7, true, &[]));
        f.now += POLL;
        let poll = f.next().unwrap();
        assert!(!poll.refresh);
        f.reply(poll, result(true, 8, false, &[]));
        let root = f.next().unwrap();
        assert_eq!(root.query, Query::Directory(String::new()));
        f.reply(root, result(false, 3, false, &[("./src", true)]));
        assert_eq!(f.next().unwrap().query, Query::Directory("./src/".into()));
    }

    #[test]
    fn indexed_filter_ignores_stale_queries_and_keeps_rows_until_publication() {
        let mut f = Fixture::new();
        let root = f.next().unwrap();
        f.reply(root, result(false, 1, false, &[("./src", true)]));
        f.tree().filter.replace_text("src/資料");
        let request = f.next().unwrap();
        assert_eq!(request.params()["query"], "@\"資料");
        assert!(request.refresh);
        f.tree().filter.replace_text("notes");
        f.reply(request, result(true, 7, false, &[("資料.md", false)]));
        assert!(f.tree().matches.is_none());
        let request = f.next().unwrap();
        assert!(!request.refresh);
        f.reply(request, result(true, 7, true, &[("notes.md", false)]));
        f.now += POLL;
        let request = f.next().unwrap();
        f.reply(request, result(true, 7, true, &[]));
        assert_eq!(
            f.tree().matches.as_ref().unwrap().1.rows[0].label,
            "notes.md"
        );
        f.now += POLL;
        let request = f.next().unwrap();
        let mut unavailable = result(true, 7, true, &[]);
        unavailable["unavailable"] = json!(true);
        f.reply(request, unavailable.clone());
        assert!(f.tree().matches.as_ref().unwrap().1.rows.is_empty());
        f.now += POLL;
        let request = f.next().unwrap();
        unavailable["loading"] = json!(false);
        f.reply(request, unavailable);
        assert!(f.next().is_none());
    }

    #[test]
    fn changing_sessions_keeps_expansion_separate_and_drops_old_episode_replies() {
        let mut f = Fixture::new();
        let old = f.next().unwrap();
        f.tree().toggle("./src/");
        let other = f
            .explorer
            .next(
                true,
                Some(("other", "/workspace")),
                f.now,
                &mut Tx::default(),
            )
            .unwrap();
        assert_eq!(other.session, "other");
        assert!(f.explorer.sessions["other"].expanded.is_empty());
        let new = f.next().unwrap();
        f.reply(old, result(false, 1, false, &[("./wrong", false)]));
        assert!(f.tree().directories.is_empty());
        f.reply(new, result(false, 2, false, &[("./src", true)]));
        assert_eq!(f.next().unwrap().query, Query::Directory("./src/".into()));
    }
}
