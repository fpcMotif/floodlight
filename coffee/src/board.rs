//! Clipboard board state, filtering, file inspection, preview temp files, and Cmd-K menu specs.
//!
//! Mirrors `app/src/board.zig`, the extension/facts rules in `app/src/clipboard/model.zig`,
//! and the 6-item actions menu in `app/src/shell.zig`.

use std::ffi::OsStr;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use crate::store::{
    ContentKind, Counts, Entry, EntryKind, MAX_IMAGE_BYTES, SEARCH_LIMIT, Store, file_type_label,
    shown_head,
};

/// Minimum interval between consecutive selection moves before detail loading runs immediately.
pub const HELD_KEY_GAP_SECS: f64 = 0.15;
/// Maximum bytes read from a text file for the inspector preview.
pub const TEXT_PREVIEW_BYTES: usize = 16 * 1024;
/// Maximum lines shown in the code preview.
pub const MAX_CODE_LINES: usize = 40;
/// Maximum lines shown in the plain text preview.
pub const MAX_PLAIN_LINES: usize = 40;
/// Maximum lines shown in the link preview.
pub const MAX_LINK_LINES: usize = 6;

const MAX_LINE_BYTES: usize = 200;
const PNG_MAGIC: &[u8] = b"\x89PNG\r\n\x1a\n";
const PREVIEW_DIR_NAME: &str = "NanospotPreviews";

const BOARD_IMAGE_EXTENSIONS: &[&str] = &[
    "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "avif", "svg",
    "ico", "icns",
];

const VIDEO_EXTENSIONS: &[&str] = &[
    "mp4", "mov", "m4v", "webm", "mkv", "avi", "wmv", "flv", "ts", "mpg", "mpeg",
];

const TEXT_EXTENSIONS: &[&str] = &[
    "json",
    "py",
    "swift",
    "js",
    "mjs",
    "cjs",
    "ts",
    "mts",
    "cts",
    "jsx",
    "tsx",
    "rs",
    "go",
    "c",
    "cpp",
    "cc",
    "cxx",
    "h",
    "hpp",
    "hh",
    "hxx",
    "m",
    "mm",
    "cs",
    "java",
    "kt",
    "kts",
    "rb",
    "php",
    "sh",
    "bash",
    "zsh",
    "fish",
    "sql",
    "md",
    "markdown",
    "mdown",
    "mkdn",
    "txt",
    "text",
    "log",
    "csv",
    "tsv",
    "rtf",
    "env",
    "ini",
    "conf",
    "cfg",
    "properties",
    "zig",
    "toml",
    "yaml",
    "yml",
    "xml",
    "html",
    "css",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BoardFilter {
    All,
    Text,
    Files,
    Images,
}

impl BoardFilter {
    pub const ALL: [BoardFilter; 4] = [
        BoardFilter::All,
        BoardFilter::Text,
        BoardFilter::Files,
        BoardFilter::Images,
    ];

    pub const fn label(self) -> &'static str {
        match self {
            BoardFilter::All => "All",
            BoardFilter::Text => "Text",
            BoardFilter::Files => "Files",
            BoardFilter::Images => "Images",
        }
    }

    pub const fn symbol(self) -> &'static str {
        match self {
            BoardFilter::All => "sparkle.magnifyingglass",
            BoardFilter::Text => "doc.text.fill",
            BoardFilter::Files => "doc.fill",
            BoardFilter::Images => "photo.fill",
        }
    }

    pub const fn sentence_noun(self) -> &'static str {
        match self {
            BoardFilter::All => "entries",
            BoardFilter::Text => "text",
            BoardFilter::Files => "files",
            BoardFilter::Images => "images",
        }
    }

    pub fn includes(&self, e: &Entry) -> bool {
        match self {
            BoardFilter::All => true,
            BoardFilter::Text => e.kind == EntryKind::Text,
            BoardFilter::Files => e.kind == EntryKind::File,
            BoardFilter::Images => e.kind == EntryKind::Image,
        }
    }

    pub const fn from_index(idx: usize) -> Option<BoardFilter> {
        match idx {
            0 => Some(BoardFilter::All),
            1 => Some(BoardFilter::Text),
            2 => Some(BoardFilter::Files),
            3 => Some(BoardFilter::Images),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MenuAction {
    Paste,
    Copy,
    QuickLook,
    Reveal,
    TogglePin,
    Delete,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MenuItemSpec {
    pub action: MenuAction,
    pub title: String,
    pub chord: &'static str,
    pub enabled: bool,
    pub separator_before: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FileFacts {
    pub exists: bool,
    pub is_dir: bool,
    pub size: Option<u64>,
    pub type_label: String,
    pub text_preview: Option<String>,
    pub truncated: bool,
}

pub fn is_image_extension(path: &Path) -> bool {
    extension_in(path, BOARD_IMAGE_EXTENSIONS)
}

pub fn is_video_extension(path: &Path) -> bool {
    extension_in(path, VIDEO_EXTENSIONS)
}

pub fn is_text_extension(path: &Path) -> bool {
    extension_in(path, TEXT_EXTENSIONS)
}

fn extension_in(path: &Path, set: &[&str]) -> bool {
    let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
        return false;
    };
    set.iter()
        .any(|candidate| ext.eq_ignore_ascii_case(candidate))
}

/// Returns `"Paste to {name}"` when accessibility paste delivery is trusted and a target app is
/// known, or `"Copy"` otherwise.
pub fn paste_label(paste_target_name: &str, ax_trusted: bool) -> String {
    if ax_trusted && !paste_target_name.is_empty() {
        format!("Paste to {paste_target_name}")
    } else {
        "Copy".to_string()
    }
}

/// Builds the 6-item `Cmd-K` actions menu matching `app/src/shell.zig`.
pub fn menu_items(entry: &Entry, paste_label: &str) -> Vec<MenuItemSpec> {
    vec![
        MenuItemSpec {
            action: MenuAction::Paste,
            title: paste_label.to_string(),
            chord: "\r",
            enabled: true,
            separator_before: false,
        },
        MenuItemSpec {
            action: MenuAction::Copy,
            title: "Copy".to_string(),
            chord: "cmd-c",
            enabled: true,
            separator_before: false,
        },
        MenuItemSpec {
            action: MenuAction::QuickLook,
            title: "Quick Look".to_string(),
            chord: " ",
            enabled: entry.previewable(),
            separator_before: true,
        },
        MenuItemSpec {
            action: MenuAction::Reveal,
            title: "Show in Finder".to_string(),
            chord: "cmd-r",
            enabled: entry.file_path().is_some(),
            separator_before: false,
        },
        MenuItemSpec {
            action: MenuAction::TogglePin,
            title: if entry.pinned_at.is_some() {
                "Unpin"
            } else {
                "Pin"
            }
            .to_string(),
            chord: "cmd-.",
            enabled: true,
            separator_before: true,
        },
        MenuItemSpec {
            action: MenuAction::Delete,
            title: "Delete".to_string(),
            chord: "cmd-d",
            enabled: true,
            separator_before: false,
        },
    ]
}

/// Writes `image_bytes` as `$TMPDIR/NanospotPreviews/<id>.png` (mode `0o600`), converting
/// non-PNG formats (such as AVIF or TIFF) to PNG via `crate::mac::image_to_png`.
pub fn preview_temp_path(entry: &Entry, image_bytes: &[u8]) -> Option<PathBuf> {
    let tmp = std::env::var_os("TMPDIR")
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/tmp".into());
    preview_temp_path_in(&tmp, entry, image_bytes)
}

fn preview_temp_path_in(tmp_root: &OsStr, entry: &Entry, image_bytes: &[u8]) -> Option<PathBuf> {
    if image_bytes.is_empty() {
        return None;
    }
    let converted;
    let png_bytes: &[u8] = if image_bytes.starts_with(PNG_MAGIC) {
        image_bytes
    } else {
        converted = crate::mac::image_to_png(image_bytes)?;
        if converted.is_empty() {
            return None;
        }
        &converted
    };

    let tmp_lossy = tmp_root.to_string_lossy();
    let base = tmp_lossy.trim_end_matches('/');
    let dir = if base.is_empty() {
        PathBuf::from("/").join(PREVIEW_DIR_NAME)
    } else {
        PathBuf::from(base).join(PREVIEW_DIR_NAME)
    };
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)
        .ok()?;

    let path = dir.join(format!("{}.png", entry.id));
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)
        .ok()?;
    let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
    if file.write_all(png_bytes).is_err() {
        let _ = fs::remove_file(&path);
        return None;
    }
    Some(path)
}

pub struct BoardState {
    pub query: String,
    pub filter: BoardFilter,
    pub selected: usize,
    pub counts: Counts,
    pub failed: bool,
    pub stale: bool,
    pub entries: Vec<Entry>,
    pub last_move_at: Option<f64>,
    pub detail_deferred: bool,
    pub facts_id: Option<i64>,
    pub facts: Option<FileFacts>,
    pub preview_image: Option<(i64, Vec<u8>)>,
    full_entries: Vec<Entry>,
    last_query: String,
    last_truncated: bool,
}

impl Default for BoardState {
    fn default() -> Self {
        Self::new()
    }
}

impl BoardState {
    pub fn new() -> Self {
        Self {
            query: String::new(),
            filter: BoardFilter::All,
            selected: 0,
            counts: Counts::default(),
            failed: false,
            stale: true,
            entries: Vec::new(),
            last_move_at: None,
            detail_deferred: false,
            facts_id: None,
            facts: None,
            preview_image: None,
            full_entries: Vec::new(),
            last_query: String::new(),
            last_truncated: false,
        }
    }

    /// Queries the store when stale or when `query` changed; narrows in-memory when extending a
    /// non-empty, non-truncated, non-stale query. Preserves selection by `entry.id` on same-query
    /// refreshes.
    pub fn refresh(&mut self, store: &Store, query: &str, now: f64) {
        let _ = now;
        self.query = query.to_string();
        if !self.stale && !self.failed && query == self.last_query {
            return;
        }

        let same_query = query == self.last_query;
        let kept_id = if same_query {
            self.selected_entry().map(|e| e.id)
        } else {
            None
        };

        if self.can_narrow(query) {
            self.full_entries.retain(|e| e.matches(query));
            self.last_query = query.to_string();
            self.last_truncated = false;
            self.failed = false;
            self.stale = false;
            self.counts = count_entries(&self.full_entries);
            self.apply_filter_and_restore(kept_id);
            return;
        }

        let trimmed = query.trim_matches(' ');
        let limit = if trimmed.is_empty() {
            usize::MAX
        } else {
            SEARCH_LIMIT
        };
        match store.list_entries(query, limit) {
            Ok(rows) => {
                self.last_truncated = !trimmed.is_empty() && rows.len() >= SEARCH_LIMIT;
                self.full_entries = rows;
                self.last_query = query.to_string();
                self.failed = false;
                self.stale = false;
                self.counts = count_entries(&self.full_entries);
                self.apply_filter_and_restore(kept_id);
            }
            Err(_) => {
                self.full_entries.clear();
                self.entries.clear();
                self.counts = Counts::default();
                self.selected = 0;
                self.failed = true;
                self.stale = true;
                self.last_truncated = false;
                self.release_detail();
            }
        }
    }

    /// Re-queries after re-opening a retained board session, preferring the newest matching entry
    /// copied after `hidden_at`, otherwise restoring `keep_id` if still visible.
    pub fn refresh_preserving_or_newest(
        &mut self,
        store: &Store,
        query: &str,
        keep_id: Option<i64>,
        hidden_at: f64,
        now: f64,
    ) {
        self.stale = true;
        self.refresh(store, query, now);
        if self.entries.is_empty() {
            self.selected = 0;
            self.release_detail();
            return;
        }
        let mut newest_at = hidden_at;
        let mut newest_idx = None;
        for (i, e) in self.entries.iter().enumerate() {
            if e.created_at > newest_at {
                newest_at = e.created_at;
                newest_idx = Some(i);
            }
        }
        if let Some(i) = newest_idx {
            self.selected = i;
        } else if let Some(id) = keep_id
            && let Some(i) = self.entries.iter().position(|e| e.id == id)
        {
            self.selected = i;
        } else {
            self.selected = 0;
        }
        if self.selected_entry().map(|e| e.id) != self.facts_id {
            self.release_detail();
        }
    }

    pub fn set_filter(&mut self, filter: BoardFilter) {
        self.filter = filter;
        self.apply_filter();
        self.selected = 0;
        if self.selected_entry().map(|e| e.id) != self.facts_id {
            self.release_detail();
        }
    }

    pub fn count_for(&self, filter: BoardFilter) -> usize {
        match filter {
            BoardFilter::All => self.counts.all,
            BoardFilter::Text => self.counts.text,
            BoardFilter::Files => self.counts.files,
            BoardFilter::Images => self.counts.images,
        }
    }

    pub fn selected_entry(&self) -> Option<&Entry> {
        self.entries.get(self.selected)
    }

    pub fn move_selection(&mut self, down: bool, now: f64) -> bool {
        if self.entries.is_empty() {
            return false;
        }
        let next = if down {
            (self.selected + 1).min(self.entries.len() - 1)
        } else {
            self.selected.saturating_sub(1)
        };
        if next == self.selected {
            return false;
        }
        self.selected = next;
        self.record_move(now);
        self.release_detail();
        true
    }

    pub fn select_index(&mut self, idx: usize, now: f64) {
        if self.entries.is_empty() {
            return;
        }
        let clamped = idx.min(self.entries.len() - 1);
        if clamped == self.selected {
            return;
        }
        self.selected = clamped;
        self.record_move(now);
        self.release_detail();
    }

    /// Loads `FileFacts` and any preview image for the current selection unless suppressed by the
    /// held-key debounce window.
    pub fn ensure_facts(&mut self, store: &Store, now: f64) {
        let Some(entry) = self.entries.get(self.selected) else {
            self.release_detail();
            return;
        };
        if self.facts_id == Some(entry.id) {
            return;
        }
        if self.detail_deferred {
            if let Some(prev) = self.last_move_at
                && now.is_finite()
                && now - prev >= 0.0
                && now - prev < HELD_KEY_GAP_SECS
            {
                return;
            }
            self.detail_deferred = false;
        }
        self.load_detail(store);
    }

    /// Immediately loads detail for the current selection, clearing any held-key deferral.
    pub fn flush_deferred_detail(&mut self, store: &Store) {
        self.detail_deferred = false;
        self.load_detail(store);
    }

    pub fn toggle_pin(
        &mut self,
        store: &mut Store,
        entry_id: i64,
        now: f64,
    ) -> Result<Option<f64>, String> {
        let pinned_at = store.toggle_pin(entry_id, now)?;
        self.stale = true;
        let answered = self.last_query.clone();
        self.refresh(store, &answered, now);
        Ok(pinned_at)
    }

    /// Deletes `entry_id` from SQLite and updates the loaded board rows, counts, and selection
    /// in place without re-querying SQLite.
    pub fn delete_entry(&mut self, store: &mut Store, entry_id: i64) -> Result<bool, String> {
        let deleted = store.delete_entry(entry_id)?;
        if !deleted {
            return Ok(false);
        }
        if self.facts_id == Some(entry_id) {
            self.facts_id = None;
            self.facts = None;
        }
        if self
            .preview_image
            .as_ref()
            .is_some_and(|(id, _)| *id == entry_id)
        {
            self.preview_image = None;
        }
        let prev_selected = self.selected;
        let prev_selected_id = self.selected_entry().map(|e| e.id);
        self.full_entries.retain(|e| e.id != entry_id);
        self.counts = count_entries(&self.full_entries);
        self.apply_filter();
        if self.entries.is_empty() {
            self.selected = 0;
            self.release_detail();
        } else if let Some(sel_id) = prev_selected_id
            && sel_id != entry_id
            && let Some(idx) = self.entries.iter().position(|e| e.id == sel_id)
        {
            self.selected = idx;
        } else {
            self.selected = prev_selected.min(self.entries.len() - 1);
        }
        if self.selected_entry().map(|e| e.id) != self.facts_id {
            self.release_detail();
        }
        Ok(true)
    }

    pub fn release_detail(&mut self) {
        self.facts_id = None;
        self.facts = None;
        self.preview_image = None;
    }

    pub fn forget(&mut self) {
        self.query.clear();
        self.filter = BoardFilter::All;
        self.selected = 0;
        self.counts = Counts::default();
        self.failed = false;
        self.stale = true;
        self.entries.clear();
        self.last_move_at = None;
        self.detail_deferred = false;
        self.full_entries.clear();
        self.last_query.clear();
        self.last_truncated = false;
        self.release_detail();
    }

    /// Returns true if any row matching the current query (even if hidden by a kind filter) is
    /// marked sensitive or originates from a sensitive source app.
    pub fn has_sensitive_match(&self) -> bool {
        self.full_entries.iter().any(Entry::is_sensitive)
    }

    /// Splits `text` into at most `max_lines` lines, capping each line to 200 UTF-8 bytes (with
    /// trailing `…` when clipped). Returns `(lines, more_lines_truncated)`.
    pub fn code_lines(text: &str, max_lines: usize) -> (Vec<String>, bool) {
        let mut iter = text.split('\n');
        let mut lines = Vec::with_capacity(max_lines);
        for _ in 0..max_lines {
            let Some(raw) = iter.next() else {
                return (lines, false);
            };
            lines.push(cap_line(raw));
        }
        let truncated = iter.next().is_some();
        (lines, truncated)
    }

    fn can_narrow(&self, query: &str) -> bool {
        if self.stale
            || self.failed
            || self.last_truncated
            || self.full_entries.len() >= SEARCH_LIMIT
        {
            return false;
        }
        let prev = self.last_query.trim_matches(' ');
        let next = query.trim_matches(' ');
        !prev.is_empty() && next.starts_with(prev)
    }

    fn record_move(&mut self, now: f64) {
        self.detail_deferred = self.last_move_at.is_some_and(|prev| {
            now.is_finite() && now - prev >= 0.0 && now - prev < HELD_KEY_GAP_SECS
        });
        self.last_move_at = Some(now);
    }

    fn apply_filter(&mut self) {
        self.entries = match self.filter {
            BoardFilter::All => self.full_entries.clone(),
            _ => self
                .full_entries
                .iter()
                .filter(|e| self.filter.includes(e))
                .cloned()
                .collect(),
        };
    }

    fn apply_filter_and_restore(&mut self, kept_id: Option<i64>) {
        self.apply_filter();
        self.selected = kept_id
            .and_then(|id| self.entries.iter().position(|e| e.id == id))
            .unwrap_or(0);
        if self.selected_entry().map(|e| e.id) != self.facts_id {
            self.release_detail();
        }
    }

    fn load_detail(&mut self, store: &Store) {
        let Some(entry) = self.entries.get(self.selected).cloned() else {
            self.release_detail();
            return;
        };
        if self.facts_id == Some(entry.id) {
            return;
        }

        let (facts, preview_image) = if entry.kind == EntryKind::Image {
            let facts = FileFacts {
                exists: entry.previewable(),
                is_dir: false,
                size: (entry.byte_count > 0).then_some(entry.byte_count),
                type_label: "Image".to_string(),
                text_preview: None,
                truncated: false,
            };
            let image = store
                .load_image_bytes(&entry)
                .map(|bytes| (entry.id, bytes));
            (facts, image)
        } else if let Some(path_str) = entry.file_path() {
            let path = Path::new(path_str);
            match fs::metadata(path) {
                Ok(meta) => {
                    let is_dir = meta.is_dir();
                    let raw_size = meta.len();
                    let size = (!is_dir && raw_size > 0).then_some(raw_size);
                    let type_label = file_type_label(path, is_dir);
                    let mut preview_image = None;
                    let mut text_preview = None;
                    let mut truncated = false;
                    if !is_dir && raw_size > 0 {
                        if is_image_extension(path) && raw_size <= MAX_IMAGE_BYTES as u64 {
                            if let Some(bytes) = read_bounded(path, MAX_IMAGE_BYTES) {
                                preview_image = Some((entry.id, bytes));
                            }
                        } else if is_text_extension(path)
                            && let Some((text, cut)) = read_text_preview(path, raw_size)
                        {
                            text_preview = Some(text);
                            truncated = cut;
                        }
                    }
                    (
                        FileFacts {
                            exists: true,
                            is_dir,
                            size,
                            type_label,
                            text_preview,
                            truncated,
                        },
                        preview_image,
                    )
                }
                Err(_) => (
                    FileFacts {
                        exists: false,
                        is_dir: false,
                        size: None,
                        type_label: file_type_label(path, false),
                        text_preview: None,
                        truncated: false,
                    },
                    None,
                ),
            }
        } else {
            let type_label = match entry.content_kind {
                ContentKind::Link => "Link",
                ContentKind::Code => "Code",
                ContentKind::Color => "Color",
                ContentKind::Plain | ContentKind::Path => "Text",
            }
            .to_string();
            (
                FileFacts {
                    exists: false,
                    is_dir: false,
                    size: None,
                    type_label,
                    text_preview: None,
                    truncated: false,
                },
                None,
            )
        };

        self.facts_id = Some(entry.id);
        self.facts = Some(facts);
        self.preview_image = preview_image;
    }
}

fn count_entries(entries: &[Entry]) -> Counts {
    let mut counts = Counts::default();
    for entry in entries {
        match entry.kind {
            EntryKind::Text => counts.text += 1,
            EntryKind::File => counts.files += 1,
            EntryKind::Image => counts.images += 1,
        }
    }
    counts.all = counts.text + counts.files + counts.images;
    counts
}

fn read_bounded(path: &Path, max_bytes: usize) -> Option<Vec<u8>> {
    let file = File::open(path).ok()?;
    let limit = max_bytes as u64;
    let mut bytes = Vec::new();
    file.take(limit.saturating_add(1))
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.is_empty() || bytes.len() > max_bytes {
        return None;
    }
    Some(bytes)
}

fn read_text_preview(path: &Path, raw_size: u64) -> Option<(String, bool)> {
    let file = File::open(path).ok()?;
    let cap = raw_size.min(TEXT_PREVIEW_BYTES as u64) as usize;
    let mut buf = Vec::with_capacity(cap);
    file.take(TEXT_PREVIEW_BYTES as u64)
        .read_to_end(&mut buf)
        .ok()?;
    let truncated = raw_size > TEXT_PREVIEW_BYTES as u64;
    let slice = if truncated {
        trim_incomplete_utf8_tail(&buf)
    } else {
        buf.as_slice()
    };
    Some((String::from_utf8_lossy(slice).into_owned(), truncated))
}

fn trim_incomplete_utf8_tail(bytes: &[u8]) -> &[u8] {
    match std::str::from_utf8(bytes) {
        Ok(_) => bytes,
        Err(err) => {
            if err.error_len().is_none() {
                &bytes[..err.valid_up_to()]
            } else {
                let mut end = bytes.len();
                let mut checked = 0;
                while end > 0 && checked < 4 && (bytes[end - 1] & 0xC0) == 0x80 {
                    end -= 1;
                    checked += 1;
                }
                if end > 0 && checked < 4 && bytes[end - 1] >= 0xC0 {
                    let needed = match bytes[end - 1] {
                        0xC0..=0xDF => 2,
                        0xE0..=0xEF => 3,
                        0xF0..=0xF7 => 4,
                        _ => 1,
                    };
                    if checked + 1 < needed {
                        return &bytes[..end - 1];
                    }
                }
                bytes
            }
        }
    }
}

fn cap_line(raw: &str) -> String {
    let line = raw.strip_suffix('\r').unwrap_or(raw);
    let (_head, cut) = shown_head(line, 1);
    if !cut {
        return line.to_string();
    }
    const ELLIPSIS: &str = "\u{2026}";
    let mut end = MAX_LINE_BYTES - ELLIPSIS.len();
    let bytes = line.as_bytes();
    while end > 0 && (bytes[end] & 0xC0) == 0x80 {
        end -= 1;
    }
    let mut out = String::with_capacity(end + ELLIPSIS.len());
    out.push_str(&line[..end]);
    out.push_str(ELLIPSIS);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::ClipboardSnapshot;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> Self {
            static COUNTER: AtomicUsize = AtomicUsize::new(0);
            let n = COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "nanospot-board-test-{}-{}-{n}",
                std::process::id(),
                tag
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).expect("create temp dir");
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn make_entry(id: i64, kind: EntryKind, text: &str, pinned_at: Option<f64>) -> Entry {
        Entry {
            id,
            kind,
            text: text.to_string(),
            created_at: 100.0 + id as f64,
            source: "com.apple.Notes".to_string(),
            source_name: "Notes".to_string(),
            pinned_at,
            width: 0,
            height: 0,
            byte_count: 0,
            hash: None,
            thumbnail: None,
            image_format: String::new(),
            stored_bytes: 0,
            compacted: false,
            content_kind: ContentKind::Plain,
            content_detail: String::new(),
            sensitive: false,
        }
    }

    fn capture_file(store: &mut Store, path: &Path, now: f64) {
        let snap = ClipboardSnapshot {
            files: vec![path.to_path_buf()],
            source_bundle: "com.apple.finder".to_string(),
            source_name: "Finder".to_string(),
            ..Default::default()
        };
        store.capture_snapshot(&snap, now).expect("capture file");
    }

    #[test]
    fn filter_metadata_and_membership() {
        assert_eq!(
            BoardFilter::ALL,
            [
                BoardFilter::All,
                BoardFilter::Text,
                BoardFilter::Files,
                BoardFilter::Images
            ]
        );
        assert_eq!(BoardFilter::from_index(0), Some(BoardFilter::All));
        assert_eq!(BoardFilter::from_index(1), Some(BoardFilter::Text));
        assert_eq!(BoardFilter::from_index(2), Some(BoardFilter::Files));
        assert_eq!(BoardFilter::from_index(3), Some(BoardFilter::Images));
        assert_eq!(BoardFilter::from_index(4), None);

        assert_eq!(BoardFilter::All.label(), "All");
        assert_eq!(BoardFilter::All.symbol(), "sparkle.magnifyingglass");
        assert_eq!(BoardFilter::All.sentence_noun(), "entries");
        assert_eq!(BoardFilter::Text.symbol(), "doc.text.fill");
        assert_eq!(BoardFilter::Text.sentence_noun(), "text");
        assert_eq!(BoardFilter::Files.symbol(), "doc.fill");
        assert_eq!(BoardFilter::Files.sentence_noun(), "files");
        assert_eq!(BoardFilter::Images.symbol(), "photo.fill");
        assert_eq!(BoardFilter::Images.sentence_noun(), "images");

        let text = make_entry(1, EntryKind::Text, "hello", None);
        let file = make_entry(2, EntryKind::File, "/tmp/a.txt", None);
        let img = make_entry(3, EntryKind::Image, "Shot", None);

        assert!(BoardFilter::All.includes(&text));
        assert!(BoardFilter::All.includes(&file));
        assert!(BoardFilter::All.includes(&img));
        assert!(BoardFilter::Text.includes(&text));
        assert!(!BoardFilter::Text.includes(&file));
        assert!(BoardFilter::Files.includes(&file));
        assert!(!BoardFilter::Files.includes(&img));
        assert!(BoardFilter::Images.includes(&img));
        assert!(!BoardFilter::Images.includes(&text));
    }

    #[test]
    fn extension_sets_match_model() {
        let images = [
            "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "avif",
            "svg", "ico", "icns",
        ];
        assert_eq!(BOARD_IMAGE_EXTENSIONS.len(), 14);
        for ext in images {
            assert!(is_image_extension(Path::new(&format!("a.{ext}"))));
            assert!(is_image_extension(Path::new(&format!(
                "a.{}",
                ext.to_ascii_uppercase()
            ))));
        }
        assert!(!is_image_extension(Path::new("a.mp4")));
        assert!(!is_image_extension(Path::new("noext")));

        let videos = [
            "mp4", "mov", "m4v", "webm", "mkv", "avi", "wmv", "flv", "ts", "mpg", "mpeg",
        ];
        assert_eq!(VIDEO_EXTENSIONS.len(), 11);
        for ext in videos {
            assert!(is_video_extension(Path::new(&format!("v.{ext}"))));
        }
        assert!(!is_video_extension(Path::new("v.png")));

        assert_eq!(TEXT_EXTENSIONS.len(), 56);
        for ext in [
            "json",
            "py",
            "swift",
            "js",
            "mjs",
            "cjs",
            "ts",
            "mts",
            "cts",
            "jsx",
            "tsx",
            "rs",
            "go",
            "c",
            "cpp",
            "cc",
            "cxx",
            "h",
            "hpp",
            "hh",
            "hxx",
            "m",
            "mm",
            "cs",
            "java",
            "kt",
            "kts",
            "rb",
            "php",
            "sh",
            "bash",
            "zsh",
            "fish",
            "sql",
            "md",
            "markdown",
            "mdown",
            "mkdn",
            "txt",
            "text",
            "log",
            "csv",
            "tsv",
            "rtf",
            "env",
            "ini",
            "conf",
            "cfg",
            "properties",
            "zig",
            "toml",
            "yaml",
            "yml",
            "xml",
            "html",
            "css",
        ] {
            assert!(is_text_extension(Path::new(&format!("f.{ext}"))));
        }
        assert!(!is_text_extension(Path::new("f.png")));
        assert!(!is_text_extension(Path::new(".env")));
    }

    #[test]
    fn paste_label_and_menu_items() {
        assert_eq!(paste_label("Notes", true), "Paste to Notes");
        assert_eq!(paste_label("Notes", false), "Copy");
        assert_eq!(paste_label("", true), "Copy");

        let dir = TempDir::new("menu");
        let file_path = dir.path().join("doc.txt");
        fs::write(&file_path, "hi").expect("write");

        let file_entry = make_entry(1, EntryKind::File, &file_path.to_string_lossy(), None);
        let items = menu_items(&file_entry, "Paste to Safari");
        assert_eq!(items.len(), 6);
        assert_eq!(items[0].action, MenuAction::Paste);
        assert_eq!(items[0].title, "Paste to Safari");
        assert_eq!(items[0].chord, "\r");
        assert!(items[0].enabled);
        assert!(!items[0].separator_before);

        assert_eq!(items[1].action, MenuAction::Copy);
        assert_eq!(items[1].title, "Copy");
        assert_eq!(items[1].chord, "cmd-c");
        assert!(!items[1].separator_before);

        assert_eq!(items[2].action, MenuAction::QuickLook);
        assert_eq!(items[2].title, "Quick Look");
        assert_eq!(items[2].chord, " ");
        assert!(items[2].enabled);
        assert!(items[2].separator_before);

        assert_eq!(items[3].action, MenuAction::Reveal);
        assert_eq!(items[3].title, "Show in Finder");
        assert_eq!(items[3].chord, "cmd-r");
        assert!(items[3].enabled);
        assert!(!items[3].separator_before);

        assert_eq!(items[4].action, MenuAction::TogglePin);
        assert_eq!(items[4].title, "Pin");
        assert_eq!(items[4].chord, "cmd-.");
        assert!(items[4].separator_before);

        assert_eq!(items[5].action, MenuAction::Delete);
        assert_eq!(items[5].title, "Delete");
        assert_eq!(items[5].chord, "cmd-d");
        assert!(!items[5].separator_before);

        let mut pinned_text = make_entry(2, EntryKind::Text, "plain", Some(42.0));
        pinned_text.content_kind = ContentKind::Plain;
        let text_items = menu_items(&pinned_text, "Copy");
        assert!(!text_items[2].enabled);
        assert!(!text_items[3].enabled);
        assert_eq!(text_items[4].title, "Unpin");
    }

    #[test]
    fn refresh_counts_narrowing_and_pin_selection_preservation() {
        let dir = TempDir::new("board");
        let file_path = dir.path().join("alpha.txt");
        fs::write(&file_path, "content").expect("write");

        let mut store = Store::open_in_memory().expect("store");
        store
            .capture_text("alpha one", "com.apple.Notes", "Notes", 10.0)
            .expect("cap");
        store
            .capture_text("alpha two", "com.apple.Notes", "Notes", 20.0)
            .expect("cap");
        store
            .capture_text("beta secret", "com.1password.1password", "1Password", 30.0)
            .expect("cap");
        capture_file(&mut store, &file_path, 40.0);

        let mut board = BoardState::new();
        assert!(board.stale);
        board.refresh(&store, "", 50.0);
        assert!(!board.stale);
        assert!(!board.failed);
        assert_eq!(board.count_for(BoardFilter::All), 4);
        assert_eq!(board.count_for(BoardFilter::Text), 3);
        assert_eq!(board.count_for(BoardFilter::Files), 1);
        assert_eq!(board.count_for(BoardFilter::Images), 0);
        assert!(board.has_sensitive_match());

        // Filter to files hides sensitive text from `entries`, while `has_sensitive_match` still
        // reports true for the answered query and `counts` remain intact across chips.
        board.set_filter(BoardFilter::Files);
        assert_eq!(board.entries.len(), 1);
        assert_eq!(board.count_for(BoardFilter::Text), 3);
        assert!(board.has_sensitive_match());

        board.set_filter(BoardFilter::All);
        assert_eq!(board.entries.len(), 4);

        // Select the oldest item ("alpha one"), then pin it — selection follows its id to index 0.
        let oldest_idx = board.entries.len() - 1;
        let oldest_id = board.entries[oldest_idx].id;
        board.select_index(oldest_idx, 50.0);
        let pin = board.toggle_pin(&mut store, oldest_id, 55.0).expect("pin");
        assert_eq!(pin, Some(55.0));
        assert_eq!(board.selected, 0);
        assert_eq!(board.selected_entry().map(|e| e.id), Some(oldest_id));

        // Non-truncated non-empty query narrows in-memory even if another row is inserted into
        // SQLite without marking the board stale.
        board.refresh(&store, "alpha", 60.0);
        assert_eq!(board.entries.len(), 3);
        assert!(!board.has_sensitive_match());

        store
            .capture_text("alpha one late", "com.apple.Notes", "Notes", 61.0)
            .expect("late cap");
        board.refresh(&store, "alpha one", 62.0);
        assert_eq!(board.entries.len(), 1);
        assert_eq!(board.entries[0].text, "alpha one");
        assert_eq!(board.count_for(BoardFilter::All), 1);
        assert_eq!(board.count_for(BoardFilter::Text), 1);
        assert_eq!(board.count_for(BoardFilter::Files), 0);

        // Truncated query (> SEARCH_LIMIT) must NOT narrow in-memory.
        let mut big = Store::open_in_memory().expect("big store");
        for i in 0..(SEARCH_LIMIT + 5) {
            big.capture_text(
                &format!("match-{i:03}"),
                "com.apple.Notes",
                "Notes",
                100.0 + i as f64,
            )
            .expect("cap");
        }
        let mut big_board = BoardState::new();
        big_board.refresh(&big, "match-", 500.0);
        assert_eq!(big_board.entries.len(), SEARCH_LIMIT);
        assert!(big_board.last_truncated);
        // "match-000" is older than the newest 200 items, so SQLite finds it only if not narrowed.
        big_board.refresh(&big, "match-000", 501.0);
        assert_eq!(big_board.entries.len(), 1);
        assert_eq!(big_board.entries[0].text, "match-000");
    }

    #[test]
    fn refresh_preserving_or_newest_picks_newer_copy() {
        let mut store = Store::open_in_memory().expect("store");
        store
            .capture_text("first", "com.apple.Notes", "Notes", 10.0)
            .expect("cap");
        store
            .capture_text("second", "com.apple.Notes", "Notes", 20.0)
            .expect("cap");
        let mut board = BoardState::new();
        board.refresh(&store, "", 25.0);
        let first_id = board.entries[1].id;

        // No copy after hidden_at -> keeps `first_id`.
        board.refresh_preserving_or_newest(&store, "", Some(first_id), 25.0, 30.0);
        assert_eq!(board.selected_entry().map(|e| e.id), Some(first_id));

        // New copy arrives after hidden_at -> selects newest instead of `first_id`.
        store
            .capture_text("third", "com.apple.Notes", "Notes", 35.0)
            .expect("cap");
        board.refresh_preserving_or_newest(&store, "", Some(first_id), 25.0, 40.0);
        assert_eq!(
            board.selected_entry().map(|e| e.text.as_str()),
            Some("third")
        );
    }

    #[test]
    fn delete_entry_updates_counts_and_clamps_selection_in_place() {
        let mut store = Store::open_in_memory().expect("store");
        store
            .capture_text("one", "com.apple.Notes", "Notes", 10.0)
            .expect("cap");
        store
            .capture_text("two", "com.apple.Notes", "Notes", 20.0)
            .expect("cap");
        store
            .capture_text("three", "com.apple.Notes", "Notes", 30.0)
            .expect("cap");

        let mut board = BoardState::new();
        board.refresh(&store, "", 40.0);
        let ids: Vec<i64> = board.entries.iter().map(|e| e.id).collect();
        assert_eq!(ids.len(), 3);

        // Delete an unseen row from DB directly; in-place delete of a loaded row must NOT re-query.
        store
            .capture_text("unseen", "com.apple.Notes", "Notes", 41.0)
            .expect("cap");

        // Select last row (index 2), delete it -> selection clamps to index 1.
        board.select_index(2, 42.0);
        assert!(board.delete_entry(&mut store, ids[2]).expect("delete"));
        assert_eq!(board.entries.len(), 2);
        assert_eq!(board.count_for(BoardFilter::All), 2);
        assert_eq!(board.count_for(BoardFilter::Text), 2);
        assert_eq!(board.selected, 1);
        assert_eq!(board.selected_entry().map(|e| e.id), Some(ids[1]));

        // Delete non-selected row 0 -> selection stays on ids[1] (now index 0).
        assert!(board.delete_entry(&mut store, ids[0]).expect("delete"));
        assert_eq!(board.entries.len(), 1);
        assert_eq!(board.selected, 0);
        assert_eq!(board.selected_entry().map(|e| e.id), Some(ids[1]));

        // Deleting missing id returns Ok(false).
        assert!(!board.delete_entry(&mut store, 999_999).expect("delete"));

        // Delete final row -> empty, selected == 0, counts == 0.
        assert!(board.delete_entry(&mut store, ids[1]).expect("delete"));
        assert!(board.entries.is_empty());
        assert_eq!(board.selected, 0);
        assert_eq!(board.count_for(BoardFilter::All), 0);
    }

    #[test]
    fn held_key_debounce_defers_and_flushes_facts() {
        let dir = TempDir::new("facts");
        let file_a = dir.path().join("a.txt");
        let file_b = dir.path().join("b.rs");
        let file_big = dir.path().join("big.txt");
        fs::write(&file_a, "hello a").expect("write a");
        fs::write(&file_b, "fn main() {}\n").expect("write b");
        fs::write(&file_big, "x".repeat(TEXT_PREVIEW_BYTES + 100)).expect("write big");

        let mut store = Store::open_in_memory().expect("store");
        capture_file(&mut store, &file_big, 10.0);
        capture_file(&mut store, &file_b, 20.0);
        capture_file(&mut store, &file_a, 30.0);

        let mut board = BoardState::new();
        board.refresh(&store, "", 35.0);
        board.ensure_facts(&store, 10.0);
        assert_eq!(
            board.facts.as_ref().and_then(|f| f.text_preview.as_deref()),
            Some("hello a")
        );

        // First move sets last_move_at without deferring.
        assert!(board.move_selection(true, 10.0));
        assert!(!board.detail_deferred);
        assert!(board.facts.is_none());

        // Second move within 0.15s sets detail_deferred.
        assert!(board.move_selection(true, 10.05));
        assert!(board.detail_deferred);
        board.ensure_facts(&store, 10.10);
        assert!(board.detail_deferred);
        assert!(board.facts.is_none());

        // Once gap elapses, ensure_facts loads the truncated preview.
        board.ensure_facts(&store, 10.25);
        assert!(!board.detail_deferred);
        let facts = board.facts.as_ref().expect("facts loaded");
        assert!(facts.exists);
        assert!(facts.truncated);
        assert_eq!(
            facts.text_preview.as_ref().map(String::len),
            Some(TEXT_PREVIEW_BYTES)
        );

        // Move back after the gap (not deferred), then bounce rapidly within 0.15s to trigger
        // deferral again and verify flush_deferred_detail loads immediately.
        assert!(board.move_selection(false, 10.30));
        assert!(!board.detail_deferred);
        assert!(board.move_selection(true, 10.35));
        assert!(board.detail_deferred);
        assert!(board.move_selection(false, 10.40));
        assert!(board.detail_deferred);
        board.flush_deferred_detail(&store);
        assert!(!board.detail_deferred);
        assert_eq!(
            board.facts.as_ref().map(|f| f.type_label.as_str()),
            Some("Source Code")
        );

        // Clamped move returns false.
        assert!(board.move_selection(false, 11.0));
        assert!(!board.move_selection(false, 11.01));
    }

    #[test]
    fn code_lines_truncation_and_utf8_safety() {
        let (lines, truncated) = BoardState::code_lines("a\nb\r\nc", 2);
        assert_eq!(lines, vec!["a", "b"]);
        assert!(truncated);

        let (lines, truncated) = BoardState::code_lines("a\nb\r\n", 3);
        assert_eq!(lines, vec!["a", "b", ""]);
        assert!(!truncated);

        let (lines, truncated) = BoardState::code_lines("", 4);
        assert_eq!(lines, vec![""]);
        assert!(!truncated);

        let long_ascii = "x".repeat(250);
        let (lines, truncated) = BoardState::code_lines(&long_ascii, 5);
        assert!(!truncated);
        assert_eq!(lines.len(), 1);
        assert!(lines[0].len() <= MAX_LINE_BYTES);
        assert!(lines[0].ends_with('\u{2026}'));

        let long_emoji = "\u{1F600}".repeat(60); // 240 bytes
        let (lines, truncated) = BoardState::code_lines(&long_emoji, 5);
        assert!(!truncated);
        assert!(lines[0].len() <= MAX_LINE_BYTES);
        assert!(lines[0].ends_with('\u{2026}'));
        assert!(std::str::from_utf8(lines[0].as_bytes()).is_ok());

        let exact = "z".repeat(MAX_LINE_BYTES);
        let (lines, truncated) = BoardState::code_lines(&exact, 5);
        assert!(!truncated);
        assert_eq!(lines[0], exact);
    }

    #[test]
    fn preview_temp_path_writes_png_with_0600_mode() {
        let dir = TempDir::new("preview");
        let entry = make_entry(42, EntryKind::Image, "Shot", None);
        let mut png = PNG_MAGIC.to_vec();
        png.extend_from_slice(b"fake-png-body");

        assert!(preview_temp_path_in(dir.path().as_os_str(), &entry, &[]).is_none());
        let path = preview_temp_path_in(dir.path().as_os_str(), &entry, &png).expect("written");
        assert_eq!(path, dir.path().join(PREVIEW_DIR_NAME).join("42.png"));
        assert_eq!(fs::read(&path).expect("read"), png);
        let mode = fs::metadata(&path).expect("meta").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let dir_mode = fs::metadata(dir.path().join(PREVIEW_DIR_NAME))
            .expect("dir meta")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(dir_mode, 0o700);
    }

    #[test]
    fn forget_resets_state() {
        let mut store = Store::open_in_memory().expect("store");
        store
            .capture_text("alpha", "com.apple.Notes", "Notes", 10.0)
            .expect("cap");
        let mut board = BoardState::new();
        board.refresh(&store, "alpha", 20.0);
        board.ensure_facts(&store, 20.0);
        board.set_filter(BoardFilter::Text);

        board.forget();
        assert!(board.query.is_empty());
        assert_eq!(board.filter, BoardFilter::All);
        assert_eq!(board.selected, 0);
        assert_eq!(board.counts, Counts::default());
        assert!(!board.failed);
        assert!(board.stale);
        assert!(board.entries.is_empty());
        assert!(board.facts_id.is_none());
        assert!(board.facts.is_none());
        assert!(board.preview_image.is_none());
        assert!(board.last_move_at.is_none());
        assert!(!board.detail_deferred);
    }
}
