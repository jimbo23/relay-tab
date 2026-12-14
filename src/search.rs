use crate::catalog::{Item, Window};
use std::collections::HashMap;
use std::ffi::{c_char, CStr};
use std::sync::Arc;

extern "C" {
    fn rt_rank(query: *const c_char, text: *const c_char, start: *mut u32, length: *mut u32)
        -> i32;
}

#[derive(Clone, Copy, Default)]
struct Hit {
    score: i32,
    start: u32,
    length: u32,
}
fn hit(query: &CStr, text: *const c_char) -> Hit {
    let mut result = Hit::default();
    result.score = unsafe { rt_rank(query.as_ptr(), text, &mut result.start, &mut result.length) };
    result
}

pub struct ResultRow {
    pub index: usize,
    app: Hit,
    title: Hit,
}
impl ResultRow {
    pub fn item(&self, window: &Window) -> Item {
        let mut item = window.item();
        item.app_start = self.app.start;
        item.app_length = self.app.length;
        item.title_start = self.title.start;
        item.title_length = self.title.length;
        item
    }
    fn score(&self) -> i32 {
        // AltTab 11.11.0, src/switcher/Search.swift: application names get a 2% boost.
        (102 * self.app.score).max(100 * self.title.score)
    }
}

pub fn rank(windows: &[Window], query: &CStr) -> Option<Arc<Vec<ResultRow>>> {
    if query.is_empty() || query.to_str().is_ok_and(|q| q.trim().is_empty()) {
        return None;
    }
    let mut apps = HashMap::new();
    let mut results = Vec::new();
    for (index, window) in windows.iter().enumerate() {
        let item = window.item();
        let app = *apps
            .entry(window.key.0)
            .or_insert_with(|| hit(query, item.app));
        let title = if unsafe { CStr::from_ptr(item.title) == CStr::from_ptr(item.app) } {
            app
        } else {
            hit(query, item.title)
        };
        if app.score > 0 || title.score > 0 {
            results.push(ResultRow { index, app, title });
        }
    }
    results.sort_by_key(|r| (-r.score(), windows[r.index].recency()));
    Some(Arc::new(results))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    fn score(query: &str, title: &str) -> Hit {
        hit(
            &CString::new(query).unwrap(),
            CString::new(title).unwrap().as_ptr(),
        )
    }
    #[test]
    fn exact_prefix_words_acronym_and_typo() {
        let exact = score("GitHub", "GitHub");
        let prefix = score("GitHub", "GitHub Desktop");
        let word = score("GitHub", "Issue on GitHub");
        assert!(exact.score > prefix.score && prefix.score > word.score);
        assert!(score("vsc", "Visual Studio Code").score > 0);
        assert!(score("gthub", "GitHub").score > 0);
        assert_eq!(score("vsc", "Terminal").score, 0);
    }
    #[test]
    fn unicode_span_uses_appkit_units() {
        let result = score("cafe", "\u{1d11e} Café");
        assert_eq!((result.start, result.length), (3, 4));
    }
}
