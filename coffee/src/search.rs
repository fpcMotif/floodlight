use std::path::{Path, PathBuf};

pub const MAX_HITS: usize = 256;
pub const APP_BONUS: i32 = 60;
pub const APP_PREFIX_BONUS: i32 = 80;
pub const MAX_SUGGESTIONS: usize = 4;
pub const MAX_SUGGESTED_APPS: usize = 6;

const MAX_TERMS: usize = 8;
const MAX_TERM_LEN: usize = 64;

const SCORE_MATCH: i32 = 16;
const BONUS_BOUNDARY: i32 = 8;
const BONUS_NAME_START: i32 = 12;
const BONUS_CAMEL: i32 = 7;
const BONUS_CONSECUTIVE: i32 = 5;
const BONUS_IN_NAME: i32 = 3;
const PENALTY_GAP_START: i32 = 3;
const PENALTY_GAP_EXTEND: i32 = 1;
const BONUS_EXACT_NAME: i32 = 120;
const BONUS_NAME_PREFIX: i32 = 40;

const WEB_SEARCH_URL: &str = "https://www.google.com/search?q=";

struct WebEngine {
    title: &'static str,
    host: &'static str,
    url_prefix: &'static str,
}

const WEB_ENGINES: [WebEngine; 3] = [
    WebEngine {
        title: "YouTube",
        host: "youtube.com",
        url_prefix: "https://www.youtube.com/results?search_query=",
    },
    WebEngine {
        title: "X",
        host: "x.com",
        url_prefix: "https://x.com/search?f=live&q=",
    },
    WebEngine {
        title: "Grok",
        host: "grok.com",
        url_prefix: "https://grok.com/?q=",
    },
];

pub const APP_FOLDERS: [&str; 4] = [
    "/Applications",
    "/Applications/Utilities",
    "/System/Applications",
    "/System/Applications/Utilities",
];

pub const IMAGE_EXTENSIONS: [&str; 12] = [
    "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "avif", "svg",
];

pub const DOCUMENT_EXTENSIONS: [&str; 21] = [
    "azw", "azw3", "cbr", "cbz", "csv", "djvu", "doc", "docx", "epub", "fb2", "key", "md", "mobi",
    "numbers", "pages", "ppt", "pptx", "rtf", "txt", "xls", "xlsx",
];

const WEB_TLDS: [&str; 103] = [
    "com", "org", "net", "edu", "gov", "mil", "int", "io", "co", "ai", "dev", "me", "gg", "xyz",
    "tv", "fm", "am", "to", "ly", "uk", "de", "fr", "jp", "cn", "au", "ca", "ch", "nl", "se", "no",
    "dk", "fi", "es", "pt", "it", "is", "at", "be", "us", "eu", "kr", "tw", "hk", "sg", "nz", "ie",
    "ru", "ua", "cz", "sk", "hu", "ro", "bg", "gr", "tr", "il", "za", "mx", "ar", "cl", "pe",
    "tech", "site", "online", "blog", "biz", "design", "studio", "cloud", "page", "live", "work",
    "world", "space", "fun", "club", "team", "zone", "chat", "social", "media", "games", "lol",
    "wtf", "fyi", "run", "build", "tools", "wiki", "systems", "security", "finance", "money",
    "bank", "law", "health", "care", "bio", "science", "math", "art", "book", "books",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    App,
    File,
    Folder,
    Web,
}

impl Kind {
    pub fn title(self) -> &'static str {
        match self {
            Kind::App => "Application",
            Kind::File => "File",
            Kind::Folder => "Folder",
            Kind::Web => "Web",
        }
    }

    pub fn symbol(self) -> &'static str {
        match self {
            Kind::App => "square.grid.2x2.fill",
            Kind::File => "doc.text.fill",
            Kind::Folder => "folder.fill",
            Kind::Web => "globe.americas.fill",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Filter {
    All,
    Apps,
    Files,
    Folders,
    Pdfs,
    Images,
    Documents,
}

impl Filter {
    pub const PRIMARY: [Filter; 4] = [Filter::All, Filter::Apps, Filter::Files, Filter::Folders];
    pub const DYNAMIC: [Filter; 3] = [Filter::Pdfs, Filter::Images, Filter::Documents];
    pub const ALL: [Filter; 7] = [
        Filter::All,
        Filter::Apps,
        Filter::Files,
        Filter::Folders,
        Filter::Pdfs,
        Filter::Images,
        Filter::Documents,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Filter::All => "All",
            Filter::Apps => "Apps",
            Filter::Files => "Files",
            Filter::Folders => "Folders",
            Filter::Pdfs => "PDFs",
            Filter::Images => "Images",
            Filter::Documents => "Documents",
        }
    }

    pub fn symbol(self) -> &'static str {
        match self {
            Filter::All => "sparkle.magnifyingglass",
            Filter::Apps => "square.grid.2x2.fill",
            Filter::Files => "doc.text.fill",
            Filter::Folders => "folder.fill",
            Filter::Pdfs => "doc.richtext.fill",
            Filter::Images => "photo.fill",
            Filter::Documents => "doc.fill",
        }
    }

    pub fn sentence_noun(self) -> &'static str {
        match self {
            Filter::All => "all",
            Filter::Apps => "apps",
            Filter::Files => "files",
            Filter::Folders => "folders",
            Filter::Pdfs => "PDFs",
            Filter::Images => "images",
            Filter::Documents => "documents",
        }
    }

    pub fn is_dynamic(self) -> bool {
        matches!(self, Filter::Pdfs | Filter::Images | Filter::Documents)
    }

    pub fn includes(self, hit: &Hit) -> bool {
        match self {
            Filter::All => true,
            Filter::Apps => hit.kind == Kind::App,
            Filter::Files => hit.kind == Kind::File,
            Filter::Folders => hit.kind == Kind::Folder,
            Filter::Pdfs => hit.kind == Kind::File && hit.extension().eq_ignore_ascii_case("pdf"),
            Filter::Images => {
                hit.kind == Kind::File && ext_in_set(hit.extension(), &IMAGE_EXTENSIONS)
            }
            Filter::Documents => {
                hit.kind == Kind::File && ext_in_set(hit.extension(), &DOCUMENT_EXTENSIONS)
            }
        }
    }
}

fn ext_in_set(ext: &str, set: &[&str]) -> bool {
    !ext.is_empty() && set.iter().any(|s| ext.eq_ignore_ascii_case(s))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hit {
    pub kind: Kind,
    pub title: String,
    pub subtitle: String,
    pub path: PathBuf,
    pub url: Option<String>,
    pub score: i32,
    pub is_suggestion: bool,
    pub is_engine: bool,
    pub is_link: bool,
    pub stamped: bool,
    pub size: Option<u64>,
    pub modified: Option<i64>,
    pub modified_label: Option<String>,
}

impl Hit {
    pub fn open_target(&self) -> String {
        if self.kind == Kind::Web
            && let Some(url) = &self.url
        {
            return url.clone();
        }
        self.path.to_string_lossy().into_owned()
    }

    pub fn key(&self) -> String {
        self.open_target()
    }

    pub fn extension(&self) -> &str {
        if self.kind != Kind::File {
            return "";
        }
        Path::new(&self.title)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
    }

    pub fn row_key(&self) -> u64 {
        fnv1a_64(self.key().as_bytes())
    }
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

#[derive(Clone, Debug)]
pub struct AppEntry {
    pub name: String,
    pub subtitle: String,
    pub path: PathBuf,
    pub name_mask: u32,
}

fn mask_bucket(c: u8) -> Option<u32> {
    match c {
        b'a'..=b'z' => Some(u32::from(c - b'a')),
        b'A'..=b'Z' => Some(u32::from(c - b'A')),
        b'0'..=b'9' => Some(26 + u32::from((c - b'0') / 3)),
        b'.' => Some(30),
        b'-' | b'_' => Some(31),
        _ => None,
    }
}

pub fn mask_of(s: &str) -> u32 {
    let mut m = 0u32;
    for &c in s.as_bytes() {
        if let Some(b) = mask_bucket(c) {
            m |= 1u32 << b;
        }
    }
    m
}

pub fn scan_apps(folders: &[PathBuf]) -> Vec<AppEntry> {
    let mut apps = Vec::new();
    for folder in folders {
        let Ok(entries) = std::fs::read_dir(folder) else {
            continue;
        };
        for entry in entries.flatten() {
            let file_name = entry.file_name();
            let base = file_name.to_string_lossy();
            if !base.ends_with(".app") {
                continue;
            }
            let path = entry.path();
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            // Safari and system apps may be symlinks into the sealed system volume.
            let is_bundle = if ft.is_dir() {
                true
            } else if ft.is_symlink() {
                std::fs::metadata(&path).is_ok_and(|m| m.is_dir())
            } else {
                false
            };
            if !is_bundle {
                continue;
            }
            let name = if base.len() > ".app".len() {
                base[..base.len() - ".app".len()].to_owned()
            } else {
                base.into_owned()
            };
            let subtitle = parent_subtitle(&path);
            let name_mask = mask_of(&name);
            apps.push(AppEntry {
                name,
                subtitle,
                path,
                name_mask,
            });
        }
    }
    apps
}

fn parent_subtitle(path: &Path) -> String {
    match path.parent() {
        Some(p) if !p.as_os_str().is_empty() => p.to_string_lossy().into_owned(),
        _ => "/".to_owned(),
    }
}

fn is_separator(c: u8) -> bool {
    matches!(c, b'/' | b'-' | b'_' | b'.' | b' ')
}

fn starts_with_ignore_ascii_case(hay: &[u8], needle: &[u8]) -> bool {
    hay.len() >= needle.len() && hay[..needle.len()].eq_ignore_ascii_case(needle)
}

fn find_window(hay: &[u8], needle: &[u8]) -> Option<(usize, usize)> {
    let mut j = 0usize;
    let mut first = 0usize;
    let mut end = 0usize;
    for (i, &c) in hay.iter().enumerate() {
        if c.to_ascii_lowercase() == needle[j] {
            if j == 0 {
                first = i;
            }
            j += 1;
            if j == needle.len() {
                end = i;
                break;
            }
        }
    }
    if j < needle.len() {
        return None;
    }

    // Walk back from the end so the window starts at the last possible place.
    let mut start = first;
    if needle.len() > 1 {
        j = needle.len();
        let mut i = end + 1;
        while i > 0 {
            i -= 1;
            if hay[i].to_ascii_lowercase() == needle[j - 1] {
                j -= 1;
                if j == 0 {
                    start = i;
                    break;
                }
            }
        }
    }
    Some((start, end))
}

fn fuzzy_score_bytes(hay: &[u8], needle_lower: &[u8], name_start: usize) -> Option<i32> {
    let name_start = name_start.min(hay.len());
    if needle_lower.is_empty() {
        return Some(0);
    }
    if needle_lower.len() > hay.len() {
        return None;
    }

    let (win_start, win_end) = find_window(hay, needle_lower)?;
    let mut total = 0i32;
    let mut prev_match: Option<usize> = None;
    let mut j = 0usize;
    for (k, &c) in hay.iter().enumerate().take(win_end + 1).skip(win_start) {
        if c.to_ascii_lowercase() != needle_lower[j] {
            continue;
        }
        let mut bonus = if k == name_start {
            BONUS_NAME_START
        } else if k == 0 || is_separator(hay[k - 1]) {
            BONUS_BOUNDARY
        } else if c.is_ascii_uppercase() && hay[k - 1].is_ascii_lowercase() {
            BONUS_CAMEL
        } else {
            0
        };
        if j == 0 {
            bonus *= 2;
        }

        let mut s = SCORE_MATCH + bonus;
        if k >= name_start {
            s += BONUS_IN_NAME;
        }
        if let Some(p) = prev_match {
            let gap = k - p - 1;
            if gap == 0 {
                s += BONUS_CONSECUTIVE;
            } else {
                let g = gap.min(32) as i32;
                s -= PENALTY_GAP_START + (g - 1) * PENALTY_GAP_EXTEND;
            }
        }
        total += s;
        prev_match = Some(k);
        j += 1;
        if j == needle_lower.len() {
            break;
        }
    }

    let name = &hay[name_start..];
    if starts_with_ignore_ascii_case(name, needle_lower) {
        total += if name.len() == needle_lower.len() || name[needle_lower.len()] == b'.' {
            BONUS_EXACT_NAME
        } else {
            BONUS_NAME_PREFIX
        };
    }
    Some(total)
}

pub fn fuzzy_score(hay: &str, needle: &str, name_start: usize) -> Option<i32> {
    if needle.is_empty() {
        return Some(0);
    }
    if needle.len() > hay.len() {
        return None;
    }
    let lowered: Vec<u8> = needle.bytes().map(|b| b.to_ascii_lowercase()).collect();
    fuzzy_score_bytes(hay.as_bytes(), &lowered, name_start)
}

fn parse_query_terms(trimmed: &str) -> (Vec<Vec<u8>>, u32) {
    let mut terms = Vec::new();
    let mut path_mask = 0u32;
    for raw in trimmed.split(' ').filter(|s| !s.is_empty()) {
        if terms.len() == MAX_TERMS {
            break;
        }
        let end = raw.len().min(MAX_TERM_LEN);
        let word = &raw.as_bytes()[..end];
        let mut lowered = Vec::with_capacity(word.len());
        for &b in word {
            lowered.push(b.to_ascii_lowercase());
            if let Some(bit) = mask_bucket(b) {
                path_mask |= 1u32 << bit;
            }
        }
        terms.push(lowered);
    }
    (terms, path_mask)
}

fn collect_app_hits(trimmed: &str, apps: &[AppEntry]) -> Vec<Hit> {
    if trimmed.is_empty() {
        return Vec::new();
    }
    let (terms, path_mask) = parse_query_terms(trimmed);
    if terms.is_empty() {
        return Vec::new();
    }
    let trimmed_bytes = trimmed.as_bytes();
    let mut hits = Vec::new();
    'apps: for app in apps {
        if app.name_mask & path_mask != path_mask {
            continue;
        }
        let name_bytes = app.name.as_bytes();
        let mut score = 0i32;
        for term in &terms {
            match fuzzy_score_bytes(name_bytes, term, 0) {
                Some(s) => score += s,
                None => continue 'apps,
            }
        }
        if starts_with_ignore_ascii_case(name_bytes, trimmed_bytes) {
            score += APP_PREFIX_BONUS;
        }
        hits.push(Hit {
            kind: Kind::App,
            title: app.name.clone(),
            subtitle: app.subtitle.clone(),
            path: app.path.clone(),
            url: None,
            score: score + APP_BONUS,
            is_suggestion: false,
            is_engine: false,
            is_link: false,
            stamped: false,
            size: None,
            modified: None,
            modified_label: None,
        });
    }
    hits
}

fn sort_ranked(rows: &mut [Hit]) {
    let mut keys: Vec<(i32, usize, usize)> = rows
        .iter()
        .enumerate()
        .map(|(idx, r)| (r.score, r.title.len(), idx))
        .collect();
    keys.sort_by(|a, b| {
        b.0.cmp(&a.0)
            .then_with(|| a.1.cmp(&b.1))
            .then_with(|| a.2.cmp(&b.2))
    });
    let snapshot: Vec<Hit> = rows.to_vec();
    for (dst, (_, _, src_idx)) in rows.iter_mut().zip(keys) {
        *dst = snapshot[src_idx].clone();
    }
}

pub fn score_apps(query: &str, apps: &[AppEntry]) -> Vec<Hit> {
    let trimmed = query.trim_matches(' ');
    let mut hits = collect_app_hits(trimmed, apps);
    sort_ranked(&mut hits);
    hits
}

pub fn percent_encode(s: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(s.len());
    for &b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[usize::from(b >> 4)] as char);
            out.push(HEX[usize::from(b & 0x0f)] as char);
        }
    }
    out
}

pub fn is_path_like(s: &str) -> bool {
    s.starts_with('/') || s.starts_with('~') || s.starts_with('.')
}

pub fn detect_link(raw: &str) -> Option<(String, String)> {
    let s = raw
        .trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'))
        .trim_end_matches(['.', ',', ';', ')']);
    if s.is_empty() || s.bytes().any(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n')) {
        return None;
    }
    if s.starts_with("https://") || s.starts_with("http://") {
        let domain = crate::store::extract_domain(s)?;
        return Some((s.to_owned(), domain));
    }
    if s.contains("://") {
        return None;
    }
    let slash = s.find(['/', '?', '#']);
    let host_port = slash.map_or(s, |idx| &s[..idx]);
    let colon = host_port.find(':');
    let host = colon.map_or(host_port, |idx| &host_port[..idx]);
    if let Some(idx) = colon
        && !is_valid_port(&host_port[idx + 1..])
    {
        return None;
    }
    if host.eq_ignore_ascii_case("localhost") || is_ipv4(host) {
        let url = format!("http://{s}");
        let domain = crate::store::extract_domain(&url)?;
        return Some((url, domain));
    }
    let tld = last_host_label(host)?;
    let www = host.len() > 4
        && host.as_bytes()[..4].eq_ignore_ascii_case(b"www.")
        && host[4..].contains('.');
    if www || colon.is_some() || slash.is_some() || in_tld_set(tld) {
        let url = format!("https://{s}");
        let domain = crate::store::extract_domain(&url)?;
        return Some((url, domain));
    }
    None
}

fn is_valid_port(port: &str) -> bool {
    if port.is_empty() || port.len() > 5 || !port.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    port.parse::<u16>().is_ok_and(|n| n > 0)
}

fn is_ipv4(host: &str) -> bool {
    let mut parts = 0usize;
    for part in host.split('.') {
        if parts == 4
            || part.is_empty()
            || part.len() > 3
            || !part.bytes().all(|b| b.is_ascii_digit())
            || part.parse::<u8>().is_err()
        {
            return false;
        }
        parts += 1;
    }
    parts == 4
}

fn last_host_label(host: &str) -> Option<&str> {
    if !host.contains('.') {
        return None;
    }
    let mut last = "";
    for label in host.split('.') {
        let bytes = label.as_bytes();
        if bytes.is_empty()
            || bytes.len() > 63
            || bytes[0] == b'-'
            || bytes[bytes.len() - 1] == b'-'
            || !bytes
                .iter()
                .all(|b| b.is_ascii_alphanumeric() || *b == b'-')
        {
            return None;
        }
        last = label;
    }
    if last.len() < 2 || !last.bytes().all(|b| b.is_ascii_alphabetic()) {
        return None;
    }
    Some(last)
}

fn in_tld_set(tld: &str) -> bool {
    WEB_TLDS.iter().any(|w| tld.eq_ignore_ascii_case(w))
}

pub fn web_engines(query: &str) -> Vec<Hit> {
    let encoded = percent_encode(query);
    WEB_ENGINES
        .iter()
        .map(|engine| {
            let url = format!("{}{encoded}", engine.url_prefix);
            Hit {
                kind: Kind::Web,
                title: engine.title.to_owned(),
                subtitle: engine.host.to_owned(),
                path: PathBuf::from(&url),
                url: Some(url),
                score: 0,
                is_suggestion: false,
                is_engine: true,
                is_link: false,
                stamped: false,
                size: None,
                modified: None,
                modified_label: None,
            }
        })
        .collect()
}

pub fn google_row(query: &str) -> Hit {
    let url = format!("{WEB_SEARCH_URL}{}", percent_encode(query));
    Hit {
        kind: Kind::Web,
        title: "Google".to_owned(),
        subtitle: "google.com".to_owned(),
        path: PathBuf::from(&url),
        url: Some(url),
        score: 0,
        is_suggestion: false,
        is_engine: false,
        is_link: false,
        stamped: false,
        size: None,
        modified: None,
        modified_label: None,
    }
}

pub fn is_app_bundle_path(path: &Path) -> bool {
    let s = path.to_string_lossy();
    s.ends_with(".app") || s.contains(".app/")
}

pub fn rank_rows(
    query: &str,
    apps: &[AppEntry],
    file_hits: &[(PathBuf, bool, i32)],
    include_web_rows: bool,
    suggestions: &[String],
) -> Vec<Hit> {
    let trimmed = query.trim_matches(' ');
    if trimmed.is_empty() {
        return Vec::new();
    }

    let mut ranked = collect_app_hits(trimmed, apps);
    for (path, is_dir, score) in file_hits {
        if is_app_bundle_path(path) {
            continue;
        }
        let title = path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned();
        let subtitle = parent_subtitle(path);
        ranked.push(Hit {
            kind: if *is_dir { Kind::Folder } else { Kind::File },
            title,
            subtitle,
            path: path.clone(),
            url: None,
            score: *score,
            is_suggestion: false,
            is_engine: false,
            is_link: false,
            stamped: false,
            size: None,
            modified: None,
            modified_label: None,
        });
    }
    sort_ranked(&mut ranked);

    if !include_web_rows {
        ranked.truncate(MAX_HITS);
        return ranked;
    }

    let link = detect_link(trimmed);
    let web_query = query.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
    let include_suggestions_and_engines = link.is_none() && !is_path_like(web_query);
    let suggestion_rows: Vec<Hit> = if include_suggestions_and_engines {
        suggestions
            .iter()
            .filter(|s| !s.is_empty())
            .take(MAX_SUGGESTIONS)
            .map(|s| {
                let url = format!("{WEB_SEARCH_URL}{}", percent_encode(s));
                Hit {
                    kind: Kind::Web,
                    title: s.clone(),
                    subtitle: "google.com".to_owned(),
                    path: PathBuf::from(&url),
                    url: Some(url),
                    score: 0,
                    is_suggestion: true,
                    is_engine: false,
                    is_link: false,
                    stamped: false,
                    size: None,
                    modified: None,
                    modified_label: None,
                }
            })
            .collect()
    } else {
        Vec::new()
    };
    let engine_rows = if include_suggestions_and_engines {
        web_engines(web_query)
    } else {
        Vec::new()
    };

    let extra = usize::from(link.is_some()) + 1 + suggestion_rows.len() + engine_rows.len();
    ranked.truncate(MAX_HITS.saturating_sub(extra));

    let mut out = Vec::with_capacity(ranked.len() + extra);
    if let Some((url, domain)) = link {
        let link_row = Hit {
            kind: Kind::Web,
            title: format!("Open {domain}"),
            subtitle: url.clone(),
            path: PathBuf::from(&url),
            url: Some(url),
            score: 0,
            is_suggestion: false,
            is_engine: false,
            is_link: true,
            stamped: false,
            size: None,
            modified: None,
            modified_label: None,
        };
        if let Some(exact_idx) = ranked.iter().position(|r| {
            matches!(r.kind, Kind::App | Kind::File) && r.title.eq_ignore_ascii_case(trimmed)
        }) {
            let exact = ranked.remove(exact_idx);
            out.push(exact);
            out.push(link_row);
            out.extend(ranked);
        } else {
            out.push(link_row);
            out.extend(ranked);
        }
        out.push(google_row(trimmed));
    } else {
        out.extend(ranked);
        out.push(google_row(trimmed));
        out.extend(suggestion_rows);
        out.extend(engine_rows);
    }
    out
}

pub fn stamp_row(hit: &mut Hit) {
    if !matches!(hit.kind, Kind::File | Kind::Folder) || hit.stamped {
        return;
    }
    hit.stamped = true;
    let Ok(meta) = std::fs::metadata(&hit.path) else {
        return;
    };
    if let Ok(mtime) = meta.modified() {
        let secs = match mtime.duration_since(std::time::UNIX_EPOCH) {
            Ok(d) => d.as_secs() as i64,
            Err(e) => -(e.duration().as_secs() as i64),
        };
        hit.modified = Some(secs);
        hit.modified_label = Some(crate::mac::relative_date(secs));
    }
    if hit.kind == Kind::File {
        let len = meta.len();
        hit.size = if len > 0 { Some(len) } else { None };
    }
}

pub fn filter_options(hits: &[Hit], current: Filter) -> Vec<Filter> {
    let mut out = Filter::PRIMARY.to_vec();
    for f in Filter::DYNAMIC {
        if current == f || count_for(hits, f) > 0 {
            out.push(f);
        }
    }
    out
}

pub fn count_for(hits: &[Hit], filter: Filter) -> usize {
    hits.iter().filter(|h| filter.includes(h)).count()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_app(name: &str, folder: &str) -> AppEntry {
        AppEntry {
            name: name.to_owned(),
            subtitle: folder.to_owned(),
            path: PathBuf::from(format!("{folder}/{name}.app")),
            name_mask: mask_of(name),
        }
    }

    fn test_hit(kind: Kind, title: &str) -> Hit {
        Hit {
            kind,
            title: title.to_owned(),
            subtitle: "/tmp".to_owned(),
            path: PathBuf::from(format!("/tmp/{title}")),
            url: None,
            score: 0,
            is_suggestion: false,
            is_engine: false,
            is_link: false,
            stamped: false,
            size: None,
            modified: None,
            modified_label: None,
        }
    }

    #[test]
    fn mask_folds_case_buckets_digits_and_ignores_separators() {
        assert_eq!(mask_of("abc"), mask_of("ABC"));
        assert_eq!(mask_of("a/b"), mask_of("ab"));
        assert_eq!(mask_of("0"), mask_of("2"));
        assert_ne!(mask_of("0"), mask_of("3"));
        assert_eq!(mask_of("report.pdf") & mask_of("rpt"), mask_of("rpt"));
        assert_ne!(mask_of("report.pdf") & mask_of("xyz"), mask_of("xyz"));
        assert_eq!(mask_of("v9") & mask_of("9"), mask_of("9"));
    }

    #[test]
    fn fuzzy_score_matches_fzf_v1_ordering() {
        assert!(fuzzy_score("readme.md", "rdm", 0).is_some());
        assert!(fuzzy_score("readme.md", "xyz", 0).is_none());
        assert!(fuzzy_score("ab", "abc", 0).is_none());
        assert!(fuzzy_score("ReadMe.MD", "ReadMe", 0).is_some());

        let exact = fuzzy_score("notes.txt", "notes", 0).unwrap();
        let prefix = fuzzy_score("notesbook.txt", "notes", 0).unwrap();
        let scatter = fuzzy_score("n_o_t_e_s.txt", "notes", 0).unwrap();
        assert!(exact > prefix);
        assert!(prefix > scatter);

        let in_name = fuzzy_score("src/budget.xlsx", "budget", 4).unwrap();
        let in_dir = fuzzy_score("budget/q3.xlsx", "budget", 7).unwrap();
        assert!(in_name > in_dir);

        let tight = fuzzy_score("xxabcxx", "abc", 0).unwrap();
        let loose = fuzzy_score("xaxbxcx", "abc", 0).unwrap();
        assert!(tight > loose);

        // Backward pass tightens window so leading match costs no gap.
        assert_eq!(
            fuzzy_score("axxxxabc", "abc", 0),
            fuzzy_score("xxxxxabc", "abc", 0)
        );

        let boundary = fuzzy_score("my-app", "app", 0).unwrap();
        let mid = fuzzy_score("mapping", "app", 0).unwrap();
        assert!(boundary > mid);
    }

    #[test]
    fn score_apps_handles_multi_term_and_prefix_bonus() {
        let apps = vec![
            test_app("Calendar", "/System/Applications"),
            test_app("Activity Monitor", "/System/Applications/Utilities"),
            test_app("LocalCalc", "/Applications"),
        ];
        let cal_hits = score_apps("cal", &apps);
        assert_eq!(cal_hits[0].title, "Calendar");
        let file_exact = fuzzy_score("cal", "cal", 0).unwrap();
        assert!(cal_hits[0].score > file_exact);

        let multi = score_apps("mon act", &apps);
        assert_eq!(multi.len(), 1);
        assert_eq!(multi[0].title, "Activity Monitor");
        assert!(score_apps("   ", &apps).is_empty());
    }

    #[test]
    fn detect_link_matches_reference_cases() {
        let cases = [
            ("github.com", Some(("https://github.com", "github.com"))),
            (
                "github.com/fpcMotif/nanospot",
                Some(("https://github.com/fpcMotif/nanospot", "github.com")),
            ),
            ("https://x.y/z", Some(("https://x.y/z", "x.y"))),
            (
                "localhost:3000",
                Some(("http://localhost:3000", "localhost")),
            ),
            (
                "127.0.0.1:8080/a",
                Some(("http://127.0.0.1:8080/a", "127.0.0.1")),
            ),
            (
                "www.example.org",
                Some(("https://www.example.org", "example.org")),
            ),
            ("see github.com.", None),
            ("github.com.", Some(("https://github.com", "github.com"))),
            ("README.md", None),
            ("main.zig", None),
            ("google stock", None),
            ("build.rs", None),
            ("claude.ai", Some(("https://claude.ai", "claude.ai"))),
            ("Claude.app", None),
            ("https://:8080", None),
            ("https://www./path", None),
            ("ftp://example.com", None),
            ("localhost:+80", None),
        ];
        for (input, want) in cases {
            let got = detect_link(input);
            let want = want.map(|(u, d)| (u.to_owned(), d.to_owned()));
            assert_eq!(got, want, "detect_link({input:?})");
        }
    }

    #[test]
    fn percent_encode_preserves_unreserved() {
        assert_eq!(percent_encode("zig std.mem"), "zig%20std.mem");
        assert_eq!(percent_encode("a-zA-Z0-9._~"), "a-zA-Z0-9._~");
        assert_eq!(percent_encode("a+b&c=d"), "a%2Bb%26c%3Dd");
    }

    #[test]
    fn rank_rows_link_exact_match_and_web_rows() {
        let apps = vec![test_app("Atlas", "/Applications")];
        let files = vec![
            (
                PathBuf::from("/Applications/Nested.app/Contents/file"),
                false,
                500,
            ),
            (PathBuf::from("/tmp/github.com"), false, 100),
            (PathBuf::from("/tmp/github.com"), true, 200),
        ];

        // Link without exact app/file match puts Open link first (folder doesn't beat link).
        let folder_only = vec![(PathBuf::from("/tmp/github.com"), true, 200)];
        let link_first = rank_rows("github.com", &apps, &folder_only, true, &["gh".to_owned()]);
        assert!(link_first[0].is_link);
        assert_eq!(link_first[0].title, "Open github.com");
        assert_eq!(link_first.last().unwrap().title, "Google");
        assert!(!link_first.iter().any(|h| h.is_suggestion || h.is_engine));

        // Exact file match stays ahead of Link Row; .app contents filtered out.
        let with_exact = rank_rows("github.com", &apps, &files, true, &[]);
        assert_eq!(with_exact[0].kind, Kind::File);
        assert_eq!(with_exact[0].title, "github.com");
        assert!(with_exact[1].is_link);
        assert!(!with_exact.iter().any(|h| is_app_bundle_path(&h.path)));

        // Non-link, non-path query includes Google + up to 4 suggestions + 3 engines.
        let suggestions = vec![
            "s1".to_owned(),
            "".to_owned(),
            "s2".to_owned(),
            "s3".to_owned(),
            "s4".to_owned(),
            "s5".to_owned(),
        ];
        let web = rank_rows("atlas", &apps, &[], true, &suggestions);
        assert_eq!(web[0].title, "Atlas");
        assert_eq!(web[1].title, "Google");
        let suggs: Vec<&str> = web
            .iter()
            .filter(|h| h.is_suggestion)
            .map(|h| h.title.as_str())
            .collect();
        assert_eq!(suggs, vec!["s1", "s2", "s3", "s4"]);
        let engines: Vec<&str> = web
            .iter()
            .filter(|h| h.is_engine)
            .map(|h| h.title.as_str())
            .collect();
        assert_eq!(engines, vec!["YouTube", "X", "Grok"]);

        // Path-like query skips suggestions and engines.
        let path_rows = rank_rows("/tmp/foo", &apps, &[], true, &suggestions);
        assert_eq!(path_rows.len(), 1);
        assert_eq!(path_rows[0].title, "Google");

        // Without web rows, keeps up to MAX_HITS (256), accommodating 200 files.
        let many: Vec<(PathBuf, bool, i32)> = (0..200)
            .map(|i| (PathBuf::from(format!("/tmp/row{i:03}.txt")), false, 10))
            .collect();
        let no_web = rank_rows("row", &apps, &many, false, &[]);
        assert_eq!(no_web.len(), 200);
    }

    #[test]
    fn filters_dynamic_options_and_sentence_nouns() {
        let hits = vec![
            test_hit(Kind::App, "Notes"),
            test_hit(Kind::File, "report.PDF"),
            test_hit(Kind::File, "photo.heic"),
            test_hit(Kind::File, ".gitignore"),
        ];
        assert_eq!(hits[3].extension(), "");
        assert_eq!(count_for(&hits, Filter::Pdfs), 1);
        assert_eq!(count_for(&hits, Filter::Images), 1);
        assert_eq!(count_for(&hits, Filter::Documents), 0);

        assert_eq!(
            filter_options(&hits, Filter::All),
            vec![
                Filter::All,
                Filter::Apps,
                Filter::Files,
                Filter::Folders,
                Filter::Pdfs,
                Filter::Images,
            ]
        );
        assert!(filter_options(&hits, Filter::Documents).contains(&Filter::Documents));
        assert_eq!(Filter::Pdfs.sentence_noun(), "PDFs");
        assert_eq!(Filter::Apps.sentence_noun(), "apps");
        assert_eq!(Filter::Images.symbol(), "photo.fill");
    }

    #[test]
    fn stamp_row_populates_file_metadata_once() {
        let stamp_dir = std::env::temp_dir().join(format!(
            "nanospot-search-stamp-{}-{}",
            std::process::id(),
            fnv1a_64(b"stamp")
        ));
        let _ = std::fs::remove_dir_all(&stamp_dir);
        std::fs::create_dir_all(&stamp_dir).unwrap();
        let file = stamp_dir.join("hello.txt");
        std::fs::write(&file, b"hello").unwrap();

        let mut hit = Hit {
            kind: Kind::File,
            title: "hello.txt".to_owned(),
            subtitle: stamp_dir.to_string_lossy().into_owned(),
            path: file,
            url: None,
            score: 10,
            is_suggestion: false,
            is_engine: false,
            is_link: false,
            stamped: false,
            size: None,
            modified: None,
            modified_label: None,
        };
        stamp_row(&mut hit);
        assert!(hit.stamped);
        assert_eq!(hit.size, Some(5));
        assert!(hit.modified.is_some());
        assert!(hit.modified_label.is_some());

        // Second call is a no-op once stamped.
        hit.size = Some(999);
        stamp_row(&mut hit);
        assert_eq!(hit.size, Some(999));

        let _ = std::fs::remove_dir_all(&stamp_dir);
    }

    #[test]
    fn scan_apps_includes_dir_and_dir_symlink_skips_broken_and_file_links() {
        let base = std::env::temp_dir().join(format!("nanospot-scan-apps-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let dir1 = base.join("apps1");
        let dir2 = base.join("apps2");
        let target = base.join("RealTarget.app");
        let regular_file = base.join("not_a_dir");
        std::fs::create_dir_all(dir1.join("Alpha.app")).unwrap();
        std::fs::create_dir_all(&dir2).unwrap();
        std::fs::create_dir_all(&target).unwrap();
        std::fs::write(&regular_file, b"x").unwrap();

        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&target, dir2.join("Linked.app")).unwrap();
            std::os::unix::fs::symlink(base.join("missing.app"), dir2.join("Broken.app")).unwrap();
            std::os::unix::fs::symlink(&regular_file, dir2.join("FileLink.app")).unwrap();
        }
        std::fs::write(dir1.join("NotDir.app"), b"x").unwrap();

        let scanned = scan_apps(&[dir1, dir2, base.join("nonexistent")]);
        let names: Vec<&str> = scanned.iter().map(|a| a.name.as_str()).collect();
        #[cfg(unix)]
        assert_eq!(names, vec!["Alpha", "Linked"]);
        #[cfg(not(unix))]
        assert_eq!(names, vec!["Alpha"]);

        let _ = std::fs::remove_dir_all(&base);
    }
}
