//! Stateless editor operations. No filesystem, clipboard, or session access.
pub fn editor_diff(before: String, after: String) -> String {
    cc_editor_core::diff(&before, &after)
}

pub fn editor_regex(
    text: String,
    query: String,
    replacement: String,
    case_sensitive: bool,
) -> String {
    cc_editor_core::find(&text, &query, &replacement, case_sensitive)
}
