use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use coffee::pasteboard::{Item, Pasteboard};
use coffee::{Cx, Entity, Menu, Pixels, Rect, StatusItemId, Timer, WindowId, pt};

use crate::board::{self, BoardFilter, BoardState, HELD_KEY_GAP_SECS, MenuAction, MenuItemSpec};
use crate::icons::{IconCache, IconEvent};
use crate::index::{AsyncSearcher, FileIndex, Found, IndexWatcher, SearchReply};
use crate::mac::{self, FrontApp, HotKeyHandle, OWN_WRITE_TYPE};
use crate::permission::{
    GrantPhase, GrantState, PermissionView, anchor_frame, open_permission_window, should_move,
};
use crate::presence::{
    DEFAULT_RETENTION_SECS, ENTRANCE_ALPHA, ENTRANCE_TIMEOUT_MS, Mode, PasteDelivery, PastePhase,
    PasteTick, Phase, Presence, PresenceOp, panel_frame, resize_keeping_top, same_frame,
};
use crate::search::{
    AppEntry, MAX_SUGGESTED_APPS, count_for, detect_link, filter_options, rank_rows, scan_apps,
    stamp_row,
};
use crate::settings::{
    KEY_RETENTION_SECS, KEY_WEB_SUGGESTIONS, SettingsBackend, SettingsView, centred_frame,
    maybe_auto_register_login_item, open_settings_window, parse_bool_flag,
};
use crate::store::{ClipboardSnapshot, Entry, EntryKind, MAX_IMAGE_BYTES, MAX_TEXT_BYTES, Store};
#[cfg(target_os = "macos")]
use crate::suggestions::parse_firefox_suggestions;
use crate::suggestions::{Completer, SUGGEST_DEBOUNCE_MS, WebSuggestions};
use crate::theme::{EXPANDED_H, LIST_H, PANEL_W, ROW_H, ROW_PAD, SEARCH_H, epoch_secs};

pub use crate::search::{Filter, Hit, Kind};
pub use crate::theme::{LIST_H as PANEL_LIST_H, ROW_H as PANEL_ROW_H};

const SEARCH_VIEW_H: f32 = LIST_H - 2.0 * ROW_PAD;
const BOARD_VIEW_H: f32 = LIST_H - 2.0 * ROW_PAD;
const MAX_VISIBLE_MARGIN: usize = 2;
const COMPACT_INTERVAL: Duration = Duration::from_secs(3600);
#[cfg(target_os = "macos")]
const SUGGEST_TIMEOUT: Duration = Duration::from_secs(3);
#[cfg(target_os = "macos")]
const MAX_SUGGEST_BYTES: u64 = 256 * 1024;
const PREVIEW_MAX_W_PX: u32 = 800;
const PREVIEW_MAX_H_PX: u32 = 360;
const DEFAULT_TEST_SCREEN: Rect = Rect {
    x: 0.0,
    y: 0.0,
    w: 1440.0,
    h: 900.0,
};

pub struct Places {
    pub home: PathBuf,
    pub index: PathBuf,
    pub apps: Vec<PathBuf>,
}

/// Shared event log used by `TestHost` to observe side effects in tests without
/// touching Finder, CGEvent, NSPasteboard, TCC, or System Settings.
#[derive(Debug)]
pub struct TestHostState {
    pub reveals: Vec<PathBuf>,
    pub frontmost_app: Option<FrontApp>,
    pub activated_pids: Vec<i32>,
    pub activate_result: bool,
    pub pid_active: bool,
    pub active_pids: HashSet<i32>,
    pub ax_trusted: bool,
    pub ax_prompts: Vec<bool>,
    pub secure_input: bool,
    pub cmd_v_posts: usize,
    pub quick_look_visible: bool,
    pub quick_looks: Vec<PathBuf>,
    pub fda_granted: bool,
    pub fda_settings_opens: usize,
    pub settings_frame: Option<Rect>,
    pub screen_frame: Rect,
    pub alphas: Vec<(WindowId, f64)>,
    pub order_outs: usize,
    pub order_fronts: usize,
}

impl Default for TestHostState {
    fn default() -> Self {
        Self {
            reveals: Vec::new(),
            frontmost_app: None,
            activated_pids: Vec::new(),
            activate_result: true,
            pid_active: true,
            active_pids: HashSet::new(),
            ax_trusted: false,
            ax_prompts: Vec::new(),
            secure_input: false,
            cmd_v_posts: 0,
            quick_look_visible: false,
            quick_looks: Vec::new(),
            fda_granted: true,
            fda_settings_opens: 0,
            settings_frame: None,
            screen_frame: DEFAULT_TEST_SCREEN,
            alphas: Vec::new(),
            order_outs: 0,
            order_fronts: 0,
        }
    }
}

pub trait HostOps: 'static {
    fn open_target(&self, target: &str, cx: &mut Cx);
    fn reveal_in_finder(&self, path: &Path);
    fn copy_target(&self, target: &str, pb: &Pasteboard);
    fn write_entry(&self, entry: &Entry, image_bytes: Option<&[u8]>, pb: &Pasteboard);
    fn frontmost_app(&self) -> Option<FrontApp>;
    fn activate_pid(&self, pid: i32) -> bool;
    fn is_pid_active(&self, pid: i32) -> bool;
    fn is_accessibility_trusted(&self, prompt: bool) -> bool;
    fn is_secure_event_input_enabled(&self) -> bool;
    fn post_cmd_v(&self) -> bool;
    fn toggle_quick_look(&self, path: &Path) -> bool;
    fn is_quick_look_visible(&self) -> bool;
    fn full_disk_access_granted(&self) -> bool;
    fn open_full_disk_access_settings(&self) -> bool;
    fn system_settings_window_frame(&self) -> Option<Rect>;
    fn pointer_screen_visible_frame(&self) -> Rect;
    fn set_window_alpha(&self, id: WindowId, alpha: f64, cx: &mut Cx);
    fn order_out_window(&self, id: WindowId, cx: &mut Cx);
    fn order_front_window(&self, id: WindowId, alpha: f64, cx: &mut Cx);
}

#[derive(Clone, Default)]
pub struct TestHost {
    pub state: Rc<RefCell<TestHostState>>,
}

impl TestHost {
    pub fn new(state: Rc<RefCell<TestHostState>>) -> Self {
        Self { state }
    }
}

impl HostOps for TestHost {
    fn open_target(&self, target: &str, cx: &mut Cx) {
        if is_http_url(target) {
            cx.open_url(target);
        } else {
            cx.open_url(&file_url(Path::new(target)));
        }
    }

    fn reveal_in_finder(&self, path: &Path) {
        self.state.borrow_mut().reveals.push(path.to_path_buf());
    }

    fn copy_target(&self, target: &str, pb: &Pasteboard) {
        let path = PathBuf::from(target);
        if is_http_url(target) || !path.exists() {
            pb.set(&[Item::Text(target), Item::Data(OWN_WRITE_TYPE, b"1")]);
        } else {
            pb.set(&[Item::Files(&[path]), Item::Data(OWN_WRITE_TYPE, b"1")]);
        }
    }

    fn write_entry(&self, entry: &Entry, image_bytes: Option<&[u8]>, pb: &Pasteboard) {
        match entry.kind {
            EntryKind::Text => {
                pb.set(&[Item::Text(&entry.text), Item::Data(OWN_WRITE_TYPE, b"1")]);
            }
            EntryKind::File => {
                let paths = [PathBuf::from(&entry.text)];
                pb.set(&[Item::Files(&paths), Item::Data(OWN_WRITE_TYPE, b"1")]);
            }
            EntryKind::Image => {
                if let Some(bytes) = image_bytes {
                    pb.set(&[Item::Png(bytes), Item::Data(OWN_WRITE_TYPE, b"1")]);
                } else {
                    pb.set(&[Item::Text(&entry.text), Item::Data(OWN_WRITE_TYPE, b"1")]);
                }
            }
        }
    }

    fn frontmost_app(&self) -> Option<FrontApp> {
        self.state.borrow().frontmost_app.clone()
    }

    fn activate_pid(&self, pid: i32) -> bool {
        let mut st = self.state.borrow_mut();
        st.activated_pids.push(pid);
        st.activate_result
    }

    fn is_pid_active(&self, pid: i32) -> bool {
        let st = self.state.borrow();
        if !st.active_pids.is_empty() {
            st.active_pids.contains(&pid)
        } else {
            st.pid_active
        }
    }

    fn is_accessibility_trusted(&self, prompt: bool) -> bool {
        let mut st = self.state.borrow_mut();
        st.ax_prompts.push(prompt);
        st.ax_trusted
    }

    fn is_secure_event_input_enabled(&self) -> bool {
        self.state.borrow().secure_input
    }

    fn post_cmd_v(&self) -> bool {
        let mut st = self.state.borrow_mut();
        if st.secure_input {
            return false;
        }
        st.cmd_v_posts += 1;
        true
    }

    fn toggle_quick_look(&self, path: &Path) -> bool {
        let mut st = self.state.borrow_mut();
        st.quick_looks.push(path.to_path_buf());
        st.quick_look_visible = !st.quick_look_visible;
        true
    }

    fn is_quick_look_visible(&self) -> bool {
        self.state.borrow().quick_look_visible
    }

    fn full_disk_access_granted(&self) -> bool {
        self.state.borrow().fda_granted
    }

    fn open_full_disk_access_settings(&self) -> bool {
        self.state.borrow_mut().fda_settings_opens += 1;
        true
    }

    fn system_settings_window_frame(&self) -> Option<Rect> {
        self.state.borrow().settings_frame
    }

    fn pointer_screen_visible_frame(&self) -> Rect {
        self.state.borrow().screen_frame
    }

    fn set_window_alpha(&self, id: WindowId, alpha: f64, _cx: &mut Cx) {
        self.state.borrow_mut().alphas.push((id, alpha));
    }

    fn order_out_window(&self, _id: WindowId, _cx: &mut Cx) {
        self.state.borrow_mut().order_outs += 1;
    }

    fn order_front_window(&self, _id: WindowId, _alpha: f64, _cx: &mut Cx) {
        self.state.borrow_mut().order_fronts += 1;
    }
}

#[derive(Clone, Copy, Default)]
pub struct MacHost;

impl HostOps for MacHost {
    fn open_target(&self, target: &str, _cx: &mut Cx) {
        mac::open_target(target);
    }

    fn reveal_in_finder(&self, path: &Path) {
        mac::reveal_in_finder(path);
    }

    fn copy_target(&self, target: &str, _pb: &Pasteboard) {
        mac::copy_target_to_pasteboard(target);
    }

    fn write_entry(&self, entry: &Entry, image_bytes: Option<&[u8]>, _pb: &Pasteboard) {
        match entry.kind {
            EntryKind::Text => mac::write_text_with_marker(&entry.text),
            EntryKind::File => mac::write_file_with_marker(Path::new(&entry.text)),
            EntryKind::Image => {
                if let Some(bytes) = image_bytes {
                    if let Some(png) = mac::image_to_png(bytes) {
                        mac::write_png_with_marker(&png);
                    } else {
                        mac::write_png_with_marker(bytes);
                    }
                }
            }
        }
    }

    fn frontmost_app(&self) -> Option<FrontApp> {
        mac::frontmost_app()
    }

    fn activate_pid(&self, pid: i32) -> bool {
        mac::activate_pid(pid)
    }

    fn is_pid_active(&self, pid: i32) -> bool {
        mac::is_pid_active(pid)
    }

    fn is_accessibility_trusted(&self, prompt: bool) -> bool {
        mac::is_accessibility_trusted(prompt)
    }

    fn is_secure_event_input_enabled(&self) -> bool {
        mac::is_secure_event_input_enabled()
    }

    fn post_cmd_v(&self) -> bool {
        mac::post_cmd_v()
    }

    fn toggle_quick_look(&self, path: &Path) -> bool {
        mac::toggle_quick_look(path)
    }

    fn is_quick_look_visible(&self) -> bool {
        mac::is_quick_look_visible()
    }

    fn full_disk_access_granted(&self) -> bool {
        mac::full_disk_access_granted()
    }

    fn open_full_disk_access_settings(&self) -> bool {
        mac::open_full_disk_access_settings()
    }

    fn system_settings_window_frame(&self) -> Option<Rect> {
        mac::system_settings_window_frame().map(screen_rect_to_rect)
    }

    fn pointer_screen_visible_frame(&self) -> Rect {
        screen_rect_to_rect(mac::pointer_screen_visible_frame())
    }

    fn set_window_alpha(&self, id: WindowId, alpha: f64, cx: &mut Cx) {
        mac::set_window_alpha(cx.ns_window(id), alpha);
    }

    fn order_out_window(&self, id: WindowId, cx: &mut Cx) {
        mac::order_out_window(cx.ns_window(id));
    }

    fn order_front_window(&self, id: WindowId, alpha: f64, cx: &mut Cx) {
        mac::order_front_window(cx.ns_window(id), alpha);
    }
}

fn screen_rect_to_rect(r: mac::ScreenRect) -> Rect {
    Rect::new(r.x, r.y, r.w, r.h)
}

fn snapshot_from_mac() -> ClipboardSnapshot {
    let types = mac::pasteboard_types();
    let front = mac::frontmost_app();
    let (source_bundle, source_name) = match front {
        Some(app) => (app.bundle_id, app.name),
        None => (String::new(), "Clipboard".to_owned()),
    };
    let mut snap = ClipboardSnapshot {
        types,
        source_bundle,
        source_name,
        ..Default::default()
    };
    if crate::store::should_skip_types(&snap.types) {
        return snap;
    }
    let files = mac::pasteboard_files(crate::store::MAX_FILE_COUNT + 1);
    if !files.is_empty() {
        snap.files = files;
        return snap;
    }
    if let Some(img) = mac::pasteboard_image_bytes(MAX_IMAGE_BYTES) {
        snap.image = Some(img);
        return snap;
    }
    snap.text = mac::pasteboard_text(MAX_TEXT_BYTES);
    snap
}

fn filter_to_index(filter: Filter) -> usize {
    Filter::ALL.iter().position(|&f| f == filter).unwrap_or(0)
}

fn index_to_filter(idx: usize) -> Filter {
    Filter::ALL.get(idx).copied().unwrap_or(Filter::All)
}

fn board_filter_index(filter: BoardFilter) -> usize {
    BoardFilter::ALL
        .iter()
        .position(|&f| f == filter)
        .unwrap_or(0)
}

fn menu_item_chord(chord: &str) -> &str {
    match chord {
        "\r" | " " => "",
        other => other,
    }
}

fn is_http_url(s: &str) -> bool {
    s.starts_with("http://") || s.starts_with("https://")
}

fn visible_range(offset_y: f32, total: usize, view_h: f32) -> (usize, usize) {
    if total == 0 {
        return (0, 0);
    }
    let first = (offset_y.max(0.0) / ROW_H).floor() as usize;
    let first = first.saturating_sub(MAX_VISIBLE_MARGIN).min(total);
    let visible_rows = (view_h / ROW_H).ceil() as usize + 2 * MAX_VISIBLE_MARGIN + 1;
    let end = first.saturating_add(visible_rows).min(total);
    (first, end)
}

type OnIndexedCb = Box<dyn FnOnce(&mut Cx)>;

pub struct Panel {
    pub query: String,
    pub filter: Filter,
    pub selected: usize,
    pub indexing: bool,
    pub error: Option<String>,

    pub mode: Mode,
    pub web_search: bool,
    pub board: BoardState,
    pub presence: Presence,
    pub grant_state: GrantState,
    pub suggestions: WebSuggestions,
    pub completer: Completer,
    pub last_board_menu: Vec<MenuItemSpec>,
    pub paste_delivery: PasteDelivery,

    found: Vec<Hit>,
    last_file_hits: Vec<Found>,
    apps: Vec<AppEntry>,
    suggested_apps: Vec<Hit>,
    places: Places,
    index: Option<Arc<FileIndex>>,

    store: Option<Store>,
    settings_backend: SettingsBackend,
    pasteboard: Pasteboard,
    use_mac_pasteboard: bool,
    host: Rc<dyn HostOps>,
    clock: Rc<dyn Fn() -> f64>,
    dark_override: Option<bool>,
    async_search: bool,
    use_live_watcher: bool,
    hide_on_action: bool,
    caret_at_end: bool,
    composing: bool,
    has_valid_frame: bool,
    pending_seq: u64,
    pending_select_key: Option<u64>,
    last_change_count: isize,
    paste_target: Option<FrontApp>,
    hovered_row: Option<usize>,

    window: Option<WindowId>,
    settings_window: Option<(WindowId, Entity<SettingsView>)>,
    permission_window: Option<(WindowId, Entity<PermissionView>)>,
    status_item: Option<StatusItemId>,
    hotkeys: Option<HotKeyHandle>,

    icons: Option<IconCache>,
    render_icons: HashMap<String, Pixels>,
    render_thumbs: HashMap<i64, Pixels>,
    thumb_requested: HashSet<i64>,
    preview_pixels: Option<(i64, Pixels)>,
    preview_loading_id: Option<i64>,

    searcher: Option<AsyncSearcher>,
    search_delay: Option<Duration>,
    watcher: Option<IndexWatcher>,
    on_indexed: Option<OnIndexedCb>,

    entrance_timer: Option<Timer>,
    expiry_timer: Option<Timer>,
    suggest_timer: Option<Timer>,
    #[cfg(target_os = "macos")]
    suggest_task: Option<coffee::http::Task>,
    paste_timer: Option<Timer>,
    board_detail_timer: Option<Timer>,
    fda_timer: Option<Timer>,
    fda_linger_timer: Option<Timer>,
    poll_timer: Option<Timer>,
    prune_timer: Option<Timer>,
    compact_timer: Option<Timer>,
    compact_repeat_timer: Option<Timer>,
}

impl Panel {
    /// Creates a panel in isolated test defaults: no web rows, in-memory store,
    /// temp-file settings backend, Coffee's private pasteboard in `run_test`,
    /// synchronous search, and `TestHost`.
    pub fn new(places: Places) -> Panel {
        let apps = scan_apps(&places.apps);
        let temp_settings = std::env::temp_dir().join(format!(
            "nanospot-coffee-test-settings-{}.cfg",
            std::process::id()
        ));
        let pasteboard = coffee::pasteboard::general();
        let last_change_count = pasteboard.change_count();
        let mut suggestions = WebSuggestions::new();
        suggestions.set_enabled(false);
        Panel {
            query: String::new(),
            filter: Filter::All,
            selected: 0,
            indexing: false,
            error: None,
            mode: Mode::Search,
            web_search: false,
            board: BoardState::new(),
            presence: Presence::new(),
            grant_state: GrantState::new(),
            suggestions,
            completer: Completer::new(),
            last_board_menu: Vec::new(),
            paste_delivery: PasteDelivery::new(),
            found: Vec::new(),
            last_file_hits: Vec::new(),
            apps,
            suggested_apps: Vec::new(),
            places,
            index: None,
            store: Store::open_in_memory().ok(),
            settings_backend: SettingsBackend::TempFile(temp_settings),
            pasteboard,
            use_mac_pasteboard: false,
            host: Rc::new(TestHost::default()),
            clock: Rc::new(epoch_secs),
            dark_override: None,
            async_search: false,
            use_live_watcher: false,
            hide_on_action: false,
            caret_at_end: true,
            composing: false,
            has_valid_frame: false,
            pending_seq: 0,
            pending_select_key: None,
            last_change_count,
            paste_target: None,
            hovered_row: None,
            window: None,
            settings_window: None,
            permission_window: None,
            status_item: None,
            hotkeys: None,
            icons: None,
            render_icons: HashMap::new(),
            render_thumbs: HashMap::new(),
            thumb_requested: HashSet::new(),
            preview_pixels: None,
            preview_loading_id: None,
            searcher: None,
            search_delay: None,
            watcher: None,
            on_indexed: None,
            entrance_timer: None,
            expiry_timer: None,
            suggest_timer: None,
            #[cfg(target_os = "macos")]
            suggest_task: None,
            paste_timer: None,
            board_detail_timer: None,
            fda_timer: None,
            fda_linger_timer: None,
            poll_timer: None,
            prune_timer: None,
            compact_timer: None,
            compact_repeat_timer: None,
        }
    }

    /// Creates a production panel backed by SQLite in `data_dir`, `NSUserDefaults`,
    /// live web search/suggestions, async search worker, FSEvents watcher, and `MacHost`.
    pub fn for_app(places: Places, data_dir: PathBuf) -> Panel {
        let _ = std::fs::create_dir_all(&data_dir);
        let db_path = data_dir.join("clipboard.db");
        let images_dir = data_dir.join("images");
        let store = Store::open_path(&db_path, &images_dir)
            .ok()
            .or_else(|| Store::open_in_memory().ok());
        let backend = SettingsBackend::Defaults;
        let web_enabled = backend
            .get(KEY_WEB_SUGGESTIONS)
            .as_deref()
            .and_then(parse_bool_flag)
            .unwrap_or(true);
        let retention = mac::defaults_get_f64(KEY_RETENTION_SECS)
            .filter(|v| v.is_finite())
            .map_or(DEFAULT_RETENTION_SECS, |v| v.max(0.0));

        let mut panel = Panel::new(places);
        panel.store = store;
        panel.settings_backend = backend;
        panel.host = Rc::new(MacHost);
        panel.use_mac_pasteboard = true;
        panel.last_change_count = mac::pasteboard_change_count();
        panel.web_search = true;
        panel.suggestions.set_enabled(web_enabled);
        panel.presence.retention_seconds = retention;
        panel.async_search = true;
        panel.use_live_watcher = true;
        panel.hide_on_action = true;
        panel.reload_suggested_apps();
        panel
    }

    pub fn with_host(mut self, host: Rc<dyn HostOps>) -> Panel {
        self.host = host;
        self
    }

    pub fn with_store(mut self, store: Store) -> Panel {
        self.store = Some(store);
        self.reload_suggested_apps();
        self
    }

    pub fn with_settings_backend(mut self, backend: SettingsBackend) -> Panel {
        let web_enabled = backend
            .get(KEY_WEB_SUGGESTIONS)
            .as_deref()
            .and_then(parse_bool_flag)
            .unwrap_or(self.suggestions.enabled);
        self.suggestions.set_enabled(web_enabled);
        self.settings_backend = backend;
        self
    }

    pub fn with_pasteboard(mut self, pb: Pasteboard) -> Panel {
        self.last_change_count = pb.change_count();
        self.pasteboard = pb;
        self.use_mac_pasteboard = false;
        self
    }

    pub fn with_web_search(mut self, enabled: bool) -> Panel {
        self.web_search = enabled;
        self.suggestions.set_enabled(enabled);
        self
    }

    pub fn with_async_search(mut self, enabled: bool) -> Panel {
        self.async_search = enabled;
        self
    }

    pub fn with_live_watcher(mut self, enabled: bool) -> Panel {
        self.use_live_watcher = enabled;
        self
    }

    pub fn with_dark_override(mut self, dark: Option<bool>) -> Panel {
        self.dark_override = dark;
        self
    }

    pub fn with_retention_seconds(mut self, secs: f64) -> Panel {
        self.presence.retention_seconds = secs.max(0.0);
        self
    }

    pub fn with_hide_on_action(mut self, hide: bool) -> Panel {
        self.hide_on_action = hide;
        self
    }

    pub fn with_clock(mut self, clock: Rc<dyn Fn() -> f64>) -> Panel {
        self.clock = clock;
        self
    }

    pub fn with_suggest_base_url(mut self, url: String) -> Panel {
        self.suggestions.base_url = url;
        self
    }

    pub fn dark_override(&self) -> Option<bool> {
        self.dark_override
    }

    pub fn set_dark_override(&mut self, dark: Option<bool>, cx: &mut Cx) {
        self.dark_override = dark;
        if let Some(win) = self.window {
            mac::set_window_appearance(cx.ns_window(win), dark);
        }
    }

    pub fn set_search_delay(&mut self, delay: Option<Duration>) {
        self.search_delay = delay;
        if let Some(searcher) = &self.searcher {
            searcher.set_test_delay(delay);
        }
    }

    pub fn set_on_indexed(&mut self, f: impl FnOnce(&mut Cx) + 'static) {
        self.on_indexed = Some(Box::new(f));
    }

    pub fn is_board(&self) -> bool {
        self.mode == Mode::Board
    }

    pub fn suggested_count(&self) -> usize {
        self.suggested_apps.len()
    }

    pub fn window_id(&self) -> Option<WindowId> {
        self.window
    }

    pub fn settings_window_id(&self) -> Option<WindowId> {
        self.settings_window.as_ref().map(|(id, _)| *id)
    }

    pub fn permission_window_id(&self) -> Option<WindowId> {
        self.permission_window.as_ref().map(|(id, _)| *id)
    }

    pub fn pending_seq(&self) -> u64 {
        self.pending_seq
    }

    pub fn mark_shown(&mut self) {
        self.presence.phase = Phase::Shown;
        self.has_valid_frame = true;
    }

    pub fn set_status_item(&mut self, id: StatusItemId) {
        self.status_item = Some(id);
    }

    pub fn set_hotkeys(&mut self, handle: Option<HotKeyHandle>) {
        self.hotkeys = handle;
    }

    pub fn store_app_timers(&mut self, poll: Timer, prune: Timer, compact_init: Timer) {
        self.poll_timer = Some(poll);
        self.prune_timer = Some(prune);
        self.compact_timer = Some(compact_init);
    }

    pub fn attach_window(&mut self, window: WindowId, cx: &mut Cx) {
        self.window = Some(window);
        self.presence.phase = Phase::Shown;
        self.has_valid_frame = true;

        let entity = cx.entity::<Panel>();
        let (icon_tx, icon_rx) = coffee::channel::<IconEvent>();
        self.icons = Some(IconCache::new(icon_tx));
        cx.on_message(&entity, icon_rx, |panel, ev, _| {
            panel.handle_icon_event(ev);
        });

        let (search_tx, search_rx) = coffee::channel::<SearchReply>();
        let searcher = AsyncSearcher::spawn(search_tx);
        if self.search_delay.is_some() {
            searcher.set_test_delay(self.search_delay);
        }
        self.searcher = Some(searcher);
        cx.on_message(&entity, search_rx, |panel, reply, cx| {
            let _ = panel.apply_search_reply(reply, cx);
        });

        let app_paths: Vec<PathBuf> = self.apps.iter().take(12).map(|a| a.path.clone()).collect();
        if let Some(cache) = &mut self.icons {
            cache.prefetch_apps(&app_paths);
        }
    }

    fn handle_icon_event(&mut self, ev: IconEvent) {
        if let Some(cache) = &mut self.icons {
            let _ = cache.apply_event(ev);
        }
    }

    pub fn now(&self) -> f64 {
        (self.clock)()
    }

    pub fn has_index(&self) -> bool {
        self.index.is_some()
    }

    pub fn build_index(&mut self, cx: &mut Cx) {
        if std::mem::replace(&mut self.indexing, true) {
            return;
        }
        let (home, at) = (self.places.home.clone(), self.places.index.clone());
        cx.spawn(
            &cx.entity::<Panel>(),
            move || {
                if let Some(folder) = at.parent()
                    && !folder.as_os_str().is_empty()
                {
                    std::fs::create_dir_all(folder)?;
                }
                FileIndex::build_atomic(&home, &at).map(Arc::new)
            },
            |panel: &mut Panel, built, cx| {
                panel.indexing = false;
                match built {
                    Ok(index) => {
                        panel.index = Some(index);
                        panel.error = None;
                        if panel.use_live_watcher {
                            panel.start_index_watcher(cx);
                        }
                    }
                    Err(error) => panel.error = Some(error.to_string()),
                }
                panel.rerun_after_index_change(cx);
                if let Some(cb) = panel.on_indexed.take() {
                    cb(cx);
                }
            },
        );
    }

    pub fn start_index_watcher(&mut self, cx: &mut Cx) {
        if self.watcher.is_some() {
            return;
        }
        let (tx, rx) = coffee::channel::<io::Result<Arc<FileIndex>>>();
        let entity = cx.entity::<Panel>();
        cx.on_message(&entity, rx, |panel, res, cx| {
            if let Ok(new_index) = res {
                panel.swap_index(new_index, cx);
            }
        });
        self.watcher = IndexWatcher::start(self.places.home.clone(), self.places.index.clone(), tx);
    }

    pub fn swap_index(&mut self, new_index: Arc<FileIndex>, cx: &mut Cx) {
        self.index = Some(new_index);
        self.error = None;
        self.rerun_after_index_change(cx);
    }

    fn rerun_after_index_change(&mut self, cx: &mut Cx) {
        if self.mode != Mode::Search || self.query.trim().is_empty() {
            self.sync_window_frame(cx);
            return;
        }
        let prev_key = self
            .hits()
            .nth(self.selected)
            .map(Hit::row_key)
            .or(self.pending_select_key);
        self.pending_select_key = prev_key;
        if let Some(index) = &self.index {
            let hits = index.search(&self.query);
            self.last_file_hits = hits;
        }
        self.rebuild_rows_and_completion();
        self.restore_pending_selection();
        self.sync_window_frame(cx);
    }

    pub fn reload_suggested_apps(&mut self) {
        self.suggested_apps.clear();
        let Some(store) = &self.store else {
            return;
        };
        let Ok(paths) = store.top_apps(12, self.now()) else {
            return;
        };
        for p in paths {
            if self.suggested_apps.len() >= MAX_SUGGESTED_APPS {
                break;
            }
            if let Some(app) = self.apps.iter().find(|a| a.path.to_string_lossy() == p) {
                self.suggested_apps.push(Hit {
                    kind: Kind::App,
                    title: app.name.clone(),
                    subtitle: app.subtitle.clone(),
                    path: app.path.clone(),
                    url: None,
                    score: 0,
                    is_suggestion: false,
                    is_engine: false,
                    is_link: false,
                    stamped: false,
                    size: None,
                    modified: None,
                    modified_label: None,
                });
            }
        }
    }

    pub fn clear_app_opens(&mut self, cx: &mut Cx) {
        if let Some(store) = &mut self.store {
            let _ = store.clear_app_opens();
        }
        self.suggested_apps.clear();
        self.selected = 0;
        self.sync_window_frame(cx);
    }

    pub fn clear_query_history(&mut self) {
        if let Some(store) = &mut self.store {
            let _ = store.clear_queries();
        }
        self.completer.invalidate_history();
        self.update_completion();
    }

    pub fn find(&mut self, query: &str, cx: &mut Cx) {
        if self.mode == Mode::Board {
            self.find_board(query, cx);
            return;
        }
        let was_len = self.query.len();
        if query.len() < was_len && self.query.starts_with(query) {
            self.completer.note_backspace();
        } else if query != self.query {
            self.completer.note_text_inserted();
            self.caret_at_end = true;
        }
        self.query = query.to_owned();
        self.selected = 0;
        self.pending_select_key = None;
        self.pending_seq = self.pending_seq.wrapping_add(1);
        let seq = self.pending_seq;

        let trimmed = self.query.trim().to_owned();
        if trimmed.is_empty() {
            self.found.clear();
            self.last_file_hits.clear();
            self.suggestions.cancel();
            self.suggestions.items.clear();
            self.completer.clear();
            self.suggest_timer = None;
            self.reload_suggested_apps();
            self.sync_window_frame(cx);
            return;
        }

        if self.async_search
            && let Some(index) = self.index.clone()
            && self.searcher.is_some()
        {
            self.last_file_hits.clear();
            self.rebuild_rows_and_completion();
            if let Some(searcher) = &self.searcher {
                searcher.submit(seq, index, trimmed);
            }
        } else {
            self.last_file_hits = self
                .index
                .as_ref()
                .map_or_else(Vec::new, |idx| idx.search(&trimmed));
            self.rebuild_rows_and_completion();
        }
        self.schedule_web_suggestions(cx);
        self.sync_window_frame(cx);
    }

    pub fn find_sync(&mut self, query: &str, cx: &mut Cx) {
        self.query = query.to_owned();
        self.selected = 0;
        self.pending_select_key = None;
        self.pending_seq = self.pending_seq.wrapping_add(1);
        let trimmed = self.query.trim();
        if trimmed.is_empty() {
            self.found.clear();
            self.last_file_hits.clear();
            self.suggestions.cancel();
            self.suggestions.items.clear();
            self.completer.clear();
            self.sync_window_frame(cx);
            return;
        }
        self.last_file_hits = self
            .index
            .as_ref()
            .map_or_else(Vec::new, |idx| idx.search(trimmed));
        self.rebuild_rows_and_completion();
        self.sync_window_frame(cx);
    }

    pub fn apply_search_reply(&mut self, reply: SearchReply, cx: &mut Cx) -> bool {
        if reply.seq != self.pending_seq {
            return false;
        }
        self.last_file_hits = reply.hits;
        self.rebuild_rows_and_completion();
        self.restore_pending_selection();
        self.sync_window_frame(cx);
        true
    }

    fn rebuild_rows_and_completion(&mut self) {
        let trimmed = self.query.trim();
        if trimmed.is_empty() {
            self.found.clear();
            self.completer.current = None;
            return;
        }
        let file_tuples: Vec<(PathBuf, bool, i32)> = self
            .last_file_hits
            .iter()
            .map(|f| (f.path.clone(), f.folder, f.score))
            .collect();
        let suggs: &[String] = if self.web_search && self.suggestions.enabled {
            &self.suggestions.items
        } else {
            &[]
        };
        self.found = rank_rows(
            &self.query,
            &self.apps,
            &file_tuples,
            self.web_search,
            suggs,
        );
        if self.filter.is_dynamic() && count_for(&self.found, self.filter) == 0 {
            self.filter = Filter::All;
        }
        let vis_count = self.hits().count();
        if vis_count == 0 {
            self.selected = 0;
        } else if self.selected >= vis_count {
            self.selected = vis_count - 1;
        }
        self.update_completion();
    }

    fn restore_pending_selection(&mut self) {
        let Some(target) = self.pending_select_key.take() else {
            return;
        };
        let found_pos = self.hits().position(|h| h.row_key() == target);
        if let Some(pos) = found_pos {
            self.selected = pos;
        }
    }

    fn update_completion(&mut self) {
        if self.mode != Mode::Search {
            self.completer.current = None;
            return;
        }
        let trimmed = self.query.trim();
        let has_link = detect_link(trimmed).is_some();
        let top_hit = self
            .hits()
            .next()
            .filter(|h| !h.is_link && h.kind != Kind::Web)
            .map(|h| h.title.clone());
        let web_first = if self.web_search {
            self.suggestions.first().map(str::to_owned)
        } else {
            None
        };
        let store = self.store.as_ref();
        let now = self.now();
        self.completer.compute(
            &self.query,
            self.caret_at_end,
            self.composing,
            has_link,
            top_hit.as_deref(),
            web_first.as_deref(),
            |q| store.and_then(|s| s.complete_query("search", q, now).ok().flatten()),
        );
    }

    pub fn completion_suffix(&self) -> Option<&str> {
        if self.mode != Mode::Search {
            return None;
        }
        self.completer
            .current
            .as_ref()
            .map(|c| c.suffix.as_str())
            .filter(|s| !s.is_empty())
    }

    pub fn accept_completion(&mut self, word_only: bool, cx: &mut Cx) -> bool {
        if self.mode != Mode::Search {
            return false;
        }
        let next = if word_only {
            self.completer.accept_word(&self.query)
        } else {
            self.completer.accept_full(&self.query)
        };
        let Some(next) = next else {
            return false;
        };
        let end = next.len();
        self.caret_at_end = true;
        self.find(&next, cx);
        cx.focus_range("search", end..end);
        true
    }

    pub fn set_caret_at_end(&mut self, at_end: bool) {
        self.caret_at_end = at_end;
        self.update_completion();
    }

    fn schedule_web_suggestions(&mut self, cx: &mut Cx) {
        self.suggest_timer = None;
        #[cfg(target_os = "macos")]
        {
            self.suggest_task = None;
        }
        let trimmed = self.query.trim();
        let has_link = detect_link(trimmed).is_some();
        if !self.web_search || !self.suggestions.should_suggest(trimmed, has_link) {
            self.suggestions.cancel();
            self.suggestions.items.clear();
            return;
        }
        let now = self.now();
        if let Some(cached) = self.suggestions.cache_get(trimmed, now) {
            self.suggestions.items = cached;
            self.rebuild_rows_and_completion();
            return;
        }
        self.suggestions.items.clear();
        let entity = cx.entity::<Panel>();
        self.suggest_timer = Some(cx.after(
            Duration::from_millis(SUGGEST_DEBOUNCE_MS),
            &entity,
            |panel, cx| {
                panel.trigger_suggest_now(cx);
            },
        ));
    }

    pub fn trigger_suggest_now(&mut self, cx: &mut Cx) {
        let trimmed = self.query.trim().to_owned();
        let has_link = detect_link(&trimmed).is_some();
        if !self.web_search || !self.suggestions.should_suggest(&trimmed, has_link) {
            return;
        }
        let (seq, url) = self.suggestions.begin_fetch(&trimmed);
        #[cfg(target_os = "macos")]
        {
            let entity = cx.entity::<Panel>();
            let task = coffee::http::Request::get(&url)
                .timeout(SUGGEST_TIMEOUT)
                .max_bytes(MAX_SUGGEST_BYTES)
                .send(cx, move |result, cx| {
                    let Ok(resp) = result else {
                        return;
                    };
                    if resp.status != 200 {
                        return;
                    }
                    let Ok(body) = std::str::from_utf8(&resp.body) else {
                        return;
                    };
                    let items = parse_firefox_suggestions(body);
                    if entity.is_alive(cx) {
                        entity.update(cx, |panel, cx| {
                            let now = panel.now();
                            panel.apply_web_suggestions(seq, &trimmed, items, now, cx);
                        });
                    }
                });
            self.suggest_task = Some(task);
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (seq, url, cx);
        }
    }

    pub fn apply_web_suggestions(
        &mut self,
        seq: u64,
        query: &str,
        items: Vec<String>,
        now: f64,
        cx: &mut Cx,
    ) -> bool {
        if !self.suggestions.accept_response(seq, query, items, now) {
            return false;
        }
        self.rebuild_rows_and_completion();
        self.sync_window_frame(cx);
        true
    }

    pub fn set_web_suggestions_enabled(&mut self, enabled: bool, cx: &mut Cx) {
        self.suggestions.set_enabled(enabled);
        if !enabled {
            self.suggestions.clear_cache();
            self.suggest_timer = None;
            #[cfg(target_os = "macos")]
            {
                self.suggest_task = None;
            }
        }
        if !self.query.trim().is_empty() && self.mode == Mode::Search {
            self.rebuild_rows_and_completion();
            if enabled {
                self.schedule_web_suggestions(cx);
            }
        }
        self.sync_window_frame(cx);
    }

    pub fn hits(&self) -> impl Iterator<Item = &Hit> {
        self.found.iter().filter(|hit| self.filter.includes(hit))
    }

    pub fn showing_suggestions(&self) -> bool {
        self.mode == Mode::Search && self.query.trim().is_empty() && !self.suggested_apps.is_empty()
    }

    pub fn display_count(&self) -> usize {
        if self.showing_suggestions() {
            self.suggested_apps.len()
        } else {
            self.hits().count()
        }
    }

    pub fn display_hit(&self, at: usize) -> Option<&Hit> {
        if self.showing_suggestions() {
            self.suggested_apps.get(at)
        } else {
            self.hits().nth(at)
        }
    }

    pub fn is_top_hit(&self, at: usize) -> bool {
        if self.mode != Mode::Search || self.query.trim().is_empty() || at != 0 {
            return false;
        }
        self.hits()
            .next()
            .is_some_and(|h| h.kind != Kind::Web || h.is_link)
    }

    pub fn filter_options(&self) -> Vec<Filter> {
        filter_options(&self.found, self.filter)
    }

    pub fn filter_count(&self, filter: Filter) -> usize {
        count_for(&self.found, filter)
    }

    pub fn show_only(&mut self, filter: Filter) {
        self.filter = filter;
        self.selected = 0;
        self.update_completion();
    }

    pub fn select_filter_index(&mut self, idx: usize) {
        if self.mode == Mode::Board {
            if let Some(f) = BoardFilter::from_index(idx) {
                self.board.set_filter(f);
            }
            return;
        }
        if self.showing_suggestions() {
            return;
        }
        if let Some(&f) = self.filter_options().get(idx) {
            self.show_only(f);
        }
    }

    pub fn handle_cmd_digit(&mut self, digit: usize, cx: &mut Cx) {
        if self.mode == Mode::Board {
            if let Some(f) = BoardFilter::from_index(digit.saturating_sub(1)) {
                self.board.set_filter(f);
            }
            return;
        }
        if self.showing_suggestions() {
            let idx = digit.saturating_sub(1);
            if (1..MAX_SUGGESTED_APPS).contains(&idx)
                && let Some(hit) = self.suggested_apps.get(idx).cloned()
            {
                self.open_hit(&hit, cx);
            }
            return;
        }
        self.select_filter_index(digit.saturating_sub(1));
    }

    pub fn step(&mut self, down: bool, cx: &mut Cx) {
        if self.mode == Mode::Board {
            let moved = self.board.move_selection(down, self.now());
            if moved {
                self.scroll_board_into_view(cx);
                self.ensure_board_detail(cx);
            }
            return;
        }
        let last = self.display_count().saturating_sub(1);
        self.selected = if down {
            (self.selected + 1).min(last)
        } else {
            self.selected.saturating_sub(1)
        };
        let top = self.selected as f32 * ROW_H;
        let at = cx.scroll_offset("results").y;
        let shown = at.clamp((top + ROW_H - SEARCH_VIEW_H).max(0.0), top);
        if shown != at {
            cx.scroll_to("results", pt(0.0, shown), false);
        }
    }

    pub fn open(&mut self, cx: &mut Cx) {
        if self.mode == Mode::Board {
            self.paste_selected(cx);
            return;
        }
        if let Some(hit) = self.display_hit(self.selected).cloned() {
            self.open_hit(&hit, cx);
        }
    }

    fn open_hit(&mut self, hit: &Hit, cx: &mut Cx) {
        let now = self.now();
        if let Some(store) = &mut self.store {
            if hit.kind == Kind::App {
                let _ = store.record_app_open(&hit.open_target(), now);
            }
            if !self.query.trim().is_empty() {
                let _ = store.record_query("search", self.query.trim(), now);
            }
        }
        let target = hit.open_target();
        self.host.open_target(&target, cx);
        if self.hide_on_action {
            self.hide_panel(cx);
        }
    }

    pub fn reveal_selected(&mut self, cx: &mut Cx) {
        if self.mode == Mode::Board {
            self.reveal_board_selected(cx);
            return;
        }
        let Some(hit) = self.display_hit(self.selected).cloned() else {
            return;
        };
        if hit.kind == Kind::Web {
            return;
        }
        let now = self.now();
        if let Some(store) = &mut self.store
            && !self.query.trim().is_empty()
        {
            let _ = store.record_query("search", self.query.trim(), now);
        }
        self.host.reveal_in_finder(&hit.path);
        if self.hide_on_action {
            self.hide_panel(cx);
        }
    }

    pub fn copy_selected(&mut self, cx: &mut Cx) -> bool {
        if self.mode == Mode::Board {
            return self.copy_board_selected(cx);
        }
        let Some(hit) = self.display_hit(self.selected).cloned() else {
            return false;
        };
        let now = self.now();
        if let Some(store) = &mut self.store
            && !self.query.trim().is_empty()
        {
            let _ = store.record_query("search", self.query.trim(), now);
        }
        self.host.copy_target(&hit.open_target(), &self.pasteboard);
        self.last_change_count = self.current_change_count();
        if self.hide_on_action {
            self.hide_panel(cx);
        }
        true
    }

    pub fn clear_field(&mut self, cx: &mut Cx) {
        self.query.clear();
        self.selected = 0;
        self.caret_at_end = true;
        if self.mode == Mode::Board {
            self.presence.forget_board();
            if let Some(store) = &self.store {
                self.board.refresh(store, "", self.now());
            }
            self.ensure_board_detail(cx);
            cx.focus("search");
            return;
        }
        self.presence.forget_search();
        self.found.clear();
        self.last_file_hits.clear();
        self.pending_select_key = None;
        self.pending_seq = self.pending_seq.wrapping_add(1);
        self.suggestions.cancel();
        self.suggestions.items.clear();
        self.completer.clear();
        self.reload_suggested_apps();
        self.sync_window_frame(cx);
        cx.focus("search");
    }

    // --- Board operations ---

    pub fn find_board(&mut self, query: &str, cx: &mut Cx) {
        self.query = query.to_owned();
        if let Some(store) = &self.store {
            self.board.refresh(store, query, self.now());
        }
        self.ensure_board_detail(cx);
        self.sync_window_frame(cx);
    }

    pub fn switch_to_search(&mut self, cx: &mut Cx) {
        if self.mode == Mode::Search {
            return;
        }
        let now = self.now();
        let filter_idx = board_filter_index(self.board.filter);
        let selected_id = self.board.selected_entry().map(|e| e.id);
        self.presence
            .save_board(&self.board.query, filter_idx, selected_id, now);
        self.mode = Mode::Search;
        self.query.clear();
        self.found.clear();
        self.selected = 0;
        self.reload_suggested_apps();
        self.sync_window_frame(cx);
        cx.focus("search");
    }

    pub fn switch_to_board(&mut self, cx: &mut Cx) {
        let now = self.now();
        if self.mode == Mode::Search && !self.query.is_empty() {
            let sel = self
                .hits()
                .nth(self.selected)
                .map(|h| h.path.to_string_lossy().into_owned());
            self.presence
                .save_search(&self.query, sel, filter_to_index(self.filter), now);
        }
        self.mode = Mode::Board;
        self.restore_board_state(now);
        self.ensure_board_detail(cx);
        self.sync_window_frame(cx);
        cx.focus("search");
    }

    fn restore_board_state(&mut self, now: f64) {
        let _ = self.presence.expire_if_due(now);
        let saved = self.presence.retained_board.clone();
        if let Some(saved) = saved {
            self.query = saved.query.clone();
            if let Some(f) = BoardFilter::from_index(saved.filter_index) {
                self.board.filter = f;
            }
            if let Some(store) = &self.store {
                self.board.refresh_preserving_or_newest(
                    store,
                    &saved.query,
                    saved.selected_id,
                    saved.hidden_at,
                    now,
                );
            }
        } else {
            self.query.clear();
            self.board.filter = BoardFilter::All;
            if let Some(store) = &self.store {
                self.board.refresh(store, "", now);
            }
        }
    }

    fn restore_search_state(&mut self, cx: &mut Cx) {
        let now = self.now();
        let _ = self.presence.expire_if_due(now);
        let saved = self.presence.retained_search.clone();
        if let Some(saved) = saved {
            self.filter = index_to_filter(saved.filter_index);
            self.query = saved.query.clone();
            self.pending_select_key = saved
                .selected_path
                .as_deref()
                .map(|p| fnv1a_64(p.as_bytes()));
            self.caret_at_end = true;
            if self.async_search
                && let Some(index) = self.index.clone()
                && self.searcher.is_some()
            {
                self.pending_seq = self.pending_seq.wrapping_add(1);
                let seq = self.pending_seq;
                self.rebuild_rows_and_completion();
                if let Some(searcher) = &self.searcher {
                    searcher.submit(seq, index, saved.query.clone());
                }
            } else {
                self.last_file_hits = self
                    .index
                    .as_ref()
                    .map_or_else(Vec::new, |idx| idx.search(saved.query.trim()));
                self.rebuild_rows_and_completion();
                self.restore_pending_selection();
            }
            self.schedule_web_suggestions(cx);
            let len = self.query.len();
            cx.focus_range("search", 0..len);
        } else {
            self.query.clear();
            self.filter = Filter::All;
            self.found.clear();
            self.last_file_hits.clear();
            self.selected = 0;
            self.completer.clear();
            self.reload_suggested_apps();
            cx.focus("search");
        }
    }

    fn scroll_board_into_view(&self, cx: &mut Cx) {
        let top = self.board.selected as f32 * ROW_H;
        let at = cx.scroll_offset("board-list").y;
        let shown = at.clamp((top + ROW_H - BOARD_VIEW_H).max(0.0), top);
        if shown != at {
            cx.scroll_to("board-list", pt(0.0, shown), false);
        }
    }

    fn ensure_board_detail(&mut self, cx: &mut Cx) {
        let Some(store) = &self.store else {
            return;
        };
        let now = self.now();
        self.board.ensure_facts(store, now);
        if self.board.detail_deferred {
            let entity = cx.entity::<Panel>();
            let delay = Duration::from_millis((HELD_KEY_GAP_SECS * 1000.0) as u64 + 10);
            self.board_detail_timer = Some(cx.after(delay, &entity, |panel, _| {
                if !panel.presence.is_hidden()
                    && panel.mode == Mode::Board
                    && let Some(store) = &panel.store
                {
                    panel.board.flush_deferred_detail(store);
                }
            }));
        }
        self.ensure_preview_pixels(cx);
    }

    fn ensure_preview_pixels(&mut self, cx: &mut Cx) {
        let Some(entry) = self.board.selected_entry() else {
            self.preview_pixels = None;
            self.preview_loading_id = None;
            return;
        };
        let id = entry.id;
        if self
            .preview_pixels
            .as_ref()
            .is_some_and(|(cur, _)| *cur == id)
            || self.preview_loading_id == Some(id)
        {
            return;
        }
        let bytes = match &self.board.preview_image {
            Some((img_id, bytes)) if *img_id == id => Some(bytes.clone()),
            _ if entry.kind == EntryKind::Image => {
                self.store.as_ref().and_then(|s| s.load_image_bytes(entry))
            }
            _ => None,
        };
        let Some(bytes) = bytes else {
            return;
        };
        self.preview_loading_id = Some(id);
        cx.spawn(
            &cx.entity::<Panel>(),
            move || decode_preview_pixels(&bytes, PREVIEW_MAX_W_PX, PREVIEW_MAX_H_PX),
            move |panel, pixels, _| {
                if panel.preview_loading_id == Some(id) {
                    panel.preview_loading_id = None;
                    if let Some(px) = pixels {
                        panel.preview_pixels = Some((id, px));
                    }
                }
            },
        );
    }

    pub fn toggle_pin_selected(&mut self) {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return;
        };
        let now = self.now();
        if let Some(store) = &mut self.store {
            let _ = self.board.toggle_pin(store, entry.id, now);
        }
    }

    pub fn delete_board_selected(&mut self, cx: &mut Cx) {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return;
        };
        if let Some(store) = &mut self.store
            && self.board.delete_entry(store, entry.id).is_ok()
        {
            if let Some(cache) = &mut self.icons {
                cache.evict_thumb(entry.id);
            }
            self.render_thumbs.remove(&entry.id);
            self.thumb_requested.remove(&entry.id);
            if self
                .preview_pixels
                .as_ref()
                .is_some_and(|(cur, _)| *cur == entry.id)
            {
                self.preview_pixels = None;
            }
            self.ensure_board_detail(cx);
        }
    }

    pub fn open_board_selected(&mut self, cx: &mut Cx) {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return;
        };
        let target = entry
            .link_url()
            .map(str::to_owned)
            .or_else(|| entry.file_path().map(str::to_owned));
        let Some(target) = target else {
            return;
        };
        self.record_board_query_if_safe(&entry);
        self.host.open_target(&target, cx);
        if self.hide_on_action {
            self.hide_panel(cx);
        }
    }

    pub fn reveal_board_selected(&mut self, cx: &mut Cx) {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return;
        };
        let Some(path) = entry.file_path().map(str::to_owned) else {
            return;
        };
        self.record_board_query_if_safe(&entry);
        self.host.reveal_in_finder(Path::new(&path));
        if self.hide_on_action {
            self.hide_panel(cx);
        }
    }

    pub fn copy_board_selected(&mut self, cx: &mut Cx) -> bool {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return false;
        };
        self.record_board_query_if_safe(&entry);
        let image_bytes = if entry.kind == EntryKind::Image {
            self.store.as_ref().and_then(|s| s.load_image_bytes(&entry))
        } else {
            None
        };
        self.host
            .write_entry(&entry, image_bytes.as_deref(), &self.pasteboard);
        self.last_change_count = self.current_change_count();
        if self.hide_on_action {
            self.hide_panel(cx);
        }
        true
    }

    pub fn paste_selected(&mut self, cx: &mut Cx) {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return;
        };
        self.record_board_query_if_safe(&entry);
        let image_bytes = if entry.kind == EntryKind::Image {
            self.store.as_ref().and_then(|s| s.load_image_bytes(&entry))
        } else {
            None
        };
        self.host
            .write_entry(&entry, image_bytes.as_deref(), &self.pasteboard);
        self.last_change_count = self.current_change_count();

        let target_pid = self
            .paste_target
            .as_ref()
            .filter(|a| a.pid > 0 && a.pid != mac::own_pid())
            .map(|a| a.pid);
        let trusted = self.host.is_accessibility_trusted(true);

        // Hide the panel before activating the previous app so Cmd-V lands in it.
        self.hide_panel(cx);

        let (Some(pid), true) = (target_pid, trusted) else {
            return;
        };
        let already_active = self.host.activate_pid(pid);
        let phase = self.paste_delivery.start(pid, already_active);
        self.schedule_paste_tick(phase, cx);
    }

    fn schedule_paste_tick(&mut self, phase: PastePhase, cx: &mut Cx) {
        let delay_ms = match phase {
            PastePhase::Idle => return,
            PastePhase::Activating { .. } => PasteDelivery::POLL_MS,
            PastePhase::Settling { .. } => PasteDelivery::SETTLE_MS,
        };
        let entity = cx.entity::<Panel>();
        self.paste_timer = Some(
            cx.after(Duration::from_millis(delay_ms), &entity, |panel, cx| {
                panel.tick_paste_delivery(cx);
            }),
        );
    }

    pub fn tick_paste_delivery(&mut self, cx: &mut Cx) {
        if self.presence.phase != Phase::Hidden {
            self.paste_delivery.cancel();
            return;
        }
        let Some(pid) = self.paste_delivery.pending_pid() else {
            return;
        };
        let active = self.host.is_pid_active(pid);
        match self.paste_delivery.phase() {
            PastePhase::Idle => {}
            PastePhase::Activating { .. } => match self.paste_delivery.tick_activate(active) {
                PasteTick::Poll => self.schedule_paste_tick(self.paste_delivery.phase(), cx),
                PasteTick::Settle => self.schedule_paste_tick(self.paste_delivery.phase(), cx),
                PasteTick::Fail | PasteTick::None => {}
            },
            PastePhase::Settling { .. } => {
                if self.paste_delivery.tick_settle(active)
                    && !self.host.is_secure_event_input_enabled()
                {
                    let _ = self.host.post_cmd_v();
                }
            }
        }
    }

    pub fn preview_board_selected(&mut self) -> bool {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return false;
        };
        if entry.kind == EntryKind::Image {
            let bytes = self.store.as_ref().and_then(|s| s.load_image_bytes(&entry));
            let Some(bytes) = bytes else {
                return false;
            };
            let Some(path) = board::preview_temp_path(&entry, &bytes) else {
                return false;
            };
            return self.host.toggle_quick_look(&path);
        }
        if let Some(path) = entry.file_path() {
            return self.host.toggle_quick_look(Path::new(path));
        }
        false
    }

    pub fn open_board_actions_menu(&mut self, cx: &mut Cx) {
        let Some(entry) = self.board.selected_entry().cloned() else {
            return;
        };
        let paste_label = self.current_paste_label();
        let specs = board::menu_items(&entry, &paste_label);
        self.last_board_menu = specs.clone();

        let entity = cx.entity::<Panel>();
        let mut menu = Menu::new("Actions");
        for spec in specs {
            if spec.separator_before {
                menu = menu.separator();
            }
            let action = spec.action;
            let enabled = spec.enabled;
            menu = menu
                .item(
                    &spec.title,
                    menu_item_chord(spec.chord),
                    &entity,
                    move |panel, _, cx| {
                        panel.run_board_menu_action(action, cx);
                    },
                )
                .enabled(&entity, move |_| enabled);
        }
        let anchor = cx
            .anchor("board-actions")
            .unwrap_or_else(|| Rect::new(PANEL_W - 110.0, EXPANDED_H - 36.0, 96.0, 24.0));
        cx.pop_up_menu(menu, anchor, None);
    }

    pub fn run_board_menu_action(&mut self, action: MenuAction, cx: &mut Cx) {
        match action {
            MenuAction::Paste => self.paste_selected(cx),
            MenuAction::Copy => {
                let _ = self.copy_board_selected(cx);
            }
            MenuAction::QuickLook => {
                let _ = self.preview_board_selected();
            }
            MenuAction::Reveal => self.reveal_board_selected(cx),
            MenuAction::TogglePin => self.toggle_pin_selected(),
            MenuAction::Delete => self.delete_board_selected(cx),
        }
    }

    pub fn current_paste_label(&self) -> String {
        let name = self
            .paste_target
            .as_ref()
            .map_or("", |app| app.name.as_str());
        let trusted = self.host.is_accessibility_trusted(false);
        board::paste_label(name, trusted)
    }

    fn record_board_query_if_safe(&mut self, entry: &Entry) {
        let q = self.board.query.trim();
        if q.is_empty() || entry.is_sensitive() || self.board.has_sensitive_match() {
            return;
        }
        let now = self.now();
        if let Some(store) = &mut self.store {
            let _ = store.record_query("clipboard", q, now);
        }
    }

    // --- Clipboard capture / maintenance ---

    fn current_change_count(&self) -> isize {
        if self.use_mac_pasteboard {
            mac::pasteboard_change_count()
        } else {
            self.pasteboard.change_count()
        }
    }

    pub fn poll_clipboard(&mut self, cx: &mut Cx) -> bool {
        let cc = self.current_change_count();
        if cc == self.last_change_count {
            return false;
        }
        let snap = if self.use_mac_pasteboard {
            snapshot_from_mac()
        } else {
            let front = self.host.frontmost_app();
            let (bundle, name) = match front {
                Some(app) => (app.bundle_id, app.name),
                None => (String::new(), "Clipboard".to_owned()),
            };
            ClipboardSnapshot::from_coffee_pasteboard(&self.pasteboard, &bundle, &name)
        };
        if snap.types.iter().any(|t| t == OWN_WRITE_TYPE) {
            self.last_change_count = cc;
            return false;
        }
        let now = self.now();
        let Some(store) = &mut self.store else {
            self.last_change_count = cc;
            return false;
        };
        match store.capture_snapshot(&snap, now) {
            Ok(changed) => {
                self.last_change_count = cc;
                if changed {
                    self.board.stale = true;
                    if self.mode == Mode::Board && !self.presence.is_hidden() {
                        let q = self.board.query.clone();
                        self.board.refresh(store, &q, now);
                        self.ensure_board_detail(cx);
                    }
                }
                changed
            }
            Err(_) => {
                // Keep old `last_change_count` so the next poll retries.
                false
            }
        }
    }

    pub fn prune_clipboard(&mut self) {
        let now = self.now();
        if let Some(store) = &mut self.store {
            let _ = store.prune_expired(now);
        }
    }

    pub fn compact_clipboard_once(&mut self) {
        let now = self.now();
        if let Some(store) = &mut self.store {
            let _ = store.compact_one(now);
        }
    }

    pub fn schedule_hourly_compaction(&mut self, cx: &mut Cx) {
        let entity = cx.entity::<Panel>();
        self.compact_repeat_timer = Some(cx.every(COMPACT_INTERVAL, &entity, |panel, _| {
            panel.compact_clipboard_once();
        }));
    }

    // --- Presence & hotkeys ---

    pub fn hotkey_search(&mut self, cx: &mut Cx) {
        let focused =
            !self.presence.is_hidden() && self.window.is_some_and(|w| cx.key_window() == Some(w));
        let on_board = self.mode == Mode::Board;
        if self.presence.is_hidden() {
            self.capture_paste_target();
        }
        let (op, placed, mode) =
            self.presence
                .hotkey_search(focused, on_board, self.has_valid_frame);
        self.apply_presence_op(op, placed, mode, cx);
    }

    pub fn hotkey_board(&mut self, cx: &mut Cx) {
        let focused =
            !self.presence.is_hidden() && self.window.is_some_and(|w| cx.key_window() == Some(w));
        let on_board = self.mode == Mode::Board;
        if self.presence.is_hidden() {
            self.capture_paste_target();
        }
        let (op, placed, mode) =
            self.presence
                .hotkey_board(focused, on_board, self.has_valid_frame);
        self.apply_presence_op(op, placed, mode, cx);
    }

    fn capture_paste_target(&mut self) {
        if let Some(front) = self.host.frontmost_app()
            && front.pid > 0
            && front.pid != mac::own_pid()
        {
            self.paste_target = Some(front);
        }
    }

    fn apply_presence_op(&mut self, op: PresenceOp, placed: bool, mode: Mode, cx: &mut Cx) {
        match op {
            PresenceOp::None => {}
            PresenceOp::Hide => self.hide_panel(cx),
            PresenceOp::OrderFront => {
                self.paste_delivery.cancel();
                if mode != self.mode {
                    if mode == Mode::Board {
                        self.switch_to_board(cx);
                    } else {
                        self.switch_to_search(cx);
                    }
                }
                if let Some(win) = self.window {
                    self.host.order_front_window(win, 1.0, cx);
                    cx.activate_window(win);
                }
                cx.focus("search");
            }
            PresenceOp::ShowSeen => {
                self.paste_delivery.cancel();
                self.mode = mode;
                if mode == Mode::Board {
                    self.restore_board_state(self.now());
                    self.ensure_board_detail(cx);
                } else {
                    self.restore_search_state(cx);
                }
                if placed {
                    self.place_on_pointer_screen(cx);
                }
                if let Some(win) = self.window {
                    self.host.order_front_window(win, 1.0, cx);
                    cx.activate_window(win);
                }
            }
            PresenceOp::ShowUnseen => {
                self.paste_delivery.cancel();
                self.mode = mode;
                if mode == Mode::Board {
                    self.restore_board_state(self.now());
                    self.ensure_board_detail(cx);
                } else {
                    self.restore_search_state(cx);
                }
                if placed {
                    self.place_on_pointer_screen(cx);
                }
                if let Some(win) = self.window {
                    self.host.set_window_alpha(win, ENTRANCE_ALPHA, cx);
                    self.host.order_front_window(win, ENTRANCE_ALPHA, cx);
                    cx.activate_window(win);
                }
                let entity = cx.entity::<Panel>();
                self.entrance_timer = Some(cx.after(
                    Duration::from_millis(ENTRANCE_TIMEOUT_MS),
                    &entity,
                    |panel, cx| {
                        panel.on_entrance_timeout(cx);
                    },
                ));
            }
        }
    }

    pub fn on_frame_presented(&mut self, presented: bool, cx: &mut Cx) {
        if self.presence.frame_presented(presented) {
            self.has_valid_frame = true;
            if let Some(win) = self.window {
                self.host.set_window_alpha(win, 1.0, cx);
            }
        }
    }

    pub fn on_entrance_timeout(&mut self, cx: &mut Cx) {
        if self.presence.entrance_timed_out() {
            self.has_valid_frame = true;
            if let Some(win) = self.window {
                self.host.set_window_alpha(win, 1.0, cx);
            }
        }
    }

    pub fn handle_deactivate(&mut self, cx: &mut Cx) {
        let ql = self.host.is_quick_look_visible();
        if self.presence.focus_lost(ql) {
            self.save_retained_state();
            self.save_and_clear_on_hide(cx);
        }
    }

    fn save_retained_state(&mut self) {
        let now = self.now();
        if self.mode == Mode::Board {
            let filter_idx = board_filter_index(self.board.filter);
            let selected_id = self.board.selected_entry().map(|e| e.id);
            self.presence
                .save_board(&self.board.query, filter_idx, selected_id, now);
        } else {
            let selected_path = self
                .hits()
                .nth(self.selected)
                .map(|h| h.path.to_string_lossy().into_owned());
            self.presence.save_search(
                &self.query,
                selected_path,
                filter_to_index(self.filter),
                now,
            );
        }
    }

    pub fn hide_panel(&mut self, cx: &mut Cx) {
        self.save_retained_state();
        self.presence.hide();
        self.save_and_clear_on_hide(cx);
    }

    fn save_and_clear_on_hide(&mut self, cx: &mut Cx) {
        self.query.clear();
        self.found.clear();
        self.last_file_hits.clear();
        self.selected = 0;
        self.pending_select_key = None;
        self.completer.clear();
        self.suggestions.cancel();
        self.suggestions.items.clear();
        self.suggest_timer = None;
        #[cfg(target_os = "macos")]
        {
            self.suggest_task = None;
        }
        self.board.release_detail();
        self.board_detail_timer = None;
        self.preview_pixels = None;
        self.preview_loading_id = None;
        if let Some(win) = self.window {
            self.host.order_out_window(win, cx);
        }
        self.arm_expiry_timer(cx);
        self.sync_window_frame(cx);
    }

    pub fn arm_expiry_timer(&mut self, cx: &mut Cx) {
        self.expiry_timer = None;
        let Some(ms) = self.presence.next_expiry_delay_ms(self.now()) else {
            return;
        };
        let entity = cx.entity::<Panel>();
        self.expiry_timer = Some(cx.after(Duration::from_millis(ms), &entity, |panel, cx| {
            panel.check_expiry(cx);
        }));
    }

    pub fn check_expiry(&mut self, cx: &mut Cx) {
        let now = self.now();
        let (search_expired, board_expired) = self.presence.expire_if_due(now);
        if search_expired {
            self.completer.invalidate_history();
            self.suggestions.clear_cache();
        }
        if board_expired {
            self.board.forget();
        }
        if (search_expired || board_expired)
            && self.presence.retained_search.is_none()
            && self.presence.retained_board.is_none()
        {
            if let Some(cache) = &mut self.icons {
                cache.clear_session();
            }
            self.render_icons.clear();
            self.render_thumbs.clear();
            self.thumb_requested.clear();
            self.preview_pixels = None;
            self.preview_loading_id = None;
            if let Some(store) = &self.store {
                store.shrink_memory();
            }
            mac::malloc_pressure_relief();
        }
        self.arm_expiry_timer(cx);
    }

    // --- Window sizing & placement ---

    pub fn desired_size(&self) -> (f32, f32) {
        if self.presence.is_hidden() {
            return (PANEL_W, SEARCH_H);
        }
        if self.mode == Mode::Board
            || !self.query.trim().is_empty()
            || !self.suggested_apps.is_empty()
        {
            (PANEL_W, EXPANDED_H)
        } else {
            (PANEL_W, SEARCH_H)
        }
    }

    pub fn sync_window_frame(&mut self, cx: &mut Cx) {
        let Some(win) = self.window else {
            return;
        };
        let (w, h) = self.desired_size();
        let current = cx.window_frame(win);
        let next = resize_keeping_top(current, w, h);
        if !same_frame(current, next) {
            cx.set_window_frame(win, next);
        }
    }

    pub fn place_on_pointer_screen(&mut self, cx: &mut Cx) {
        let Some(win) = self.window else {
            return;
        };
        let screen = self.host.pointer_screen_visible_frame();
        let (w, h) = self.desired_size();
        let next = panel_frame(screen, w, h);
        cx.set_window_frame(win, next);
    }

    // --- Full Disk Access guidance ---

    pub fn check_full_disk_access(&mut self, cx: &mut Cx) {
        let granted = self.host.full_disk_access_granted();
        self.grant_state.begin(granted);
        self.apply_grant_actions(cx);
    }

    pub fn poll_full_disk_access(&mut self, cx: &mut Cx) {
        let granted = self.host.full_disk_access_granted();
        let settings = self.host.system_settings_window_frame();
        let parent = self.window.map(|w| cx.window_frame(w));
        let screen = self.host.pointer_screen_visible_frame();
        self.grant_state.poll(granted, settings, parent, screen);
        self.apply_grant_actions(cx);
    }

    fn apply_grant_actions(&mut self, cx: &mut Cx) {
        if self.grant_state.take_open_settings() {
            let _ = self.host.open_full_disk_access_settings();
        }
        if self.grant_state.take_rebuild_index() {
            self.build_index(cx);
        }
        if self.grant_state.take_hide() {
            self.close_permission_window(cx);
        }
        if self.grant_state.take_show() {
            let settings = self.host.system_settings_window_frame();
            let parent = self.window.map(|w| cx.window_frame(w));
            let screen = self.host.pointer_screen_visible_frame();
            let frame = anchor_frame(settings, parent, screen);
            if let Some((win, view)) = &self.permission_window {
                let win = *win;
                view.update(cx, |v, _| {
                    v.state = self.grant_state.clone();
                });
                let cur = cx.window_frame(win);
                if should_move(Some(cur), frame) {
                    cx.set_window_frame(win, frame);
                }
            } else {
                let entity = cx.entity::<Panel>();
                let bp = mac::main_bundle_path();
                let view = cx.new(
                    PermissionView::new(bp)
                        .with_state(self.grant_state.clone())
                        .with_dark_override(self.dark_override)
                        .with_on_close(move |cx| {
                            if entity.is_alive(cx) {
                                entity.update(cx, |p, cx| {
                                    p.grant_state.request_close();
                                    p.close_permission_window(cx);
                                });
                            }
                        }),
                );
                let win = open_permission_window(cx, view, frame);
                self.permission_window = Some((win, view));
            }
        } else if let Some((win, view)) = &self.permission_window {
            let win = *win;
            let granted = self.grant_state.phase == GrantPhase::Granted;
            view.update(cx, |v, _| v.set_granted(granted));
            if let Some(anchor) = self.grant_state.anchor {
                let cur = cx.window_frame(win);
                if should_move(Some(cur), anchor) {
                    cx.set_window_frame(win, anchor);
                }
            }
        }

        if self.grant_state.phase == GrantPhase::Granted && self.permission_window.is_some() {
            let entity = cx.entity::<Panel>();
            self.fda_linger_timer = Some(cx.after(
                Duration::from_millis(crate::permission::GRANTED_LINGER_MS),
                &entity,
                |panel, cx| {
                    panel.grant_state.linger_timed_out();
                    panel.apply_grant_actions(cx);
                },
            ));
        }

        self.fda_timer = None;
        if let Some(ms) = self.grant_state.poll_interval_ms() {
            let entity = cx.entity::<Panel>();
            self.fda_timer = Some(cx.after(Duration::from_millis(ms), &entity, |panel, cx| {
                panel.poll_full_disk_access(cx);
            }));
        }
    }

    pub fn close_permission_window(&mut self, cx: &mut Cx) {
        if let Some((win, _)) = self.permission_window.take() {
            cx.close_window(win);
        }
    }

    // --- Settings window ---

    pub fn maybe_auto_register_login_item(&self, cx: &mut Cx) {
        let stored = self
            .settings_backend
            .get(crate::settings::KEY_OPEN_AT_LOGIN)
            .as_deref()
            .and_then(parse_bool_flag);
        let bp = mac::main_bundle_path();
        let status = cx.login_item();
        if maybe_auto_register_login_item(bp.as_deref(), stored, status) {
            let _ = cx.set_login_item(true);
            self.settings_backend
                .set(crate::settings::KEY_OPEN_AT_LOGIN, "1");
        }
    }

    pub fn open_settings(&mut self, cx: &mut Cx) {
        if !self.presence.is_hidden() {
            self.hide_panel(cx);
        }
        if let Some((win, view)) = &self.settings_window {
            let win = *win;
            view.update(cx, |v, cx| v.refresh_login_item(cx));
            cx.activate_window(win);
            return;
        }
        let screen = self.host.pointer_screen_visible_frame();
        let frame = centred_frame(screen, crate::theme::SETTINGS_W, crate::theme::SETTINGS_H);
        let entity = cx.entity::<Panel>();
        let entity_close = entity;
        let backend = self.settings_backend.clone();
        let mut settings_view = SettingsView::new(backend)
            .with_dark_override(self.dark_override)
            .with_web_suggestions_cb(move |on, cx| {
                if entity.is_alive(cx) {
                    entity.update(cx, |p, cx| p.set_web_suggestions_enabled(on, cx));
                }
            })
            .with_on_close(move |cx| {
                if entity_close.is_alive(cx) {
                    entity_close.update(cx, |p, cx| p.close_settings(cx));
                }
            });
        settings_view.refresh_login_item(cx);
        let view = cx.new(settings_view);
        let win = open_settings_window(cx, view, frame);
        self.settings_window = Some((win, view));
    }

    pub fn close_settings(&mut self, cx: &mut Cx) {
        if let Some((win, _)) = self.settings_window.take() {
            cx.close_window(win);
        }
    }

    // --- Visible-window stamping and icon / thumbnail enqueueing (called from View::render) ---

    pub(crate) fn prepare_visible_search_rows(&mut self, cx: &Cx) {
        let offset_y = cx.scroll_offset("results").y;
        if self.showing_suggestions() {
            let total = self.suggested_apps.len();
            let (first, end) = visible_range(offset_y, total, SEARCH_VIEW_H);
            self.render_icons.clear();
            let mut cache = self.icons.take();
            if let Some(cache) = &mut cache {
                for hit in self.suggested_apps.iter().take(end).skip(first) {
                    if let Some(px) = cache.lookup_or_enqueue(&hit.path, true, false) {
                        self.render_icons.insert(hit.key(), px);
                    }
                }
            }
            self.icons = cache;
            return;
        }

        let filter = self.filter;
        let matching_indices: Vec<usize> = self
            .found
            .iter()
            .enumerate()
            .filter_map(|(i, h)| filter.includes(h).then_some(i))
            .collect();
        let (first, end) = visible_range(offset_y, matching_indices.len(), SEARCH_VIEW_H);
        self.render_icons.clear();
        let mut cache = self.icons.take();
        for &raw_idx in matching_indices.iter().take(end).skip(first) {
            let hit = &mut self.found[raw_idx];
            if matches!(hit.kind, Kind::File | Kind::Folder) && !hit.stamped {
                stamp_row(hit);
            }
            if hit.kind != Kind::Web
                && let Some(cache) = &mut cache
                && let Some(px) = cache.lookup_or_enqueue(
                    &hit.path,
                    hit.kind == Kind::App,
                    hit.kind == Kind::Folder,
                )
            {
                self.render_icons.insert(hit.key(), px);
            }
        }
        self.icons = cache;
    }

    pub(crate) fn prepare_visible_board_rows(&mut self, cx: &Cx) {
        let offset_y = cx.scroll_offset("board-list").y;
        let total = self.board.entries.len();
        let (first, end) = visible_range(offset_y, total, BOARD_VIEW_H);
        self.render_icons.clear();
        self.render_thumbs.clear();

        let keep_all = self.board.filter == BoardFilter::All && self.board.query.is_empty();
        let mut cache = self.icons.take();
        let store = self.store.as_ref();
        for idx in first..end {
            let entry = &self.board.entries[idx];
            if entry.kind == EntryKind::Image {
                if let Some(cache) = &mut cache {
                    let keep = keep_all && idx < 16;
                    if let Some(px) = cache.lookup_thumb_or_enqueue(entry.id, None, keep) {
                        self.render_thumbs.insert(entry.id, px);
                    } else if self.thumb_requested.insert(entry.id) {
                        let bytes = entry
                            .thumbnail
                            .clone()
                            .filter(|b| !b.is_empty())
                            .or_else(|| store.and_then(|s| s.load_image_bytes(entry)));
                        if let Some(px) = cache.lookup_thumb_or_enqueue(entry.id, bytes, keep) {
                            self.render_thumbs.insert(entry.id, px);
                        }
                    }
                }
            } else if let Some(path_str) = entry.file_path() {
                let path = Path::new(path_str);
                let is_app = path
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("app"));
                let is_folder = path_str.ends_with('/') || path.is_dir();
                if let Some(cache) = &mut cache
                    && let Some(px) = cache.lookup_or_enqueue(path, is_app, is_folder)
                {
                    self.render_icons.insert(path_str.to_owned(), px);
                }
            }
        }
        self.icons = cache;
    }

    pub(crate) fn cached_icon(&self, key: &str) -> Option<&Pixels> {
        self.render_icons.get(key)
    }

    pub(crate) fn cached_thumb(&self, id: i64) -> Option<&Pixels> {
        self.render_thumbs.get(&id)
    }

    pub(crate) fn cached_preview_pixels(&self, id: i64) -> Option<&Pixels> {
        self.preview_pixels
            .as_ref()
            .and_then(|(cur, px)| (*cur == id).then_some(px))
    }

    pub(crate) fn hovered_row(&self) -> Option<usize> {
        self.hovered_row
    }

    pub(crate) fn set_hovered_row(&mut self, row: Option<usize>) {
        self.hovered_row = row;
    }

    pub fn reload_apps(&mut self) {
        self.apps = scan_apps(&self.places.apps);
        self.reload_suggested_apps();
        if !self.query.trim().is_empty() && self.mode == Mode::Search {
            self.rebuild_rows_and_completion();
        }
    }

    pub fn icon_enqueued_count(&self) -> usize {
        self.icons.as_ref().map_or(0, IconCache::enqueued_count)
    }

    pub fn icon_cached_count(&self) -> usize {
        self.icons.as_ref().map_or(0, IconCache::cached_count)
    }

    pub fn has_loaded_icon(&self, key: &str) -> bool {
        self.icons.as_ref().is_some_and(|c| c.has_entry(key))
    }

    pub fn is_hit_stamped(&self, path: &Path) -> bool {
        self.found
            .iter()
            .find(|h| h.path == path)
            .is_some_and(|h| h.stamped)
    }

    pub fn store_ref(&self) -> Option<&Store> {
        self.store.as_ref()
    }

    pub fn store_mut(&mut self) -> Option<&mut Store> {
        self.store.as_mut()
    }

    pub fn is_memory_released(&self) -> bool {
        self.presence.retained_search.is_none()
            && self.presence.retained_board.is_none()
            && self.query.is_empty()
            && self.found.is_empty()
            && self.last_file_hits.is_empty()
            && self.render_icons.is_empty()
            && self.render_thumbs.is_empty()
            && self.preview_pixels.is_none()
            && self.icon_cached_count() == 0
    }
}

pub fn file_url(path: &Path) -> String {
    use std::os::unix::ffi::OsStrExt;
    let mut url = "file://".to_owned();
    for &byte in path.as_os_str().as_bytes() {
        match byte {
            b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'/' | b'-' | b'_' | b'.' | b'~' => {
                url.push(byte as char);
            }
            _ => url.push_str(&format!("%{byte:02X}")),
        }
    }
    url
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

#[cfg(target_os = "macos")]
fn decode_preview_pixels(bytes: &[u8], max_w: u32, max_h: u32) -> Option<Pixels> {
    use std::ffi::c_void;
    use std::ptr::{NonNull, null};

    type CFTypeRef = *const c_void;
    type CFIndex = isize;

    const CF_NUMBER_SINT64: CFIndex = 4;
    const BGRA_PREMULTIPLIED: u32 = 2 | (2 << 12);
    const CG_INTERPOLATION_HIGH: i32 = 3;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGPoint {
        x: f64,
        y: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGSize {
        width: f64,
        height: f64,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        static kCFBooleanTrue: CFTypeRef;

        fn CFRelease(obj: CFTypeRef);
        fn CFDataCreate(alloc: CFTypeRef, bytes: *const u8, len: CFIndex) -> CFTypeRef;
        fn CFNumberCreate(alloc: CFTypeRef, kind: CFIndex, value: *const c_void) -> CFTypeRef;
        fn CFDictionaryCreate(
            alloc: CFTypeRef,
            keys: *const CFTypeRef,
            values: *const CFTypeRef,
            n: CFIndex,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFTypeRef;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        static kCGColorSpaceSRGB: CFTypeRef;

        fn CGColorSpaceCreateWithName(name: CFTypeRef) -> CFTypeRef;
        fn CGBitmapContextCreate(
            data: *mut c_void,
            width: usize,
            height: usize,
            bits_per_component: usize,
            bytes_per_row: usize,
            space: CFTypeRef,
            bitmap_info: u32,
        ) -> CFTypeRef;
        fn CGContextSetInterpolationQuality(ctx: CFTypeRef, quality: i32);
        fn CGContextDrawImage(ctx: CFTypeRef, rect: CGRect, image: CFTypeRef);
        fn CGImageGetWidth(image: CFTypeRef) -> usize;
        fn CGImageGetHeight(image: CFTypeRef) -> usize;
    }

    #[link(name = "ImageIO", kind = "framework")]
    unsafe extern "C" {
        static kCGImageSourceThumbnailMaxPixelSize: CFTypeRef;
        static kCGImageSourceCreateThumbnailFromImageAlways: CFTypeRef;
        static kCGImageSourceCreateThumbnailWithTransform: CFTypeRef;

        fn CGImageSourceCreateWithData(data: CFTypeRef, options: CFTypeRef) -> CFTypeRef;
        fn CGImageSourceCreateThumbnailAtIndex(
            src: CFTypeRef,
            index: usize,
            options: CFTypeRef,
        ) -> CFTypeRef;
    }

    struct CfRef(NonNull<c_void>);
    impl CfRef {
        fn own(ptr: CFTypeRef) -> Option<Self> {
            NonNull::new(ptr.cast_mut()).map(Self)
        }
        fn ptr(&self) -> CFTypeRef {
            self.0.as_ptr()
        }
    }
    impl Drop for CfRef {
        fn drop(&mut self) {
            unsafe { CFRelease(self.ptr()) }
        }
    }

    if bytes.is_empty() || max_w == 0 || max_h == 0 || bytes.len() > isize::MAX as usize {
        return None;
    }
    let max_px = i64::from(max_w.max(max_h).min(2048));
    let data = CfRef::own(unsafe { CFDataCreate(null(), bytes.as_ptr(), bytes.len() as CFIndex) })?;
    let src = CfRef::own(unsafe { CGImageSourceCreateWithData(data.ptr(), null()) })?;
    let num = CfRef::own(unsafe {
        CFNumberCreate(
            null(),
            CF_NUMBER_SINT64,
            (&max_px as *const i64).cast::<c_void>(),
        )
    })?;
    let keys = unsafe {
        [
            kCGImageSourceThumbnailMaxPixelSize,
            kCGImageSourceCreateThumbnailFromImageAlways,
            kCGImageSourceCreateThumbnailWithTransform,
        ]
    };
    let values = unsafe { [num.ptr(), kCFBooleanTrue, kCFBooleanTrue] };
    let options = CfRef::own(unsafe {
        CFDictionaryCreate(
            null(),
            keys.as_ptr(),
            values.as_ptr(),
            keys.len() as CFIndex,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks,
        )
    })?;
    let cg =
        CfRef::own(unsafe { CGImageSourceCreateThumbnailAtIndex(src.ptr(), 0, options.ptr()) })?;
    let iw = unsafe { CGImageGetWidth(cg.ptr()) };
    let ih = unsafe { CGImageGetHeight(cg.ptr()) };
    if iw == 0 || ih == 0 {
        return None;
    }
    let scale = 1.0_f64.min((f64::from(max_w) / iw as f64).min(f64::from(max_h) / ih as f64));
    let dw = ((iw as f64 * scale).round() as u32).clamp(1, 2048);
    let dh = ((ih as f64 * scale).round() as u32).clamp(1, 2048);
    let stride = (dw as usize).checked_mul(4)?;
    let mut out = vec![0u8; stride.checked_mul(dh as usize)?];
    let space = CfRef::own(unsafe { CGColorSpaceCreateWithName(kCGColorSpaceSRGB) })?;
    let ctx = CfRef::own(unsafe {
        CGBitmapContextCreate(
            out.as_mut_ptr().cast::<c_void>(),
            dw as usize,
            dh as usize,
            8,
            stride,
            space.ptr(),
            BGRA_PREMULTIPLIED,
        )
    })?;
    unsafe {
        CGContextSetInterpolationQuality(ctx.ptr(), CG_INTERPOLATION_HIGH);
        CGContextDrawImage(
            ctx.ptr(),
            CGRect {
                origin: CGPoint { x: 0.0, y: 0.0 },
                size: CGSize {
                    width: f64::from(dw),
                    height: f64::from(dh),
                },
            },
            cg.ptr(),
        );
    }
    Some(Pixels::new(dw, dh, 2.0, out))
}

#[cfg(not(target_os = "macos"))]
fn decode_preview_pixels(_bytes: &[u8], _max_w: u32, _max_h: u32) -> Option<Pixels> {
    None
}
