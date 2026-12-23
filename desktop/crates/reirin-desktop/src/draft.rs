//! Client-side reconciliation of the shared session draft (STANDARD.md, Desktop Client and Daemon Protocol).
//! The daemon's draft is authoritative; a window that edited locally since it last saw that
//! draft keeps its own change and adopts the other client's change, as the TUI does.

/// The changed region of `side` against `base`: the base byte range it replaces and its
/// inserted text. Boundaries fall on characters common to both strings.
fn change<'a>(base: &str, side: &'a str) -> (usize, usize, &'a str) {
    let prefix = base
        .char_indices()
        .zip(side.chars())
        .find(|((_, a), b)| a != b)
        .map_or_else(|| base.len().min(side.len()), |((at, _), _)| at);
    let limit = (base.len() - prefix).min(side.len() - prefix);
    let mut suffix = 0;
    for (a, b) in base[prefix..]
        .chars()
        .rev()
        .zip(side[prefix..].chars().rev())
    {
        if a != b || suffix + a.len_utf8() > limit {
            break;
        }
        suffix += a.len_utf8();
    }
    (
        prefix,
        base.len() - suffix,
        &side[prefix..side.len() - suffix],
    )
}

/// One replacement of `base[start..end]`, in base coordinates.
#[derive(Clone)]
struct Edit<'a> {
    start: usize,
    end: usize,
    insert: &'a str,
}

/// Three-way merge of a local edit and a remote draft over their common `base`. Disjoint
/// changes both apply; overlapping changes replace their union with the remote insertion
/// followed by the local one, so neither client's text is lost. Also returns where a caret at
/// byte `caret` of `local` lands in the result.
pub fn merge(base: &str, local: &str, remote: &str, caret: usize) -> (String, usize) {
    let caret = floor(local, caret.min(local.len()));
    if local == base || remote == local {
        return (remote.to_owned(), floor(remote, caret.min(remote.len())));
    }
    if remote == base {
        return (local.to_owned(), caret);
    }
    let (start, end, insert) = change(base, local);
    let local_edit = Edit { start, end, insert };
    let (start, end, insert) = change(base, remote);
    let remote_edit = Edit { start, end, insert };
    // Touching edits are disjoint unless both insert at the same point, whose order would be
    // ambiguous.
    let before = |a: &Edit, b: &Edit| a.end < b.start || (a.end == b.start && a.start < a.end);
    let joined;
    // Base-ordered disjoint edits, and where the local insertion starts within its edit.
    // Overlapping edits become one union edit inserting the remote text, then the local text.
    let (edits, local_index, local_offset) = if before(&local_edit, &remote_edit) {
        (vec![local_edit.clone(), remote_edit.clone()], 0, 0)
    } else if before(&remote_edit, &local_edit) {
        (vec![remote_edit.clone(), local_edit.clone()], 1, 0)
    } else {
        joined = format!("{}{}", remote_edit.insert, local_edit.insert);
        let union = Edit {
            start: local_edit.start.min(remote_edit.start),
            end: local_edit.end.max(remote_edit.end),
            insert: &joined,
        };
        (vec![union], 0, remote_edit.insert.len())
    };
    let mut merged = String::with_capacity(base.len() + local.len() + remote.len());
    let mut starts = Vec::with_capacity(edits.len());
    let mut at = 0;
    for edit in &edits {
        merged.push_str(&base[at..edit.start]);
        starts.push(merged.len());
        merged.push_str(edit.insert);
        at = edit.end;
    }
    merged.push_str(&base[at..]);
    let after = local_edit.start + local_edit.insert.len();
    let caret = if (local_edit.start..=after).contains(&caret) {
        starts[local_index] + local_offset + caret - local_edit.start
    } else {
        // Outside its own insertion the caret sits in base text: carry it through every edit.
        let p = if caret < local_edit.start {
            caret
        } else {
            caret - after + local_edit.end
        };
        let mut mapped = p;
        for (index, edit) in edits.iter().enumerate() {
            let end = if index + 1 < starts.len() {
                starts[index + 1] - (edits[index + 1].start - edit.end)
            } else {
                merged.len() - (base.len() - edit.end)
            };
            if edit.end <= p {
                mapped = end + p - edit.end;
            } else if edit.start < p {
                mapped = end;
            }
        }
        mapped
    };
    (merged, caret)
}

fn floor(text: &str, mut at: usize) -> usize {
    while !text.is_char_boundary(at) {
        at -= 1;
    }
    at
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(base: &str, local: &str, remote: &str) -> String {
        merge(base, local, remote, local.len()).0
    }

    #[test]
    fn unchanged_sides_take_the_other() {
        assert_eq!(text("a", "a", "b"), "b");
        assert_eq!(text("a", "b", "a"), "b");
        assert_eq!(text("a", "b", "b"), "b");
    }

    #[test]
    fn disjoint_changes_both_apply() {
        assert_eq!(
            text(
                "draft typed here",
                "draft typed here X",
                "IMPORTANT draft typed here"
            ),
            "IMPORTANT draft typed here X"
        );
        assert_eq!(text("one two", "one 2", "1 two"), "1 2");
    }

    #[test]
    fn overlapping_changes_keep_remote_then_local() {
        assert_eq!(text("", "local", "remote"), "remotelocal");
        assert_eq!(text("abc", "aXc", "aYc"), "aYXc");
        assert_eq!(text("ab", "abX", "abY"), "abYX");
    }

    #[test]
    fn multibyte_text_splits_only_on_characters() {
        assert_eq!(text("你好", "你好世界", "再见你好"), "再见你好世界");
        assert_eq!(text("é", "è", "ê"), "êè");
    }

    #[test]
    fn caret_follows_its_text() {
        let (base, local, remote) = ("hello world", "hello brave world", "say hello world");
        // After "brave " in local.
        assert_eq!(
            merge(base, local, remote, 12),
            ("say hello brave world".into(), 16)
        );
        // Remote change after the caret leaves it in place.
        assert_eq!(merge("ab", "aXb", "abY", 2), ("aXbY".into(), 2));
        // Overlap: the caret stays at the end of the local insertion.
        assert_eq!(merge("", "local", "remote", 5), ("remotelocal".into(), 11));
        // A caret past both changes keeps its place in the trailing base text.
        assert_eq!(merge("a b c", "aX b c", "a b Yc", 6), ("aX b Yc".into(), 7));
    }
}
