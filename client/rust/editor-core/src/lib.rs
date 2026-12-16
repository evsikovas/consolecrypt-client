//! Editor operations over snapshots only. Offsets crossing the Flutter bridge
//! count UTF-16 code units, never UTF-8 bytes or Unicode scalar values.
#![forbid(unsafe_code)]
use rscode_editor::{compute_diff, replace_pattern, DiffOptions};
use std::time::{Duration, Instant};

/// Return zero-based, half-open line intervals. The UI can fall back to a
/// prefix/suffix comparison on timeout or for unusually long/dense files.
pub fn diff(before: &str, after: &str) -> String {
    fn lines(text: &str) -> Option<Vec<String>> {
        if text.len() > 1024 * 1024 {
            return None;
        }
        let mut lines = Vec::new();
        for line in text.split('\n') {
            if lines.len() >= 30000 || line.len() > 8192 {
                return None;
            }
            lines.push(line.to_owned());
        }
        Some(lines)
    }
    let (Some(a), Some(b)) = (lines(before), lines(after)) else {
        return "null".into();
    };
    let result = compute_diff(
        &a,
        &b,
        DiffOptions {
            max_computation_time_ms: 150,
            ..Default::default()
        },
    );
    if result.hit_timeout {
        return "null".into();
    }
    let ranges: Vec<_> = result
        .changes
        .iter()
        .map(|c| {
            [
                c.original.start - 1,
                c.original.end - 1,
                c.modified.start - 1,
                c.modified.end - 1,
            ]
        })
        .collect();
    serde_json::json!(ranges).to_string()
}

/// Return [start, end, expanded replacement] tuples. Reject the entire request
/// on limits so "replace all" can never apply a partial result.
pub fn find(text: &str, query: &str, replacement: &str, case_sensitive: bool) -> String {
    let limit = || "null".to_owned();
    if text.len() > 4 * 1024 * 1024 || query.len() > 2048 || replacement.len() > 2048 {
        return limit();
    }
    let Ok(regex) = regex::RegexBuilder::new(query)
        .case_insensitive(!case_sensitive)
        .multi_line(true)
        .size_limit(1024 * 1024)
        .build()
    else {
        return "false".into();
    };
    if regex.captures_len() > 64 {
        return limit();
    }
    let pattern = replace_pattern::parse_replace_string(replacement);
    let mut result = Vec::new();
    let (mut last, mut offset, mut size) = (0, 0, 0);
    let start_time = Instant::now();
    for caps in regex.captures_iter(text) {
        if result.len() >= 10000 || start_time.elapsed() > Duration::from_millis(300) {
            return limit();
        }
        let m = caps.get(0).expect("regex has group zero");
        let start = offset + text[last..m.start()].encode_utf16().count();
        offset = start + m.as_str().encode_utf16().count();
        last = m.end();
        let value = if pattern.has_replacement_patterns() {
            if m.len().saturating_mul(replacement.len().max(caps.len())) > 8 * 1024 * 1024 {
                return limit();
            }
            let groups: Vec<_> = caps
                .iter()
                .map(|c| c.map_or("", |v| v.as_str()).to_owned())
                .collect();
            pattern.build(Some(&groups), false)
        } else {
            pattern.build(None, false)
        };
        size += value.len();
        if size > 4 * 1024 * 1024 {
            return limit();
        }
        result.push((start, offset, value));
    }
    serde_json::json!(result).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn separate_hunks_and_last_newline() {
        let a = (1..=100)
            .map(|i| format!("setting_{i}: old\n"))
            .collect::<String>();
        let b = a
            .replace("setting_2: old", "setting_2: new")
            .replace("setting_99: old", "setting_99: new");
        assert_eq!(diff(&a, &b), "[[1,2,1,2],[98,99,98,99]]");
        assert_eq!(diff("a\n", "a"), "[[1,2,1,1]]");
        assert_eq!(diff("", ""), "[]");
        assert_eq!(diff("x", &"x".repeat(9000)), "null");
    }

    #[test]
    fn applying_line_ranges_in_reverse_reconstructs_both_buffers() {
        let cases = [
            "",
            "a",
            "a\n",
            "\n",
            "a\nb\nc",
            "a\n\nb",
            "  a\n  b\nc\n",
            "a\n🚀\nб",
        ];
        for a in cases {
            for b in cases {
                let mut old: Vec<_> = a.split('\n').collect();
                let mut new: Vec<_> = b.split('\n').collect();
                let hunks: Vec<[usize; 4]> = serde_json::from_str(&diff(a, b)).unwrap();
                for [i, j, k, l] in hunks.into_iter().rev() {
                    let before = old[i..j].to_vec();
                    old.splice(i..j, new[k..l].iter().copied());
                    new.splice(k..l, before);
                }
                assert_eq!(old.join("\n"), b, "{a:?}->{b:?}");
                assert_eq!(new.join("\n"), a, "{a:?}<-{b:?}");
            }
        }
    }

    #[test]
    fn regex_positions_and_replacements() {
        assert_eq!(
            find("🚀 мир мир", "(Мир)", r"\U$1", false),
            r#"[[3,6,"МИР"],[7,10,"МИР"]]"#
        );
        assert_eq!(find("aaa", "(", "", true), "false");
        assert_eq!(find(&"a".repeat(10001), "a", "", true), "null");
    }
}
