use coffee::json::Value;

use crate::search::{is_path_like, percent_encode};

pub const SUGGEST_TTL_SECS: f64 = 300.0;
pub const MAX_CACHE_ENTRIES: usize = 32;
pub const MAX_SUGGESTIONS: usize = 4;
pub const SUGGEST_DEBOUNCE_MS: u64 = 150;
pub const DEFAULT_SUGGEST_URL: &str =
    "https://suggestqueries.google.com/complete/search?client=firefox&q=";

const MAX_SUGGEST_QUERY_BYTES: usize = 256;
const MIN_SUGGEST_QUERY_BYTES: usize = 2;
const MAX_SUGGEST_RESPONSE_BYTES: usize = 256 * 1024;

struct CacheEntry {
    query: String,
    items: Vec<String>,
    fetched_at: f64,
}

pub struct WebSuggestions {
    pub enabled: bool,
    pub seq: u64,
    pub pending_seq: u64,
    pub pending_query: String,
    pub items: Vec<String>,
    pub base_url: String,
    cache: Vec<CacheEntry>,
}

impl Default for WebSuggestions {
    fn default() -> Self {
        Self::new()
    }
}

impl WebSuggestions {
    pub fn new() -> WebSuggestions {
        WebSuggestions {
            enabled: true,
            seq: 0,
            pending_seq: 0,
            pending_query: String::new(),
            items: Vec::new(),
            base_url: DEFAULT_SUGGEST_URL.to_owned(),
            cache: Vec::new(),
        }
    }

    pub fn with_base_url(mut self, url: String) -> WebSuggestions {
        self.base_url = url;
        self
    }

    pub fn should_suggest(&self, query: &str, has_link_row: bool) -> bool {
        if !self.enabled || has_link_row {
            return false;
        }
        let trimmed = trim_query(query);
        trimmed.len() >= MIN_SUGGEST_QUERY_BYTES
            && trimmed.len() <= MAX_SUGGEST_QUERY_BYTES
            && !is_path_like(trimmed)
    }

    pub fn cache_get(&mut self, query: &str, now: f64) -> Option<Vec<String>> {
        let mut i = 0;
        while i < self.cache.len() {
            if now - self.cache[i].fetched_at >= SUGGEST_TTL_SECS {
                self.cache.swap_remove(i);
                continue;
            }
            if self.cache[i].query == query {
                return Some(self.cache[i].items.clone());
            }
            i += 1;
        }
        None
    }

    pub fn cache_put(&mut self, query: String, items: Vec<String>, now: f64) {
        let mut i = 0;
        while i < self.cache.len() {
            if now - self.cache[i].fetched_at >= SUGGEST_TTL_SECS || self.cache[i].query == query {
                self.cache.swap_remove(i);
                continue;
            }
            i += 1;
        }
        while self.cache.len() >= MAX_CACHE_ENTRIES {
            let mut oldest_idx = 0;
            for idx in 1..self.cache.len() {
                if self.cache[idx].fetched_at < self.cache[oldest_idx].fetched_at {
                    oldest_idx = idx;
                }
            }
            self.cache.swap_remove(oldest_idx);
        }
        let kept = keep_suggestions(items);
        self.cache.push(CacheEntry {
            query,
            items: kept,
            fetched_at: now,
        });
    }

    pub fn clear_cache(&mut self) {
        self.cache.clear();
        self.items.clear();
        self.cancel();
    }

    pub fn begin_fetch(&mut self, query: &str) -> (u64, String) {
        self.seq += 1;
        self.pending_seq = self.seq;
        self.pending_query.clear();
        self.pending_query.push_str(query);
        let url = format!("{}{}", self.base_url, percent_encode(trim_query(query)));
        (self.pending_seq, url)
    }

    pub fn accept_response(&mut self, seq: u64, query: &str, items: Vec<String>, now: f64) -> bool {
        if !self.enabled || self.pending_seq == 0 || seq != self.pending_seq {
            return false;
        }
        if query != self.pending_query {
            return false;
        }
        self.cancel();
        let kept = keep_suggestions(items);
        self.cache_put(query.to_owned(), kept.clone(), now);
        self.items = kept;
        true
    }

    pub fn cancel(&mut self) {
        self.pending_seq = 0;
        self.pending_query.clear();
    }

    pub fn first(&self) -> Option<&str> {
        if self.enabled {
            self.items.first().map(String::as_str)
        } else {
            None
        }
    }

    pub fn set_enabled(&mut self, enabled: bool) {
        self.enabled = enabled;
        if !enabled {
            self.items.clear();
            self.cancel();
        }
    }
}

fn trim_query(query: &str) -> &str {
    query.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'))
}

fn keep_suggestions(items: Vec<String>) -> Vec<String> {
    items
        .into_iter()
        .filter(|s| !s.is_empty())
        .take(MAX_SUGGESTIONS)
        .collect()
}

pub fn parse_firefox_suggestions(body: &str) -> Vec<String> {
    if body.is_empty() || body.len() > MAX_SUGGEST_RESPONSE_BYTES {
        return Vec::new();
    }
    let Ok(Value::Array(top)) = Value::parse(body) else {
        return Vec::new();
    };
    let Some(Value::Array(items)) = top.get(1) else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(Value::as_str)
        .filter(|s| !s.is_empty())
        .take(MAX_SUGGESTIONS)
        .map(str::to_owned)
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CompletionSource {
    History,
    TopHit,
    WebSuggestion,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Completion {
    pub full: String,
    pub suffix: String,
    pub source: CompletionSource,
}

pub struct Completer {
    pub current: Option<Completion>,
    pub suppressed_by_backspace: bool,
    history_valid: bool,
    history_query: String,
    history_match: Option<String>,
}

impl Default for Completer {
    fn default() -> Self {
        Self::new()
    }
}

impl Completer {
    pub fn new() -> Completer {
        Completer {
            current: None,
            suppressed_by_backspace: false,
            history_valid: false,
            history_query: String::new(),
            history_match: None,
        }
    }

    pub fn note_backspace(&mut self) {
        self.suppressed_by_backspace = true;
        self.current = None;
    }

    pub fn note_text_inserted(&mut self) {
        self.suppressed_by_backspace = false;
    }

    pub fn invalidate_history(&mut self) {
        self.history_valid = false;
        self.history_query.clear();
        self.history_match = None;
        if self
            .current
            .as_ref()
            .is_some_and(|c| c.source == CompletionSource::History)
        {
            self.current = None;
        }
    }

    pub fn clear(&mut self) {
        self.current = None;
        self.suppressed_by_backspace = false;
    }

    #[allow(clippy::too_many_arguments)]
    pub fn compute(
        &mut self,
        query: &str,
        caret_at_end: bool,
        composing: bool,
        has_link_row: bool,
        top_hit_title: Option<&str>,
        web_first: Option<&str>,
        mut lookup_history: impl FnMut(&str) -> Option<String>,
    ) -> Option<&Completion> {
        if self.suppressed_by_backspace
            || !caret_at_end
            || composing
            || query.is_empty()
            || has_link_row
        {
            self.current = None;
            return None;
        }

        let hist = if self.history_valid && self.history_query == query {
            self.history_match.clone()
        } else {
            let found = lookup_history(query);
            self.history_query.clear();
            self.history_query.push_str(query);
            self.history_match = found.clone();
            self.history_valid = true;
            found
        };

        self.current = hist
            .as_deref()
            .and_then(|h| build_completion(query, h, CompletionSource::History))
            .or_else(|| {
                top_hit_title.and_then(|t| build_completion(query, t, CompletionSource::TopHit))
            })
            .or_else(|| {
                web_first.and_then(|w| build_completion(query, w, CompletionSource::WebSuggestion))
            });
        self.current.as_ref()
    }

    pub fn accept_full(&mut self, query: &str) -> Option<String> {
        let comp = self.current.take()?;
        if comp.suffix.is_empty() {
            return None;
        }
        self.suppressed_by_backspace = false;
        Some(format!("{query}{}", comp.suffix))
    }

    pub fn accept_word(&mut self, query: &str) -> Option<String> {
        let comp = self.current.take()?;
        let end = next_word_end(&comp.suffix);
        if end == 0 {
            return None;
        }
        self.suppressed_by_backspace = false;
        Some(format!("{query}{}", &comp.suffix[..end]))
    }
}

fn build_completion(query: &str, candidate: &str, source: CompletionSource) -> Option<Completion> {
    if candidate.len() <= query.len() || !candidate.is_char_boundary(query.len()) {
        return None;
    }
    if !candidate.as_bytes()[..query.len()].eq_ignore_ascii_case(query.as_bytes()) {
        return None;
    }
    Some(Completion {
        full: candidate.to_owned(),
        suffix: candidate[query.len()..].to_owned(),
        source,
    })
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b >= 0x80
}

pub fn next_word_end(s: &str) -> usize {
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() && !is_word_byte(bytes[i]) {
        i += 1;
    }
    while i < bytes.len() && is_word_byte(bytes[i]) {
        i += 1;
    }
    i
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn should_suggest_respects_enabled_length_path_and_link() {
        let mut s = WebSuggestions::new();
        assert!(!s.should_suggest("", false));
        assert!(!s.should_suggest("a", false));
        assert!(s.should_suggest("ab", false));
        assert!(s.should_suggest("中", false)); // 3 UTF-8 bytes
        assert!(!s.should_suggest(&"a".repeat(257), false));
        assert!(!s.should_suggest("/tmp", false));
        assert!(!s.should_suggest("~/docs", false));
        assert!(!s.should_suggest(".env", false));
        assert!(!s.should_suggest("github.com", true));
        s.set_enabled(false);
        assert!(!s.should_suggest("rust", false));
    }

    #[test]
    fn cache_ttl_and_oldest_eviction() {
        let mut s = WebSuggestions::new();
        s.cache_put("alpha".to_owned(), vec!["a1".to_owned()], 100.0);
        assert_eq!(s.cache_get("alpha", 399.9), Some(vec!["a1".to_owned()]));
        assert_eq!(s.cache_get("alpha", 400.0), None);

        for i in 0..MAX_CACHE_ENTRIES {
            s.cache_put(format!("q{i}"), vec![format!("r{i}")], 1000.0 + i as f64);
        }
        s.cache_put("newest".to_owned(), vec!["last".to_owned()], 1050.0);
        assert_eq!(s.cache_get("q0", 1050.0), None);
        assert_eq!(s.cache_get("q1", 1050.0), Some(vec!["r1".to_owned()]));
        assert_eq!(s.cache_get("newest", 1050.0), Some(vec!["last".to_owned()]));

        let seq_before = s.seq;
        s.enabled = false;
        s.clear_cache();
        assert!(!s.enabled);
        assert_eq!(s.seq, seq_before);
        assert_eq!(s.cache_get("newest", 1050.0), None);
    }

    #[test]
    fn fetch_sequence_gates_stale_responses() {
        let mut s = WebSuggestions::new().with_base_url("https://example.test/?q=".to_owned());
        let (seq1, url1) = s.begin_fetch("zig std");
        assert_eq!(url1, "https://example.test/?q=zig%20std");
        let (seq2, _) = s.begin_fetch("rust");
        assert!(seq2 > seq1);
        assert!(!s.accept_response(seq1, "zig std", vec!["old".to_owned()], 10.0));
        assert!(!s.accept_response(seq2, "wrong", vec!["bad".to_owned()], 10.0));
        assert!(s.accept_response(
            seq2,
            "rust",
            vec![
                "rustlang".to_owned(),
                "".to_owned(),
                "rust book".to_owned(),
                "rustlings".to_owned(),
                "rust cargo".to_owned(),
                "fifth".to_owned(),
            ],
            10.0
        ));
        assert_eq!(s.first(), Some("rustlang"));
        assert_eq!(s.items.len(), 4);
        assert_eq!(s.pending_seq, 0);
        s.set_enabled(false);
        assert_eq!(s.first(), None);
        assert!(s.items.is_empty());
    }

    #[test]
    fn parse_firefox_suggestions_caps_and_rejects_malformed() {
        let ok = r#"["zig",["ziglang","zig download","","zig tutorial","zig build","zig fifth"]]"#;
        assert_eq!(
            parse_firefox_suggestions(ok),
            vec!["ziglang", "zig download", "zig tutorial", "zig build"]
        );
        assert!(parse_firefox_suggestions("").is_empty());
        assert!(parse_firefox_suggestions("not json").is_empty());
        assert!(parse_firefox_suggestions(r#"["only_one"]"#).is_empty());
        assert!(parse_firefox_suggestions("{}").is_empty());
        assert!(parse_firefox_suggestions(&" ".repeat(256 * 1024 + 1)).is_empty());
    }

    #[test]
    fn completer_priority_caching_suppression_and_accept() {
        let mut c = Completer::new();
        let mut lookups = 0usize;

        // History wins and is looked up once per query.
        let first = c.compute(
            "ru",
            true,
            false,
            false,
            Some("Rust Rover"),
            Some("rustlang"),
            |_| {
                lookups += 1;
                Some("rust book".to_owned())
            },
        );
        assert_eq!(
            first,
            Some(&Completion {
                full: "rust book".to_owned(),
                suffix: "st book".to_owned(),
                source: CompletionSource::History,
            })
        );
        let _ = c.compute(
            "ru",
            true,
            false,
            false,
            Some("Rust Rover"),
            Some("rustlang"),
            |_| {
                lookups += 1;
                Some("other".to_owned())
            },
        );
        assert_eq!(lookups, 1);

        // Word accept returns first word including leading separator.
        assert_eq!(c.accept_word("ru"), Some("rust".to_owned()));

        // Invalidating history falls back to top hit, then web suggestion.
        c.invalidate_history();
        let top = c.compute(
            "Ru",
            true,
            false,
            false,
            Some("Rust Rover"),
            Some("rustlang"),
            |_| None,
        );
        assert_eq!(top.unwrap().source, CompletionSource::TopHit);
        assert_eq!(top.unwrap().suffix, "st Rover");
        assert_eq!(c.accept_full("Ru"), Some("Rust Rover".to_owned()));

        let web = c.compute(
            "Ru",
            true,
            false,
            false,
            Some("Other"),
            Some("rustlang"),
            |_| None,
        );
        assert_eq!(web.unwrap().source, CompletionSource::WebSuggestion);
        assert_eq!(web.unwrap().suffix, "stlang");

        // Exact match, backspace, caret mid-text, IME, and link row all suppress.
        assert!(
            c.compute("rust", true, false, false, Some("Rust"), None, |_| None)
                .is_none()
        );
        assert!(
            c.compute("ru", false, false, false, Some("Rust"), None, |_| None)
                .is_none()
        );
        assert!(
            c.compute("ru", true, true, false, Some("Rust"), None, |_| None)
                .is_none()
        );
        assert!(
            c.compute("ru", true, false, true, Some("Rust"), None, |_| None)
                .is_none()
        );

        c.note_backspace();
        assert!(
            c.compute("ru", true, false, false, Some("Rust"), None, |_| None)
                .is_none()
        );
        c.note_text_inserted();
        assert!(
            c.compute("ru", true, false, false, Some("Rust"), None, |_| None)
                .is_some()
        );
    }

    #[test]
    fn next_word_end_matches_reference_algorithm() {
        assert_eq!(next_word_end("st book"), 2);
        assert_eq!(next_word_end(" book"), 5);
        assert_eq!(next_word_end("   ---"), 6);
        assert_eq!(next_word_end("foo_bar baz"), 7);
        assert_eq!(next_word_end(" café latte"), 6); // ' ' + "café" (5 bytes)
    }
}
