use rune::{Color, El, Key, KeyEvent, ScrollSpec, TextStyle, Tx, col, el, row, text};
use rune_kit::Kit;
use serde_json::{Value, json};

use super::motion;
use super::paper::{self, Button, CardTone, PillTone, Segmented, Variant};
use crate::{
    app::{Action, State},
    i18n::trf,
    theme,
};

const PAGES: [&str; 5] = [
    "crew.overview",
    "crew.fortress",
    "crew.quests",
    "crew.hall",
    "crew.cemetery",
];
/// Roster filters on the overview: everyone, those working, those waiting, those idle.
const FILTERS: [(&str, &str); 4] = [
    ("all", "crew.filter_all"),
    ("working", "crew.filter_working"),
    ("waiting", "crew.filter_waiting"),
    ("idle", "crew.filter_idle"),
];
const ROOMS: [(&str, &str); 6] = [
    ("library", "crew.archive"),
    ("planning_board", "crew.war_room"),
    ("workshop", "crew.forge"),
    ("terminal_lab", "crew.alchemy"),
    ("bullpen", "crew.barracks"),
    ("approval_desk", "crew.gatehouse"),
];

fn data(s: &State) -> &Value {
    if s.view_data["employees"].is_array() {
        &s.view_data
    } else {
        &s.snapshot()["crew"]
    }
}
fn items<'a>(v: &'a Value, key: &str) -> &'a [Value] {
    v[key].as_array().map_or(&[], Vec::as_slice)
}
fn field<'a>(s: &'a State, key: &str) -> &'a str {
    s.fields.get(key).map_or("", |edit| edit.text.as_str())
}
fn set(s: &mut State, tx: &mut Tx, key: &str, value: impl Into<String>) {
    s.dispatch(
        Action::SetField {
            key: key.into(),
            text: value.into(),
        },
        tx,
    );
    // Crew's documented Tab binding changes pages, rather than entering the shell's fields.
    tx.blur();
}
fn toggle(s: &mut State, tx: &mut Tx, key: &str) {
    let next = if field(s, key) == "true" {
        "false"
    } else {
        "true"
    };
    set(s, tx, key, next);
}
fn page(s: &State) -> usize {
    field(s, "crew:page")
        .parse::<usize>()
        .unwrap_or(1)
        .clamp(1, 5)
}
fn expanded(s: &State) -> bool {
    field(s, "crew:details") == "true"
}
fn working(e: &Value) -> bool {
    matches!(e["state"].as_str(), Some("thinking" | "tool" | "awaiting"))
}
fn on_map(e: &Value) -> bool {
    e["state"] != "off"
        && (!matches!(e["kind"].as_str(), Some("subagent_named" | "subagent_run")) || working(e))
}
fn selection<'a>(s: &State, entries: &'a [Value]) -> Option<&'a Value> {
    entries
        .iter()
        .find(|e| e["id"].as_str() == Some(field(s, "crew:selection")))
        .or_else(|| entries.first())
}
fn txt(value: &str, k: &Kit) -> El {
    text(value)
        .font(TextStyle::new(13.0, 400.0))
        .color(k.c.text_base)
        .wrap()
        .shrink()
}
fn muted(value: &str, k: &Kit) -> El {
    txt(value, k).color(k.c.text_muted)
}
fn section(value: &str, k: &Kit) -> El {
    paper::section_label(k, value)
}

fn card(k: &Kit, content: El) -> El {
    paper::card(k, CardTone::Raised, content)
        .w_full()
        .padding(12.0)
}

fn indicator(k: &Kit, label: &str, tone: PillTone) -> El {
    paper::pill(k, tone, label).role("status")
}
fn state_key(state: &str) -> &str {
    match state {
        "idle" => "crew.idle",
        "thinking" | "running" | "in_progress" | "active" => "crew.thinking",
        "tool" => "crew.tool",
        "awaiting" | "waiting" | "blocked" => "crew.awaiting",
        "failed" => "crew.failed",
        "done" | "completed" | "cleared" => "crew.done",
        "off" => "crew.off",
        "queued" => "crew.queued",
        "cancelled" => "crew.cancelled",
        "interrupted" => "crew.interrupted",
        _ => state,
    }
}
fn state_tone(state: &str) -> PillTone {
    match state {
        "failed" => PillTone::Danger,
        "awaiting" | "waiting" | "blocked" => PillTone::Warning,
        "done" | "completed" | "cleared" => PillTone::Success,
        "thinking" | "tool" | "running" | "active" | "in_progress" => PillTone::Accent,
        _ => PillTone::Neutral,
    }
}
fn room_key(id: &str) -> &str {
    ROOMS
        .iter()
        .find(|(room, _)| *room == id)
        .map_or(id, |(_, key)| *key)
}
fn class_key(e: &Value) -> &str {
    match e["kind"].as_str().unwrap_or("") {
        "main" => "crew.knight",
        "planner" => "crew.strategist",
        _ => "crew.mercenary",
    }
}
/// The plain role, for the operational views; the themed map keeps its class names.
fn role_key(e: &Value) -> &str {
    match e["kind"].as_str().unwrap_or("") {
        "main" => "crew.role_main",
        "planner" => "crew.role_planner",
        _ => "crew.role_subagent",
    }
}
fn filter_matches(filter: &str, e: &Value) -> bool {
    let state = e["state"].as_str().unwrap_or("idle");
    match filter {
        "working" => working(e) && state != "awaiting",
        "waiting" => matches!(state, "awaiting" | "waiting" | "blocked"),
        "idle" => !working(e),
        _ => true,
    }
}
fn name<'a>(s: &'a State, e: &'a Value) -> &'a str {
    e["name"]
        .as_str()
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| s.tr("crew.main"))
}
fn status(s: &State, e: &Value, k: &Kit) -> El {
    let state = e["state"].as_str().unwrap_or("idle");
    indicator(k, s.tr(state_key(state)), state_tone(state))
}
fn elapsed(v: &Value, e: &Value) -> String {
    let ms = e["elapsed_ms"].as_u64().unwrap_or_else(|| {
        let end = e["ended_ms"]
            .as_i64()
            .filter(|end| *end > 0)
            .or_else(|| v["sampled_at_ms"].as_i64())
            .unwrap_or(0);
        let start = e["started_ms"].as_i64().unwrap_or(end);
        end.saturating_sub(start).max(0) as u64
    });
    let seconds = ms / 1000;
    format!("{}:{:02}", seconds / 60, seconds % 60)
}
fn stats(s: &State, v: &Value, e: &Value) -> String {
    trf(
        &s.locale,
        "crew.metrics",
        &[
            ("elapsed", &elapsed(v, e)),
            ("steps", &e["steps"].as_u64().unwrap_or(0).to_string()),
            ("tokens", &e["tokens"].as_u64().unwrap_or(0).to_string()),
        ],
    )
}
fn choose(s: &mut State, tx: &mut Tx, id: String) {
    set(s, tx, "crew:selection", id.clone());
    if field(s, "crew:follow") != "false" {
        tx.scroll_into_view(format!("crew:actor:{id}"));
    }
}

/// Crew owns its keys while open; none of its typed input reaches the shared draft.
pub fn on_key(s: &mut State, key: &KeyEvent, tx: &mut Tx) -> bool {
    if s.surface != "crew" {
        return false;
    }
    let typed = match &key.key {
        Key::Text(t) => t.as_str(),
        _ => "",
    };
    if key.is_command('c') || typed == "q" {
        s.dispatch(Action::Surface("transcript".into()), tx);
        return true;
    }
    if matches!(key.key, Key::Escape | Key::Backspace) {
        if field(s, "crew:help") == "true" {
            set(s, tx, "crew:help", "false");
        } else if expanded(s) {
            set(s, tx, "crew:details", "false");
        } else {
            s.dispatch(Action::Surface("transcript".into()), tx);
        }
        return true;
    }
    if typed == "?" {
        toggle(s, tx, "crew:help");
        return true;
    }
    let next_page = if key.key == Key::Tab {
        Some(if key.mods.shift {
            (page(s) + 3) % 5 + 1
        } else {
            page(s) % 5 + 1
        })
    } else {
        typed.parse::<usize>().ok().filter(|p| (1..=5).contains(p))
    };
    if let Some(p) = next_page {
        set(s, tx, "crew:page", p.to_string());
        set(s, tx, "crew:selection", "");
        set(s, tx, "crew:details", "false");
        return true;
    }
    if key.key == Key::Enter || typed == " " {
        if data(s)["awaiting_user"].as_bool() == Some(true) {
            s.dispatch(Action::Surface("transcript".into()), tx);
        } else {
            toggle(s, tx, "crew:details");
        }
        return true;
    }
    if typed == "f" {
        set(s, tx, "crew:follow", "true");
        set(s, tx, "crew:pan_x", "0");
        set(s, tx, "crew:pan_y", "0");
        if let Some(e) = selection(s, items(data(s), "employees")) {
            tx.scroll_center(format!("crew:actor:{}", e["id"].as_str().unwrap_or("")));
        }
        return true;
    }
    if page(s) == 2 && matches!(typed, "w" | "a" | "s" | "d") {
        let (axis, delta) = match typed {
            "a" => ("crew:pan_x", -150),
            "d" => ("crew:pan_x", 150),
            "w" => ("crew:pan_y", -100),
            _ => ("crew:pan_y", 100),
        };
        let current = field(s, axis).parse::<i32>().unwrap_or(0);
        set(s, tx, axis, (current + delta).clamp(-600, 600).to_string());
        set(s, tx, "crew:follow", "false");
        return true;
    }
    if page(s) == 5 {
        let offset = data(s)["cemetery"]["offset"].as_u64().unwrap_or(0);
        let target = match key.key {
            Key::PageDown => data(s)["cemetery"]["next_offset"].as_u64(),
            Key::PageUp if offset > 0 => Some(offset.saturating_sub(64)),
            Key::Home if offset > 0 => Some(0),
            _ => None,
        };
        if let Some(offset) = target {
            request_cemetery(s, tx, offset);
            return true;
        }
    }
    if matches!(key.key, Key::PageUp | Key::PageDown | Key::Home | Key::End) {
        let pages = match key.key {
            Key::Home => -10000,
            Key::End => 10000,
            Key::PageUp => -1,
            _ => 1,
        };
        tx.scroll_page("crew:content", pages);
        return true;
    }
    let direction = match (&key.key, typed) {
        (Key::Left, _) | (_, "h") => Some((-1, 0)),
        (Key::Right, _) | (_, "l") => Some((1, 0)),
        (Key::Up, _) | (_, "k") => Some((0, -1)),
        (Key::Down, _) | (_, "j") => Some((0, 1)),
        _ => None,
    };
    if matches!(page(s), 3 | 4) {
        if let Some((dx, dy)) = direction {
            tx.scroll_page("crew:content", if dx + dy < 0 { -1 } else { 1 });
        }
        return true;
    }
    if direction.is_some() || typed == "n" {
        let v = data(s);
        let roster = if page(s) == 5 {
            items(&v["cemetery"], "records")
        } else {
            items(v, "employees")
        };
        let candidates: Vec<_> = roster
            .iter()
            .filter(|e| page(s) != 2 || on_map(e))
            .collect();
        if candidates.is_empty() {
            return true;
        }
        let selected = candidates
            .iter()
            .position(|e| e["id"].as_str() == Some(field(s, "crew:selection")))
            .unwrap_or(0);
        let target = if typed == "n" && page(s) <= 2 {
            (1..=candidates.len())
                .map(|offset| (selected + offset) % candidates.len())
                .find(|i| working(candidates[*i]))
                .unwrap_or(selected)
        } else if let Some((dx, dy)) = direction {
            if page(s) == 2 {
                let source = actor_position(candidates[selected], &candidates);
                candidates
                    .iter()
                    .enumerate()
                    .filter_map(|(i, e)| {
                        let p = actor_position(e, &candidates);
                        let x = p.0 - source.0;
                        let y = p.1 - source.1;
                        let forward = x * dx as f32 + y * dy as f32;
                        (i != selected && forward > 0.0)
                            .then_some((i, forward + (x * dy as f32 - y * dx as f32).abs() * 3.0))
                    })
                    .min_by(|a, b| a.1.total_cmp(&b.1))
                    .map_or(selected, |(i, _)| i)
            } else {
                let step = if dx + dy < 0 { -1 } else { 1 };
                (selected as isize + step).clamp(0, candidates.len() as isize - 1) as usize
            }
        } else {
            selected
        };
        let id = candidates[target]["id"].as_str().unwrap_or("").to_owned();
        choose(s, tx, id.clone());
        tx.scroll_into_view(format!("crew:entry:{id}"));
        return true;
    }
    true
}

fn facility(e: &Value) -> usize {
    ROOMS
        .iter()
        .position(|(id, _)| Some(*id) == e["facility"].as_str())
        .unwrap_or(4)
}

fn actor_position(e: &Value, entries: &[&Value]) -> (f32, f32) {
    let room = facility(e);
    let member = entries.iter().filter(|other| facility(other) == room);
    let ordinal = member
        .clone()
        .take_while(|other| other["id"] != e["id"])
        .count();
    let fraction = (ordinal + 1) as f32 / (member.count() + 1) as f32;
    ((room % 2) as f32 * 2.0, (room / 2) as f32 + fraction)
}

pub fn render(s: &State, k: &Kit) -> El {
    let v = data(s);
    let level = v["level"].as_u64().unwrap_or(1).to_string();
    let xp = v["xp"].as_u64().unwrap_or(0);
    let start = v["level_xp"].as_u64().unwrap_or(0);
    let next = v["next_level_xp"].as_u64();
    let fraction = next
        .map_or(1.0, |n| {
            xp.saturating_sub(start) as f32 / n.saturating_sub(start).max(1) as f32
        })
        .clamp(0.0, 1.0);
    let mut tabs = row()
        .key("crew:tabs")
        .role("tablist")
        .label(s.tr("crew.title"))
        .gap(6.0)
        .flex_wrap();
    for (i, key) in PAGES.iter().enumerate() {
        tabs = tabs.child(
            Button::new(s.tr(key))
                .variant(Variant::Quiet)
                .selected(page(s) == i + 1)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                    set(s, tx, "crew:page", (i + 1).to_string());
                    set(s, tx, "crew:selection", "");
                    set(s, tx, "crew:details", "false");
                })
                .help(s.tr("crew.help"))
                .build(k)
                .key(format!("crew:page:{}", i + 1))
                .role("tab"),
        );
    }
    let xp_label = next.map_or_else(
        || s.tr("crew.max_level").to_owned(),
        |n| {
            trf(
                &s.locale,
                "crew.xp",
                &[("xp", &xp.to_string()), ("next", &n.to_string())],
            )
        },
    );
    // Header, page tabs and the overview filter stay put; only the page body scrolls, so a
    // short window keeps its controls and loses rows to scrolling, never to clipping.
    let mut pinned = col()
        .w_full()
        .gap(10.0)
        .child(paper::page_header(
            k,
            s.tr("crew.title"),
            v["workspace_root"]
                .as_str()
                .filter(|root| !root.is_empty())
                .map(str::to_owned),
            Some(
                row()
                    .gap(12.0)
                    .center_y()
                    .child(
                        col()
                            .gap(4.0)
                            .items_end()
                            .child(
                                row()
                                    .gap(6.0)
                                    .child(
                                        txt(&trf(&s.locale, "crew.level", &[("level", &level)]), k)
                                            .font(k.ty.text_small),
                                    )
                                    .child(muted(&xp_label, k).font(k.ty.text_small)),
                            )
                            .child(
                                el().key("crew:xp")
                                    .role("progressbar")
                                    .label(xp_label)
                                    .range_value(fraction as f64, 0.0, 1.0)
                                    .h(3.0)
                                    .w(140.0)
                                    .fill(k.c.layer_02)
                                    .radius(1.5)
                                    .child(
                                        el().w_frac(fraction)
                                            .h(3.0)
                                            .radius(1.5)
                                            .fill(k.c.text_muted),
                                    ),
                            ),
                    )
                    .child(
                        Button::new(s.tr("common.close"))
                            .variant(Variant::Ghost)
                            .on_press_tx(|s: &mut State, tx: &mut Tx| {
                                s.dispatch(Action::Surface("transcript".into()), tx)
                            })
                            .build(k)
                            .key("crew:close"),
                    ),
            ),
        ))
        .child(tabs)
        .child(paper::hairline_h(k));
    if page(s) == 1 {
        pinned = pinned.child(roster_filter(s, k, v));
    }
    let mut scrolled = col().w_full().gap(12.0).pb(16.0);
    if v["awaiting_user"].as_bool() == Some(true) {
        scrolled = scrolled.child(
            Button::new(s.tr("crew.awaiting"))
                .variant(Variant::Ghost)
                .on_press_tx(|s: &mut State, tx: &mut Tx| {
                    s.dispatch(Action::Surface("transcript".into()), tx)
                })
                .build(k)
                .key("crew:awaiting")
                .role("alert")
                .self_start(),
        );
    }
    if field(s, "crew:help") == "true" {
        scrolled = scrolled.child(
            paper::callout(k, PillTone::Neutral, None, txt(s.tr("crew.help"), k)).key("crew:help"),
        );
    }
    scrolled = scrolled.child(match page(s) {
        1 => overview(s, k, v),
        2 => fortress(s, k, v),
        3 => quests(s, k, v),
        4 => hall(s, k, v),
        _ => cemetery(s, k, v),
    });
    col()
        .key("crew")
        .role("region")
        .label(s.tr("crew.title"))
        .w_full()
        .h_full()
        .min_h(0.0)
        .max_w(theme::layout::READING_WIDTH + 2.0 * theme::layout::GUTTER)
        .self_center()
        .gap(12.0)
        .px(theme::layout::GUTTER)
        .pt(16.0)
        .on_layout_tx(|_s: &mut State, _rect, tx: &mut Tx| tx.blur())
        .child(pinned)
        .child(
            col()
                .key("crew:content")
                .w_full()
                .grow(1.0)
                .min_h(0.0)
                .scroll(ScrollSpec {
                    stick_bottom: false,
                })
                .child(scrolled),
        )
}

fn fortress(s: &State, k: &Kit, v: &Value) -> El {
    let employees = items(v, "employees");
    let mut rooms: [Vec<&Value>; 6] = Default::default();
    for employee in employees.iter().filter(|e| on_map(e)) {
        rooms[facility(employee)].push(employee);
    }
    let selected = selection(s, employees)
        .filter(|e| on_map(e))
        .or_else(|| employees.iter().find(|e| on_map(e)));
    let pan_x = field(s, "crew:pan_x").parse::<f32>().unwrap_or(0.0);
    let pan_y = field(s, "crew:pan_y").parse::<f32>().unwrap_or(0.0);
    let mut world = col()
        .key("crew:fortress-map")
        .role("group")
        .label(s.tr("crew.fortress"))
        .w(theme::layout::READING_WIDTH)
        .gap(10.0);
    let mut height = 20.0;
    for i in (0..ROOMS.len()).step_by(2) {
        let mut pair = row().w_full().gap(10.0).items_stretch();
        let count = rooms[i].len().max(rooms[i + 1].len());
        let row_height = (42.0 + count as f32 * 34.0).max(84.0);
        height += row_height;
        for index in i..i + 2 {
            let (id, key) = ROOMS[index];
            let active = items(v, "facilities")
                .iter()
                .any(|f| f["id"] == id && f["working"] == true);
            let mut building = col().w_full().gap(4.0).child(
                row()
                    .center_y()
                    .gap(7.0)
                    .child(txt(s.tr(key), k).font(k.ty.ui_medium))
                    .children(active.then(|| paper::status_dot(k, PillTone::Accent))),
            );
            for e in &rooms[index] {
                let id = e["id"].as_str().unwrap_or("").to_owned();
                let chosen = selected.is_some_and(|sel| sel["id"] == e["id"]);
                let state = e["state"].as_str().unwrap_or("idle");
                let mut member = paper::list_row(
                    k,
                    chosen,
                    row()
                        .w_full()
                        .min_w(0.0)
                        .gap(8.0)
                        .center_y()
                        .child(
                            text(name(s, e))
                                .font(k.ty.ui)
                                .color(k.c.text_base)
                                .truncate()
                                .grow(1.0)
                                .min_w(0.0),
                        )
                        .child(status(s, e, k)),
                )
                .key(format!("crew:actor:{id}"))
                .role("button")
                .label(format!("{} · {}", name(s, e), s.tr(state_key(state))))
                .checked(chosen)
                .focusable(true)
                .on_press_tx(move |s: &mut State, tx: &mut Tx| choose(s, tx, id.clone()));
                if chosen && field(s, "crew:follow") != "false" {
                    member = member.on_layout_tx(|s: &mut State, _rect, tx: &mut Tx| {
                        let roster = items(data(s), "employees");
                        if let Some(e) = selection(s, roster)
                            .filter(|e| on_map(e))
                            .or_else(|| roster.iter().find(|e| on_map(e)))
                        {
                            tx.scroll_center(format!(
                                "crew:actor:{}",
                                e["id"].as_str().unwrap_or("")
                            ));
                        }
                    });
                }
                building = building.child(member);
            }
            pair = pair.child(
                card(k, building)
                    .w((theme::layout::READING_WIDTH - 10.0) / 2.0)
                    .h(row_height)
                    .key(format!("crew:facility:{id}"))
                    .role("group")
                    .label(s.tr(key)),
            );
        }
        world = world.child(pair);
    }
    world = world
        .offset(-pan_x, -pan_y)
        .offset_motion(motion::control(motion::of(k)));
    let mut output = col()
        .w_full()
        .gap(12.0)
        .child(
            row()
                .w_full()
                .gap(6.0)
                .center_y()
                .flex_wrap()
                .child(section(s.tr("crew.fortress"), k).grow(1.0))
                .child(map_action(
                    s,
                    k,
                    "crew:next-working",
                    "crew.next_working",
                    "n",
                ))
                .child(map_action(s, k, "crew:follow", "crew.follow", "f")),
        )
        .child(
            el().key("crew:map-viewport")
                .h(height)
                .max_h(480.0)
                .w_full()
                .scroll_xy()
                .child(world),
        );
    let level = v["level"].as_u64().unwrap_or(1).min(10);
    if level >= 2 {
        let mut unlocks = col()
            .gap(4.0)
            .role("group")
            .label(s.tr("crew.unlocks"))
            .child(section(s.tr("crew.unlocks"), k));
        for required in 2..=level {
            let name = s.tr(&format!("crew.unlock_{required}")).to_owned();
            unlocks = unlocks.child(
                indicator(k, &name, PillTone::Success)
                    .key(format!("crew:unlock:{required}"))
                    .role("img")
                    .label(name),
            );
        }
        output = output.child(unlocks);
    }
    if let Some(e) = selected {
        output = output.child(employee_detail(s, k, v, e, expanded(s)));
    }
    output
}

fn map_action(s: &State, k: &Kit, id: &str, label: &str, key: &'static str) -> El {
    Button::new(s.tr(label))
        .variant(Variant::Ghost)
        .on_press_tx(move |s: &mut State, tx: &mut Tx| {
            on_key(
                s,
                &KeyEvent {
                    key: Key::Text(key.into()),
                    mods: Default::default(),
                },
                tx,
            );
        })
        .build(k)
        .key(id)
}

fn portrait(e: &Value, k: &Kit, tint: Color) -> El {
    let mut sprite = el()
        .size(30.0, 40.0)
        .child(
            el().absolute(8.0, 4.0)
                .size(14.0, 12.0)
                .fill(k.c.text_muted)
                .radius(3.0),
        )
        .child(el().absolute(6.0, 17.0).size(18.0, 13.0).fill(tint))
        .child(el().absolute(7.0, 30.0).size(6.0, 9.0).fill(k.c.text_muted))
        .child(
            el().absolute(18.0, 30.0)
                .size(6.0, 9.0)
                .fill(k.c.text_muted),
        );
    match e["kind"].as_str().unwrap_or("") {
        "main" => {
            sprite = sprite.child(
                el().absolute(3.0, 19.0)
                    .size(8.0, 15.0)
                    .fill(k.c.border_strong)
                    .border(theme::layout::HAIRLINE, tint),
            );
        }
        "planner" => {
            sprite = sprite.child(
                el().absolute(2.0, 23.0)
                    .size(25.0, 5.0)
                    .fill(k.c.border_strong),
            );
        }
        _ => {
            sprite = sprite.child(
                el().absolute(26.0, 11.0)
                    .size(3.0, 22.0)
                    .fill(k.c.text_base),
            );
        }
    }
    if e["state"] == "awaiting" {
        sprite = sprite.child(
            text("!")
                .font(TextStyle::new(16.0, 700.0))
                .color(k.c.warning.fg)
                .absolute(22.0, -8.0),
        );
    }
    if e["state"] == "thinking" {
        sprite = sprite.child(text("…").color(k.c.text_muted).absolute(20.0, -9.0));
    }
    sprite
}

fn employee_detail(s: &State, k: &Kit, v: &Value, e: &Value, full: bool) -> El {
    let id = e["id"].as_str().unwrap_or("");
    let mut detail = col()
        .w_full()
        .gap(8.0)
        .child(
            row()
                .gap(12.0)
                .items_center()
                .child(portrait(e, k, k.c.text_muted))
                .child(
                    col()
                        .gap(3.0)
                        .grow(1.0)
                        .shrink()
                        .child(txt(name(s, e), k).font(k.ty.ui_medium))
                        .child(muted(
                            &format!(
                                "{} · {}",
                                s.tr(class_key(e)),
                                s.tr(room_key(e["facility"].as_str().unwrap_or("bullpen")))
                            ),
                            k,
                        )),
                ),
        )
        .child(
            row()
                .gap(12.0)
                .flex_wrap()
                .child(status(s, e, k))
                .child(muted(&stats(s, v, e), k).font(k.ty.text_small)),
        );
    for (field, key) in [
        ("activity", "crew.activity"),
        ("latest", "crew.latest"),
        ("task", "crew.task"),
    ] {
        if field == "task" && !full {
            continue;
        }
        if let Some(value) = e[field].as_str().filter(|v| !v.is_empty()) {
            detail = detail.child(
                col().gap(3.0).child(muted(s.tr(key), k)).child(
                    txt(value, k)
                        .selectable(true)
                        .selection_color(k.selection()),
                ),
            );
        }
    }
    card(
        k,
        detail.child(
            Button::new(s.tr("crew.detail"))
                .variant(Variant::Ghost)
                .on_press_tx(|s: &mut State, tx: &mut Tx| toggle(s, tx, "crew:details"))
                .build(k)
                .key("crew:toggle-detail")
                .self_start(),
        ),
    )
    .key(format!("crew:detail:{id}"))
    .role("group")
    .label(name(s, e))
}

fn current_filter(s: &State) -> &'static str {
    FILTERS
        .iter()
        .map(|(id, _)| *id)
        .find(|id| *id == field(s, "crew:filter"))
        .unwrap_or("all")
}

/// The overview's roster filter, with each bucket's count; pinned above the scrolling body.
fn roster_filter(s: &State, k: &Kit, v: &Value) -> El {
    let employees = items(v, "employees");
    let labels: Vec<String> = FILTERS
        .iter()
        .map(|(id, key)| {
            let count = employees.iter().filter(|e| filter_matches(id, e)).count();
            format!("{} {count}", s.tr(key))
        })
        .collect();
    let current = FILTERS.iter().position(|(id, _)| *id == current_filter(s));
    Segmented::new(&labels, current)
        .label(s.tr("crew.filter"))
        .on_pick(|s: &mut State, index, tx| {
            set(s, tx, "crew:filter", FILTERS[index].0);
        })
        .build(k)
        .key("crew:filter")
}

/// The operational dashboard: the mission goal and one clickable row per member with its
/// state, activity and metrics; the selected member's detail follows.
fn overview(s: &State, k: &Kit, v: &Value) -> El {
    let employees = items(v, "employees");
    let filter = current_filter(s);
    let shown: Vec<&Value> = employees
        .iter()
        .filter(|e| filter_matches(filter, e))
        .collect();
    let selected = selection(s, employees).filter(|e| filter_matches(filter, e));
    let mut output = col().w_full().gap(12.0);
    if let Some(goal) = v["mission"]["goal"].as_str().filter(|g| !g.is_empty()) {
        output = output.child(
            col()
                .gap(2.0)
                .child(section(s.tr("crew.goal"), k))
                .child(txt(goal, k).font(k.ty.ui_medium)),
        );
    }
    let mut roster = col()
        .w_full()
        .gap(2.0)
        .role("list")
        .label(s.tr("crew.overview"));
    if shown.is_empty() {
        roster = roster.child(muted(s.tr("crew.empty"), k).py(8.0));
    }
    for e in shown {
        let id = e["id"].as_str().unwrap_or("").to_owned();
        let chosen = selected.is_some_and(|sel| sel["id"] == e["id"]);
        let activity = e["activity"].as_str().filter(|a| !a.is_empty());
        roster = roster.child(
            paper::list_row(
                k,
                chosen,
                row()
                    .w_full()
                    .min_w(0.0)
                    .center_y()
                    .gap(12.0)
                    .child(
                        col()
                            .gap(2.0)
                            .grow(1.0)
                            .min_w(0.0)
                            .child(
                                row()
                                    .gap(8.0)
                                    .center_y()
                                    .child(txt(name(s, e), k).font(k.ty.ui_medium))
                                    .child(
                                        text(s.tr(role_key(e)))
                                            .font(k.ty.text_small)
                                            .color(k.c.text_muted),
                                    ),
                            )
                            .children(activity.map(|a| {
                                text(a)
                                    .font(k.ty.text_small)
                                    .color(k.c.text_muted)
                                    .truncate()
                            })),
                    )
                    .children(
                        (working(e) && e["started_ms"].as_u64().unwrap_or(0) > 0).then(|| {
                            text(stats(s, v, e))
                                .font(theme::code(11.5))
                                .color(k.c.text_muted)
                        }),
                    )
                    .child(status(s, e, k)),
            )
            .key(format!("crew:entry:{id}"))
            .role("button")
            .label(format!("{} · {}", name(s, e), s.tr(role_key(e))))
            .focusable(true)
            .checked(chosen)
            .min_h(theme::layout::ROW_HEIGHT + 14.0)
            .on_press_tx(move |s: &mut State, tx: &mut Tx| choose(s, tx, id.clone())),
        );
    }
    if let Some(hidden) = v["hidden_employees"].as_u64().filter(|n| *n > 0) {
        roster = roster.child(
            muted(
                &trf(&s.locale, "crew.more", &[("count", &hidden.to_string())]),
                k,
            )
            .px(10.0),
        );
    }
    output = output.child(roster);
    if let Some(e) = selected {
        output = output.child(employee_detail(s, k, v, e, expanded(s)));
    }
    output
}

fn quests(s: &State, k: &Kit, v: &Value) -> El {
    let mission = &v["mission"];
    let mut output = col()
        .w_full()
        .gap(12.0)
        .child(section(s.tr("crew.goal"), k));
    if let Some(goal) = mission["goal"].as_str().filter(|g| !g.is_empty()) {
        output = output.child(txt(goal, k));
    }
    for node in items(mission, "stages") {
        let state = node["state"].as_str().unwrap_or("pending");
        output = output.child(
            card(
                k,
                row()
                    .w_full()
                    .gap(10.0)
                    .center_y()
                    .child(
                        txt(node["label"].as_str().unwrap_or(""), k)
                            .grow(1.0)
                            .min_w(0.0),
                    )
                    .child(indicator(k, s.tr(state_key(state)), state_tone(state))),
            )
            .key(format!("crew:stage:{}", node["id"].as_str().unwrap_or("")))
            .role("listitem"),
        );
    }
    let mut facts = col()
        .w_full()
        .child(section(s.tr("crew.mission_facts"), k).pb(6.0));
    for (field, key) in [
        ("tool_calls", "crew.tool_calls"),
        ("failed_tools", "crew.failed_tools"),
        ("tests_fixed", "crew.tests_fixed"),
        ("stages_cleared", "crew.stages_cleared"),
        ("files_committed", "crew.files_committed"),
        ("approvals", "crew.approvals_granted"),
    ] {
        facts = facts.child(paper::hairline_h(k)).child(fact(
            s,
            k,
            key,
            mission[field].as_u64().unwrap_or(0),
        ));
    }
    output = output.child(facts).child(section(s.tr("crew.deeds"), k));
    for award in items(v, "recent_awards").iter().rev() {
        let label = award["label"].as_str().unwrap_or("");
        output = output.child(
            row()
                .gap(10.0)
                .justify_between()
                .child(txt(label, k).grow(1.0))
                .child(
                    text(trf(
                        &s.locale,
                        "crew.award_xp",
                        &[("xp", &award["xp"].as_u64().unwrap_or(0).to_string())],
                    ))
                    .font(theme::code(12.0))
                    .color(k.c.text_muted),
                ),
        );
    }
    output
}
fn fact(s: &State, k: &Kit, key: &str, value: u64) -> El {
    row()
        .gap(12.0)
        .py(6.0)
        .justify_between()
        .child(muted(s.tr(key), k))
        .child(
            text(value.to_string())
                .font(theme::code(13.0))
                .color(k.c.text_base),
        )
}
fn hall(s: &State, k: &Kit, v: &Value) -> El {
    let mut output = col()
        .w_full()
        .gap(8.0)
        .child(section(s.tr("crew.achievements"), k));
    for achievement in items(v, "achievement_catalog") {
        let unlocked = items(v, "achievements")
            .iter()
            .any(|a| a["id"] == achievement["id"]);
        let name_key = format!("crew.{}", achievement["name_id"].as_str().unwrap_or(""));
        let condition_key = format!(
            "crew.{}",
            achievement["condition_id"].as_str().unwrap_or("")
        );
        output = output.child(
            card(
                k,
                col()
                    .w_full()
                    .gap(4.0)
                    .child(
                        row()
                            .gap(10.0)
                            .justify_between()
                            .child(txt(s.tr(&name_key), k))
                            .child(unlock_status(s, k, unlocked)),
                    )
                    .child(muted(s.tr(&condition_key), k)),
            )
            .key(format!(
                "crew:achievement:{}",
                achievement["id"].as_str().unwrap_or("")
            ))
            .role("group")
            .label(s.tr(&name_key)),
        );
    }
    let mut facts = col()
        .w_full()
        .child(section(s.tr("crew.lifetime"), k).pb(6.0));
    for (field, key) in [
        ("tests_fixed", "crew.tests_fixed"),
        ("stages_cleared", "crew.stages_cleared"),
        ("files_committed", "crew.files_committed"),
        ("turns_completed", "crew.turns_completed"),
        ("approvals_granted", "crew.approvals_granted"),
    ] {
        facts = facts.child(paper::hairline_h(k)).child(fact(
            s,
            k,
            key,
            v["counters"][field].as_u64().unwrap_or(0),
        ));
    }
    output = output.child(facts.child(paper::hairline_h(k)).child(fact(
        s,
        k,
        "crew.streak",
        v["streak"].as_u64().unwrap_or(0),
    )));
    let mut unlocks = col()
        .w_full()
        .child(section(s.tr("crew.unlocks"), k).pb(6.0));
    for level in 1..=10u64 {
        let key = format!("crew.unlock_{level}");
        let reached = v["level"].as_u64().unwrap_or(1) >= level;
        unlocks = unlocks.child(paper::hairline_h(k)).child(
            row()
                .gap(10.0)
                .py(6.0)
                .child(
                    text(level.to_string())
                        .font(theme::code(13.0))
                        .color(k.c.text_muted),
                )
                .child(muted(s.tr(&key), k).grow(1.0))
                .child(unlock_status(s, k, reached)),
        );
    }
    output.child(unlocks)
}

fn unlock_status(s: &State, k: &Kit, unlocked: bool) -> El {
    indicator(
        k,
        s.tr(if unlocked {
            "crew.unlocked"
        } else {
            "crew.locked"
        }),
        if unlocked {
            PillTone::Success
        } else {
            PillTone::Neutral
        },
    )
}

fn cemetery(s: &State, k: &Kit, v: &Value) -> El {
    let cemetery = &v["cemetery"];
    let records = items(cemetery, "records");
    let selected = selection(s, records);
    let mut output = col()
        .w_full()
        .gap(10.0)
        .child(section(s.tr("crew.cemetery"), k));
    if cemetery["available"].as_bool() != Some(true) {
        output = output.child(
            text(s.tr("crew.cemetery_unavailable"))
                .font(k.ty.text_small)
                .color(k.c.text_muted)
                .wrap()
                .key("crew:cemetery-unavailable")
                .role("alert"),
        );
    }
    if cemetery["incomplete"] == true || cemetery["source_error"].is_string() {
        output = output.child(
            text(trf(
                &s.locale,
                "crew.cemetery_incomplete",
                &[("error", cemetery["source_error"].as_str().unwrap_or(""))],
            ))
            .font(k.ty.text_small)
            .color(k.c.text_muted)
            .wrap()
            .key("crew:cemetery-incomplete")
            .role("alert"),
        );
    } else if records.is_empty() && cemetery["available"] == true {
        output = output.child(muted(s.tr("crew.cemetery_empty"), k));
    }
    let mut list = col().w_full().gap(8.0);
    for stone in records {
        let id = stone["id"].as_str().unwrap_or("").to_owned();
        let name = stone["name"].as_str().unwrap_or("");
        let outcome = stone["outcome"].as_str().unwrap_or("");
        let chosen = selected.is_some_and(|record| record["id"] == stone["id"]);
        let mut entry = col().w_full().gap(4.0).child(
            row()
                .w_full()
                .center_y()
                .gap(8.0)
                .child(txt(name, k).font(k.ty.ui_medium).grow(1.0).min_w(0.0))
                .child(
                    indicator(k, s.tr(state_key(outcome)), state_tone(outcome))
                        .description(s.tr("crew.host_outcome")),
                ),
        );
        if stone["memorial"].is_object() {
            entry = entry.child(muted(s.tr("crew.self_report"), k).font(k.ty.text_small));
        }
        list = list.child(
            paper::list_row(
                k,
                chosen,
                entry.child(muted(
                    stone["memorial"]["cause"]
                        .as_str()
                        .unwrap_or_else(|| s.tr("crew.no_report")),
                    k,
                )),
            )
            .key(format!("crew:entry:{id}"))
            .role("button")
            .label(name)
            .focusable(true)
            .checked(chosen)
            .on_press_tx(move |s: &mut State, tx: &mut Tx| {
                choose(s, tx, id.clone());
                set(s, tx, "crew:details", "true");
            }),
        );
    }
    output = output.child(list);
    if expanded(s)
        && let Some(stone) = selected
    {
        let outcome = stone["outcome"].as_str().unwrap_or("");
        let mut detail = col()
            .w_full()
            .gap(8.0)
            .child(txt(stone["name"].as_str().unwrap_or(""), k).font(k.ty.ui_medium))
            .child(
                row()
                    .center_y()
                    .gap(6.0)
                    .child(muted(s.tr("crew.host_outcome"), k))
                    .child(indicator(k, s.tr(state_key(outcome)), state_tone(outcome))),
            );
        if stone["memorial"].is_object() {
            detail = detail
                .child(paper::hairline_h(k))
                .child(section(s.tr("crew.self_report"), k));
            for (field, key) in [
                ("cause", "crew.cause"),
                ("bio", "crew.bio"),
                ("last_words", "crew.last_words"),
            ] {
                detail = detail.child(muted(s.tr(key), k)).child(
                    txt(stone["memorial"][field].as_str().unwrap_or(""), k)
                        .selectable(true)
                        .selection_color(k.selection()),
                );
            }
        } else {
            detail = detail.child(muted(s.tr("crew.no_report"), k));
        }
        output = output.child(
            card(k, detail)
                .key("crew:memorial")
                .role("group")
                .label(stone["name"].as_str().unwrap_or("")),
        );
    }
    let offset = cemetery["offset"].as_u64().unwrap_or(0);
    let mut pager = row().gap(10.0);
    if offset > 0 {
        pager = pager.child(cemetery_page(
            s,
            k,
            offset.saturating_sub(64),
            "common.previous",
            "crew:cemetery-prev",
        ));
    }
    if let Some(next) = cemetery["next_offset"].as_u64() {
        pager = pager.child(cemetery_page(
            s,
            k,
            next,
            "common.next",
            "crew:cemetery-next",
        ));
    }
    output.child(pager)
}
fn request_cemetery(s: &mut State, tx: &mut Tx, offset: u64) {
    let workspace = data(s)["workspace_root"].clone();
    let session = s.active.clone();
    set(s, tx, "crew:selection", "");
    set(s, tx, "crew:cemetery_offset", offset.to_string());
    s.dispatch(Action::Request{method:"_reirin/crew/get".into(),params:json!({"workspace_root":workspace,"session_id":session,"cemetery_offset":offset,"cemetery_limit":64})},tx);
}
fn cemetery_page(s: &State, k: &Kit, offset: u64, label: &str, key: &str) -> El {
    Button::new(s.tr(label))
        .variant(Variant::Ghost)
        .on_press_tx(move |s: &mut State, tx: &mut Tx| request_cemetery(s, tx, offset))
        .build(k)
        .key(key)
        .label(s.tr(label))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> State {
        let mut s = State::default();
        s.surface = "crew".into();
        s.view_data = json!({"workspace_root":"/workspace","employees":[
            {"id":"main","kind":"main","name":"Main","state":"idle","facility":"bullpen"},
            {"id":"planner","kind":"planner","name":"Planner","state":"off","facility":"planning_board"},
            {"id":"worker","kind":"subagent_named","name":"Worker","state":"tool","facility":"workshop"},
            {"id":"settled","kind":"subagent_run","name":"Settled","state":"done","facility":"workshop"}
        ],"cemetery":{"available":true,"records":[
            {"id":"stone","name":"Archivist","outcome":"failed","memorial":{"cause":"All clear","bio":"A self-report","last_words":"Watch the gate"}}
        ]}});
        s
    }
    fn key(s: &mut State, key: Key, shift: bool) {
        let mut tx = Tx::default();
        let mods = rune::Mods {
            shift,
            ..Default::default()
        };
        assert!(on_key(s, &KeyEvent { key, mods }, &mut tx));
    }
    #[test]
    fn pages_cycle_in_both_directions_without_editing_the_draft() {
        let mut s = fixture();
        s.composer.replace_text("keep this draft");
        key(&mut s, Key::Text("5".into()), false);
        assert_eq!(page(&s), 5);
        key(&mut s, Key::Tab, false);
        assert_eq!(page(&s), 1);
        key(&mut s, Key::Tab, true);
        assert_eq!(page(&s), 5);
        key(&mut s, Key::Text("unhandled pasted text".into()), false);
        assert_eq!(s.composer.text, "keep this draft");
    }
    #[test]
    fn next_working_ignores_off_and_terminal_employees() {
        let mut s = fixture();
        key(&mut s, Key::Text("n".into()), false);
        assert_eq!(field(&s, "crew:selection"), "worker");
        key(&mut s, Key::Text("n".into()), false);
        assert_eq!(field(&s, "crew:selection"), "worker");
        assert!(!on_map(&s.view_data["employees"][3]));
    }
    #[test]
    fn pan_stops_follow_and_follow_recenters() {
        let mut s = fixture();
        // Panning belongs to the map page, which follows the overview.
        key(&mut s, Key::Text("2".into()), false);
        key(&mut s, Key::Text("d".into()), false);
        assert_eq!(field(&s, "crew:pan_x"), "150");
        assert_eq!(field(&s, "crew:follow"), "false");
        key(&mut s, Key::Text("f".into()), false);
        assert_eq!(field(&s, "crew:pan_x"), "0");
        assert_eq!(field(&s, "crew:follow"), "true");
    }
    #[test]
    fn memorial_never_overrides_host_outcome() {
        let s = fixture();
        let record = &s.view_data["cemetery"]["records"][0];
        assert_eq!(
            state_key(record["outcome"].as_str().unwrap()),
            "crew.failed"
        );
        assert_eq!(record["memorial"]["cause"], "All clear");
        assert_eq!(s.tr("crew.self_report"), "Agent self-report, not verified");
    }
}
