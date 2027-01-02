use std::cell::{Cell, RefCell};
use std::collections::BTreeSet;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use coffee::{Cx, Driver, Entity, Rect, pasteboard};
use nanospot_coffee::{
    board::MenuAction,
    index::SearchReply,
    mac::{self, FrontApp, OWN_WRITE_TYPE},
    open,
    panel::{Panel, Places, TestHost, TestHostState, file_url},
    presence::{Mode, panel_frame},
    search::Filter,
    settings::SettingsBackend,
    store::{ClipboardSnapshot, ContentKind, EntryKind, MAX_FILE_COUNT, MAX_TEXT_BYTES, Store},
    theme::{EXPANDED_H, FDA_H, FDA_W, PANEL_W, SEARCH_H, SETTINGS_H, SETTINGS_W},
};

const MANY: usize = 200;

const SAMPLE_PNG: &[u8] = &[
    137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 16, 0, 0, 0, 16, 8, 6,
    0, 0, 0, 31, 243, 255, 97, 0, 0, 1, 201, 73, 68, 65, 84, 120, 156, 21, 204, 161, 141, 80, 49,
    0, 0, 208, 211, 55, 0, 3, 48, 0, 3, 48, 0, 3, 48, 0, 190, 216, 38, 184, 26, 114, 73, 29, 201,
    183, 84, 23, 219, 4, 87, 131, 169, 174, 174, 174, 254, 186, 250, 120, 95, 60, 251, 94, 94, 223,
    222, 223, 63, 240, 145, 79, 124, 230, 11, 95, 249, 198, 119, 126, 240, 147, 95, 252, 230, 15,
    127, 249, 199, 203, 235, 219, 17, 28, 193, 17, 28, 193, 17, 28, 193, 17, 28, 193, 17, 28, 193,
    17, 28, 193, 17, 28, 193, 17, 156, 39, 184, 5, 183, 224, 22, 220, 130, 91, 112, 11, 110, 193,
    45, 184, 5, 183, 224, 22, 220, 130, 91, 112, 11, 110, 193, 253, 4, 91, 176, 5, 91, 176, 5, 91,
    176, 5, 91, 176, 5, 91, 176, 5, 91, 176, 5, 91, 176, 5, 91, 176, 159, 96, 9, 150, 96, 9, 150,
    96, 9, 150, 96, 9, 150, 96, 9, 150, 96, 9, 150, 96, 9, 214, 19, 76, 193, 20, 76, 193, 20, 76,
    193, 20, 76, 193, 20, 76, 193, 20, 76, 193, 20, 76, 193, 20, 76, 193, 124, 130, 33, 24, 130,
    33, 24, 130, 33, 24, 130, 33, 24, 130, 33, 24, 130, 33, 24, 130, 33, 24, 130, 33, 24, 79, 208,
    5, 93, 208, 5, 93, 208, 5, 93, 208, 5, 93, 208, 5, 93, 208, 5, 93, 208, 5, 93, 208, 5, 253, 9,
    154, 160, 9, 154, 160, 9, 154, 160, 9, 154, 160, 9, 154, 160, 9, 154, 160, 9, 154, 160, 9, 154,
    160, 61, 65, 21, 84, 65, 21, 84, 65, 21, 84, 65, 21, 84, 65, 21, 84, 65, 21, 84, 65, 21, 84,
    65, 21, 212, 39, 40, 130, 34, 40, 130, 34, 40, 130, 34, 40, 130, 34, 40, 130, 34, 40, 130, 34,
    40, 130, 34, 40, 130, 242, 4, 151, 224, 18, 92, 130, 75, 112, 9, 46, 193, 37, 184, 4, 151, 224,
    18, 92, 130, 75, 112, 9, 46, 193, 37, 184, 158, 32, 11, 178, 32, 11, 178, 32, 11, 178, 32, 11,
    178, 32, 11, 178, 32, 11, 178, 32, 11, 178, 32, 11, 242, 19, 36, 65, 18, 36, 65, 18, 36, 65,
    18, 36, 65, 18, 36, 65, 18, 36, 65, 18, 36, 65, 18, 36, 65, 122, 130, 40, 136, 130, 40, 136,
    130, 40, 136, 130, 40, 136, 130, 40, 136, 130, 40, 136, 130, 40, 136, 130, 40, 136, 79, 16, 4,
    65, 16, 4, 65, 16, 4, 65, 16, 4, 65, 16, 4, 65, 16, 4, 65, 16, 4, 65, 16, 4, 225, 253, 63, 38,
    84, 155, 31, 121, 142, 76, 125, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130,
];

type Case = fn(&mut Ui);

const CASES: [(&str, Case); 29] = [
    ("empty-panel", an_empty_panel_shows_only_the_field),
    (
        "search-apps-and-files",
        a_query_finds_apps_and_files_apps_first,
    ),
    ("filters", a_filter_narrows_the_rows),
    (
        "arrows",
        arrows_stop_at_the_ends_and_keep_the_selection_in_view,
    ),
    ("open", return_opens_the_selected_row),
    ("no-match", a_query_with_no_match_says_so),
    ("escape", escape_clears_the_query),
    ("app-order", app_order_and_top_hit),
    ("app-icons", app_icons_load_lazily_and_dedup),
    ("row-details", row_details_load_lazily_for_visible_rows),
    ("all-filters", all_filter_chips_narrow_and_auto_reset),
    ("selection", selection_clicks_reveal_and_copy),
    ("suggested-apps", suggested_apps_rank_open_prune_and_clear),
    ("completion", inline_completion_accepts_and_suppresses),
    ("link-row", link_row_normalizes_urls_and_skips_prose),
    ("web-rows", web_rows_suggestions_cache_and_engines),
    ("query-history", query_history_persists_ranks_and_clears),
    ("live-index", live_index_follows_changes_and_keeps_selection),
    ("async-search", async_search_drops_late_stale_replies),
    ("hotkeys", hotkeys_toggle_and_preserve_paste_target),
    ("presence", presence_retains_five_minutes_then_releases),
    ("panel-size", panel_size_resizes_keeping_top_edge),
    ("glass", glass_renders_light_and_dark_modes),
    (
        "clipboard-capture",
        clipboard_capture_skips_private_and_enforces_caps,
    ),
    ("clipboard-board", clipboard_board_filters_pins_menu_deletes),
    ("clipboard-paste", clipboard_paste_delivers_or_falls_back),
    ("quick-look", quick_look_previews_files_and_images),
    ("disk-access", disk_access_guide_drag_card_and_grant),
    ("settings", settings_window_persists_and_toggles_web),
];

const TODO: [&str; 0] = [];

struct Ui<'a> {
    driver: Driver<'a>,
    panel: Entity<Panel>,
    root: PathBuf,
}

impl Ui<'_> {
    fn press(&mut self, chord: &str) {
        let window = self.driver.window();
        self.driver.cx().activate_window(window);
        self.driver.key(chord);
        self.driver.settle();
    }

    fn find(&mut self, query: &str) {
        self.driver.type_into("search", query);
        self.driver.settle();
    }

    fn line(&mut self, key: &str) -> Option<String> {
        let tag = format!("#{key} ");
        let tree = self.driver.tree(None);
        let line = tree.lines().find(|line| line.contains(&tag))?;
        Some(line.to_owned())
    }

    fn says(&mut self, text: &str) -> bool {
        self.driver.tree(None).contains(text)
    }

    fn selected(&mut self) -> usize {
        self.panel
            .update(self.driver.cx(), |panel, _| panel.selected)
    }

    fn shot(&mut self, name: &str) {
        if let Ok(dir) = std::env::var("PARITY_SHOTS") {
            std::fs::create_dir_all(&dir).expect("create the screenshot folder");
            self.driver.shot(&format!("{dir}/{name}.png"));
        }
    }
}

fn an_empty_panel_shows_only_the_field(ui: &mut Ui) {
    assert!(ui.driver.is_focused("search"));
    assert!(ui.line("filter").is_none() && ui.line("hit-0").is_none());
}

fn a_query_finds_apps_and_files_apps_first(ui: &mut Ui) {
    ui.find("atlas");
    let first = ui.line("hit-0").expect("a first result");
    assert!(first.contains("\"Atlas\""), "the app comes first: {first}");
    assert!(ui.says("atlas notes.txt") && ui.says("atlas maps"));
    assert!(ui.says("3 results"));
    ui.shot("search");
}

fn a_filter_narrows_the_rows(ui: &mut Ui) {
    ui.find("atlas");
    ui.driver.command("set filter 3");
    ui.driver.settle();
    assert!(ui.says("1 result"));
    assert!(ui.says("atlas maps") && !ui.says("atlas notes.txt"));
    ui.driver.command("set filter 0");
    ui.driver.settle();
    assert!(ui.says("3 results"));
}

fn arrows_stop_at_the_ends_and_keep_the_selection_in_view(ui: &mut Ui) {
    ui.find("row");
    assert!(ui.says(&format!("{MANY} results")));
    ui.press("up");
    assert_eq!(ui.selected(), 0);
    for _ in 0..MANY + 5 {
        ui.press("down");
    }
    assert_eq!(ui.selected(), MANY - 1);
    assert!(ui.line(&format!("hit-{}", MANY - 1)).is_some());
    assert!(
        ui.line("hit-0").is_none(),
        "only rows near the view are built"
    );
}

fn return_opens_the_selected_row(ui: &mut Ui) {
    ui.find("notes");
    ui.press("enter");
    let notes = ui.root.join("home/atlas notes.txt");
    assert_eq!(ui.driver.opened_urls(), [file_url(&notes)]);
}

fn a_query_with_no_match_says_so(ui: &mut Ui) {
    ui.find("zzqqxx");
    assert!(ui.says("No results match “zzqqxx”"));
}

fn escape_clears_the_query(ui: &mut Ui) {
    ui.find("atlas");
    ui.press("escape");
    assert!(ui.line("hit-0").is_none());
}

// --- Helpers for the 22 ported parity cases (isolated temp data only) ---

fn wait_until_indexed(cx: &mut Cx, panel: Entity<Panel>, window: coffee::WindowId) {
    let mut driver = cx.driver(window);
    let deadline = Instant::now() + Duration::from_secs(10);
    while panel.update(driver.cx(), |p, _| p.indexing) {
        assert!(Instant::now() < deadline, "no index within 10 s");
        std::thread::sleep(Duration::from_millis(5));
        driver.settle();
    }
    driver.settle();
}

fn wait_for(ui: &mut Ui, timeout: Duration, mut pred: impl FnMut(&mut Ui) -> bool) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        ui.driver.settle();
        if pred(ui) {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn base_places(root: &Path) -> Places {
    Places {
        home: root.join("home"),
        index: root.join("index/names.flix"),
        apps: vec![root.join("apps")],
    }
}

fn write_file(path: &Path, data: impl AsRef<[u8]>) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("create parent folder");
    }
    std::fs::write(path, data).expect("write fixture file");
}

fn shot_window(cx: &mut Cx, window: coffee::WindowId, name: &str) {
    if let Ok(dir) = std::env::var("PARITY_SHOTS") {
        std::fs::create_dir_all(&dir).expect("create the screenshot folder");
        let mut driver = cx.driver(window);
        driver.settle();
        driver.shot(&format!("{dir}/{name}.png"));
    }
}

fn fresh_root() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().expect("create a temporary folder");
    let root = dir.path().canonicalize().expect("resolve the folder");
    std::fs::create_dir_all(root.join("home")).expect("create home");
    std::fs::create_dir_all(root.join("apps")).expect("create apps");
    (dir, root)
}

// --- 22 ported parity cases ---

fn app_order_and_top_hit(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    std::fs::create_dir_all(root.join("apps/Cal.app/Contents")).expect("Cal.app");
    write_file(&root.join("apps/Cal.app/Contents/Info.plist"), "plist");
    std::fs::create_dir_all(root.join("apps/Supercal.app")).expect("Supercal.app");
    std::fs::create_dir_all(root.join("target/RealSafari.app")).expect("RealSafari.app");
    symlink(
        root.join("target/RealSafari.app"),
        root.join("apps/Safari.app"),
    )
    .expect("symlink Safari.app");
    symlink(
        root.join("target/Missing.app"),
        root.join("apps/Broken.app"),
    )
    .expect("broken symlink");
    std::fs::create_dir_all(root.join("home/cal")).expect("cal dir");
    write_file(&root.join("home/cal.txt"), "cal");
    std::fs::create_dir_all(root.join("home/Nested.app/Contents")).expect("nested app");
    write_file(
        &root.join("home/Nested.app/Contents/cal-internal.txt"),
        "internal",
    );

    let panel = open(cx, Panel::new(base_places(&root)));
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local.find("cal");
    let first = local.line("hit-0").expect("hit-0");
    assert!(first.contains("\"Cal\""), "exact app first: {first}");
    let titles: Vec<String> = local.panel.update(local.driver.cx(), |p, _| {
        p.hits().map(|h| h.title()).collect()
    });
    let cal_pos = titles.iter().position(|t| t == "Cal").expect("Cal present");
    let super_pos = titles
        .iter()
        .position(|t| t == "Supercal")
        .expect("Supercal present");
    let dir_pos = titles.iter().position(|t| t == "cal").expect("cal dir");
    assert!(
        cal_pos < super_pos && super_pos < dir_pos,
        "prefix app < substring app < folder: {titles:?}"
    );
    assert!(
        !titles.iter().any(|t| t.contains("cal-internal")),
        "bundle internals excluded: {titles:?}"
    );
    assert!(local.says("Top Hit"), "Top Hit label on row 0 under All");
    assert!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.is_top_hit(0))
    );

    local.driver.command("set filter 1");
    local.driver.settle();
    assert!(
        !local
            .panel
            .update(local.driver.cx(), |p, _| p.is_top_hit(0)),
        "non-All filter drops Top Hit"
    );

    local.find("saf");
    local.driver.command("set filter 0");
    local.driver.settle();
    assert!(local.says("Safari"), "symlinked .app indexed");

    local.find("brok");
    assert!(
        !local.says("Broken"),
        "broken .app symlink skipped: {}",
        local.driver.tree(None)
    );

    drop(local);
    cx.close_window(window);
}

fn app_icons_load_lazily_and_dedup(ui: &mut Ui) {
    ui.find("row");
    let _ = wait_for(ui, Duration::from_secs(3), |u| {
        u.panel
            .update(u.driver.cx(), |p, _| p.icon_cached_count() > 0)
    });
    let (enqueued_top, txt_loaded, last_key_loaded) = ui.panel.update(ui.driver.cx(), |p, _| {
        let last_path = p.hits().nth(MANY - 1).map(|h| h.path.clone());
        let last_loaded = last_path.is_some_and(|path| p.has_loaded_icon(&path.to_string_lossy()));
        (
            p.icon_enqueued_count(),
            p.has_loaded_icon("ext:txt"),
            last_loaded,
        )
    });
    assert!(txt_loaded, "real macOS icon loaded for .txt rows in view");
    assert!(!last_key_loaded, "out-of-view row icon must not load");

    // Add another query hitting two distinct .txt files: ext:txt is already cached, so 0 new fetches.
    let before = ui
        .panel
        .update(ui.driver.cx(), |p, _| p.icon_enqueued_count());
    assert!(enqueued_top >= 1, "at least one icon fetch occurred");
    ui.find("row00");
    let after = ui
        .panel
        .update(ui.driver.cx(), |p, _| p.icon_enqueued_count());
    assert_eq!(after, before, "shared ext:txt icon must deduplicate");

    // Real .app icon should load when Atlas is searched.
    ui.find("atlas");
    let atlas_key = format!("app:{}", ui.root.join("apps/Atlas.app").display());
    let loaded = wait_for(ui, Duration::from_secs(3), |u| {
        u.panel
            .update(u.driver.cx(), |p, _| p.has_loaded_icon(&atlas_key))
    });
    assert!(loaded, "real .app icon loaded off main thread");
}

fn row_details_load_lazily_for_visible_rows(ui: &mut Ui) {
    let sized_file = ui.root.join("home/many/row000.txt");
    write_file(&sized_file, vec![b'a'; 1500]);
    let last_file = ui.root.join(format!("home/many/row{:03}.txt", MANY - 1));

    ui.find("row");
    let (first_stamped, last_stamped) = ui.panel.update(ui.driver.cx(), |p, _| {
        (p.is_hit_stamped(&sized_file), p.is_hit_stamped(&last_file))
    });
    assert!(first_stamped, "visible row000.txt should be stamped");
    assert!(
        !last_stamped,
        "out-of-view row199.txt must not be stamped at top"
    );
    assert!(
        ui.says("2 KB"),
        "1500 bytes formats as '2 KB': {}",
        ui.driver.tree(None)
    );
    assert!(
        ui.says("Today at"),
        "fresh file displays relative date 'Today at': {}",
        ui.driver.tree(None)
    );

    for _ in 0..MANY + 2 {
        ui.press("down");
    }
    let last_stamped_after = ui
        .panel
        .update(ui.driver.cx(), |p, _| p.is_hit_stamped(&last_file));
    assert!(
        last_stamped_after,
        "scrolling down lazily stamps row199.txt"
    );
}

fn all_filter_chips_narrow_and_auto_reset(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    std::fs::create_dir_all(root.join("apps/Mix.app")).expect("Mix.app");
    std::fs::create_dir_all(root.join("home/mix folder")).expect("mix folder");
    write_file(&root.join("home/mix.pdf"), "pdf");
    write_file(&root.join("home/mix.png"), SAMPLE_PNG);
    write_file(&root.join("home/mix.docx"), "doc");
    write_file(&root.join("home/mix.bin"), "bin");

    let panel = open(cx, Panel::new(base_places(&root)));
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local.find("mix");
    let opts = local
        .panel
        .update(local.driver.cx(), |p, _| p.filter_options());
    assert_eq!(opts, Filter::ALL, "all 7 filter chips should be visible");
    let tree = local.driver.tree(None);
    for expected in [
        "All 6",
        "Apps 1",
        "Files 4",
        "Folders 1",
        "PDFs 1",
        "Images 1",
        "Documents 1",
    ] {
        assert!(
            tree.contains(expected),
            "missing chip count {expected} in {tree}"
        );
    }

    local.press("cmd-2");
    assert!(local.says("1 result") && local.says("Mix"));
    local.press("cmd-3");
    assert!(local.says("4 results"));
    local.press("cmd-4");
    assert!(local.says("1 result") && local.says("mix folder"));
    local.press("cmd-5");
    assert!(local.says("1 result") && local.says("mix.pdf"));

    // Select Images (index 5) then Images (dynamic) auto-resets when query drops images.
    local.driver.command("set filter 5");
    local.driver.settle();
    assert!(local.says("mix.png"));
    local.find("zznone");
    let active = local.panel.update(local.driver.cx(), |p, _| p.filter);
    assert_eq!(active, Filter::All, "dynamic filter auto-resets at 0 hits");
    let opts_after = local
        .panel
        .update(local.driver.cx(), |p, _| p.filter_options());
    assert_eq!(
        opts_after,
        Filter::PRIMARY,
        "dynamic chips disappear when count is 0"
    );

    drop(local);
    cx.close_window(window);
}

fn selection_clicks_reveal_and_copy(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    write_file(&root.join("home/alpha.txt"), "alpha");
    write_file(&root.join("home/beta.txt"), "beta");
    let host_state = Rc::new(RefCell::new(TestHostState::default()));
    let pb = pasteboard::unique();

    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_host(Rc::new(TestHost::new(Rc::clone(&host_state))))
            .with_pasteboard(pb.clone()),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root: root.clone(),
    };

    local.find("alpha");
    let _ = local.driver.opened_urls();
    let hit0 = local.driver.anchor("hit-0").expect("hit-0 rect");
    local
        .driver
        .click(hit0.x + hit0.w * 0.5, hit0.y + hit0.h * 0.5);
    assert_eq!(local.selected(), 0);
    assert!(
        local.driver.opened_urls().is_empty(),
        "single click selects only"
    );

    local
        .driver
        .double_click(hit0.x + hit0.w * 0.5, hit0.y + hit0.h * 0.5);
    let alpha = root.join("home/alpha.txt");
    assert_eq!(local.driver.opened_urls(), [file_url(&alpha)]);

    local.press("cmd-enter");
    assert_eq!(host_state.borrow().reveals, [alpha.clone()]);

    local.press("cmd-c");
    assert!(
        pb.has(OWN_WRITE_TYPE),
        "Cmd-C marks pasteboard with own-write"
    );
    assert_eq!(pb.files(), [alpha]);

    drop(local);
    cx.close_window(window);
    pb.release();
}

fn suggested_apps_rank_open_prune_and_clear(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    std::fs::create_dir_all(root.join("apps/Alpha.app")).expect("Alpha.app");
    std::fs::create_dir_all(root.join("apps/Beta.app")).expect("Beta.app");
    std::fs::create_dir_all(root.join("apps/Gamma.app")).expect("Gamma.app");
    let db = root.join("data/clip.sqlite3");
    let imgs = root.join("data/imgs");
    let mut store = Store::open_path(&db, &imgs).expect("temp sqlite");
    let now = 1_700_000_000.0;
    let alpha = root.join("apps/Alpha.app");
    let beta = root.join("apps/Beta.app");
    let gamma = root.join("apps/Gamma.app");
    store
        .record_app_open(&alpha.to_string_lossy(), now)
        .expect("open alpha");
    for _ in 0..3 {
        store
            .record_app_open(&beta.to_string_lossy(), now)
            .expect("open beta");
    }
    store
        .record_app_open(&gamma.to_string_lossy(), now + 10.0)
        .expect("open gamma");

    let clock = Rc::new(Cell::new(now + 20.0));
    let clock_fn = Rc::clone(&clock);
    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_store(store)
            .with_clock(Rc::new(move || clock_fn.get())),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root: root.clone(),
    };

    assert!(local.says("Suggestions"), "empty panel shows Suggestions");
    let first = local.line("hit-0").expect("suggested row 0");
    let second = local.line("hit-1").expect("suggested row 1");
    assert!(first.contains("Beta"), "most opened first: {first}");
    assert!(second.contains("Gamma"), "more recent tie next: {second}");
    assert!(local.says("⌘2"), "shows Cmd-2 shortcut badge");

    let _ = local.driver.opened_urls();
    local.press("cmd-2");
    assert_eq!(local.driver.opened_urls(), [file_url(&gamma)]);

    // Remove Gamma.app from disk and reload: it must be pruned from Suggestions.
    std::fs::remove_dir_all(&gamma).expect("remove gamma");
    local.panel.update(local.driver.cx(), |p, _| {
        p.reload_apps();
    });
    local.driver.settle();
    assert!(!local.says("Gamma"), "removed app pruned from suggestions");

    local.press("alt-cmd-backspace");
    assert!(
        local.line("hit-0").is_none(),
        "Opt-Cmd-Backspace clears suggested apps"
    );

    drop(local);
    cx.close_window(window);
}

fn inline_completion_accepts_and_suppresses(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    std::fs::create_dir_all(root.join("apps/Visual Studio Code.app")).expect("vscode");
    let panel = open(cx, Panel::new(base_places(&root)));
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local.find("vi");
    assert_eq!(
        local.panel.update(local.driver.cx(), |p, _| p
            .completion_suffix()
            .map(str::to_owned)),
        Some("sual Studio Code".to_owned())
    );
    assert!(local.says("sual Studio Code"));

    // Option-Right accepts one word at a time.
    local.press("alt-right");
    let q1 = local
        .panel
        .update(local.driver.cx(), |p, _| p.query.clone());
    assert_eq!(q1, "visual");
    local.press("alt-right");
    let q2 = local
        .panel
        .update(local.driver.cx(), |p, _| p.query.clone());
    assert_eq!(q2, "visual Studio");

    // Tab accepts the remaining completion.
    local.press("tab");
    let q3 = local
        .panel
        .update(local.driver.cx(), |p, _| p.query.clone());
    assert_eq!(q3, "visual Studio Code");

    // Right arrow accepts full completion on a fresh prefix.
    local.find("vi");
    local.press("right");
    let q4 = local
        .panel
        .update(local.driver.cx(), |p, _| p.query.clone());
    assert_eq!(q4, "visual Studio Code");

    // Backspace suppresses inline ghost completion.
    local.find("vis");
    local.find("vi");
    assert!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.completion_suffix().is_none()),
        "backspace suppresses completion"
    );

    drop(local);
    cx.close_window(window);
}

fn link_row_normalizes_urls_and_skips_prose(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    write_file(&root.join("home/README.md"), "# readme");
    let panel = open(cx, Panel::new(base_places(&root)).with_web_search(true));
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local.find("github.com/org/repo");
    let first = local.line("hit-0").expect("link hit-0");
    assert!(first.contains("Open github.com"), "got {first}");
    let _ = local.driver.opened_urls();
    local.press("enter");
    assert_eq!(local.driver.opened_urls(), ["https://github.com/org/repo"]);

    local.find("localhost:3000");
    let first_local = local.line("hit-0").expect("localhost hit-0");
    assert!(first_local.contains("Open localhost"));
    let _ = local.driver.opened_urls();
    local.press("enter");
    assert_eq!(local.driver.opened_urls(), ["http://localhost:3000"]);

    local.find("see github.com.");
    assert!(!local.says("Open github.com"), "prose must stay a search");

    local.find("README.md");
    assert!(!local.says("Open README.md"), "doc filename not a link");

    drop(local);
    cx.close_window(window);
}

fn spawn_mock_suggest_server() -> (String, Arc<AtomicUsize>, Arc<AtomicBool>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
    listener
        .set_nonblocking(true)
        .expect("nonblocking mock listener");
    let addr = listener.local_addr().expect("local addr");
    let hits = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(AtomicBool::new(false));
    let hits_bg = Arc::clone(&hits);
    let stop_bg = Arc::clone(&stop);
    std::thread::spawn(move || {
        while !stop_bg.load(Ordering::Relaxed) {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let mut buf = [0u8; 2048];
                    let _ = stream.read(&mut buf);
                    hits_bg.fetch_add(1, Ordering::SeqCst);
                    let body = r#"["rust",["rust lang","rust book","rust cargo","rust async","rust ignored fifth"]]"#;
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes());
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(_) => break,
            }
        }
    });
    (format!("http://{addr}/suggest?q="), hits, stop)
}

fn web_rows_suggestions_cache_and_engines(ui: &mut Ui) {
    let (base_url, req_count, stop) = spawn_mock_suggest_server();
    let clock = Rc::new(Cell::new(1000.0));
    let clock_fn = Rc::clone(&clock);
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();

    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_web_search(true)
            .with_suggest_base_url(base_url)
            .with_clock(Rc::new(move || clock_fn.get())),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local.find("rust");
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.trigger_suggest_now(cx));
    let got_suggs = wait_for(&mut local, Duration::from_secs(5), |u| {
        u.panel
            .update(u.driver.cx(), |p, _| !p.suggestions.items.is_empty())
    });
    assert!(got_suggs, "mock suggestion server replied");
    assert_eq!(req_count.load(Ordering::SeqCst), 1);

    let titles: Vec<String> = local.panel.update(local.driver.cx(), |p, _| {
        p.hits().map(|h| h.title()).collect()
    });
    assert_eq!(
        titles,
        [
            "Google",
            "rust lang",
            "rust book",
            "rust cargo",
            "rust async",
            "YouTube",
            "X",
            "Grok"
        ],
        "exact ordering with max 4 suggestions"
    );

    // Return on YouTube opens YouTube search URL.
    for _ in 0..5 {
        local.press("down");
    }
    let _ = local.driver.opened_urls();
    local.press("enter");
    assert_eq!(
        local.driver.opened_urls(),
        ["https://www.youtube.com/results?search_query=rust"]
    );

    // Within 5-minute TTL (299s later): cache hit, no new HTTP request.
    clock.set(1299.0);
    local.find("other");
    local.find("rust");
    assert_eq!(req_count.load(Ordering::SeqCst), 1, "served from TTL cache");
    assert!(local.says("rust lang"));

    // Past 5-minute TTL (301s later): cache expired, refetch increments request count.
    clock.set(1301.0);
    local.find("other");
    local.find("rust");
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.trigger_suggest_now(cx));
    let refetched = wait_for(&mut local, Duration::from_secs(5), |_| {
        req_count.load(Ordering::SeqCst) == 2
    });
    assert!(refetched, "expired cache refetches after 301s");

    // Suppressed on links, paths, and 1-byte queries.
    local.find("github.com");
    assert!(!local.says("YouTube"), "suppressed on links");
    local.find("/tmp");
    assert!(!local.says("YouTube"), "suppressed on paths");
    local.find("r");
    let before = req_count.load(Ordering::SeqCst);
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.trigger_suggest_now(cx));
    local.driver.settle();
    assert_eq!(
        req_count.load(Ordering::SeqCst),
        before,
        "skip 1-byte query"
    );

    // Disabling web suggestions removes suggestion rows immediately.
    local.find("rust");
    local.panel.update(local.driver.cx(), |p, cx| {
        p.set_web_suggestions_enabled(false, cx);
    });
    local.driver.settle();
    assert!(!local.says("rust lang"), "suggestions hidden when disabled");

    stop.store(true, Ordering::Relaxed);
    drop(local);
    cx.close_window(window);
}

fn query_history_persists_ranks_and_clears(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    write_file(&root.join("home/atlas report.txt"), "r");
    let db = root.join("data/history.sqlite3");
    let imgs = root.join("data/imgs");

    // First session: record two competing prefixes in SQLite.
    {
        let mut store = Store::open_path(&db, &imgs).expect("open temp db");
        let now = 2_000_000.0;
        store.record_query("search", "atlantica", now).expect("q1");
        for _ in 0..4 {
            store
                .record_query("search", "atlas report", now + 10.0)
                .expect("q2");
        }
    }

    // Restart with a fresh Panel over the same temporary SQLite database.
    let store2 = Store::open_path(&db, &imgs).expect("reopen temp db");
    let clock = Rc::new(Cell::new(2_000_020.0));
    let clock_fn = Rc::clone(&clock);
    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_store(store2)
            .with_clock(Rc::new(move || clock_fn.get())),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root: root.clone(),
    };

    local.find("atl");
    assert_eq!(
        local.panel.update(local.driver.cx(), |p, _| p
            .completion_suffix()
            .map(str::to_owned)),
        Some("as report".to_owned()),
        "frecency-ranked query persisted across restart"
    );

    local.press("shift-cmd-backspace");
    let remaining = local.panel.update(local.driver.cx(), |p, _| {
        p.store_ref()
            .and_then(|s| s.complete_query("search", "atl", 2_000_020.0).ok())
            .flatten()
    });
    assert!(
        remaining.is_none(),
        "Shift-Cmd-Backspace clears query history"
    );

    drop(local);
    cx.close_window(window);
}

fn live_index_follows_changes_and_keeps_selection(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    write_file(&root.join("home/atlas notes.txt"), "notes");
    let panel = open(cx, Panel::new(base_places(&root)).with_live_watcher(true));
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root: root.clone(),
    };

    local.find("atlas");
    let target = root.join("home/atlas notes.txt");
    assert!(local.says("atlas notes.txt"));

    // Create two files (one sorts before atlas notes.txt, one after).
    write_file(&root.join("home/atlas aardvark.txt"), "a");
    write_file(&root.join("home/atlas zebra.txt"), "z");

    let seen_both = wait_for(&mut local, Duration::from_secs(10), |u| {
        u.says("atlas aardvark.txt") && u.says("atlas zebra.txt")
    });
    assert!(seen_both, "FSEvents watcher picked up new files");
    let selected_path = local.panel.update(local.driver.cx(), |p, _| {
        p.hits().nth(p.selected).map(|h| h.path.clone())
    });
    assert_eq!(
        selected_path,
        Some(target),
        "selection stays on atlas notes.txt across live index updates"
    );

    // Delete atlas zebra.txt and verify it disappears.
    std::fs::remove_file(root.join("home/atlas zebra.txt")).expect("remove zebra");
    let removed = wait_for(&mut local, Duration::from_secs(10), |u| {
        !u.says("atlas zebra.txt")
    });
    assert!(removed, "FSEvents watcher removed deleted file");

    drop(local);
    cx.close_window(window);
}

fn async_search_drops_late_stale_replies(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    std::fs::create_dir_all(root.join("apps/Atlas.app")).expect("Atlas.app");
    write_file(&root.join("home/row001.txt"), "row");

    let panel = open(cx, Panel::new(base_places(&root)).with_async_search(true));
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local.panel.update(local.driver.cx(), |p, _| {
        p.set_search_delay(Some(Duration::from_millis(80)))
    });
    local.find("row");
    let old_seq = local
        .panel
        .update(local.driver.cx(), |p, _| p.pending_seq());

    // Immediately switch to "atlas": app publishes synchronously without waiting for "row".
    local.find("atlas");
    assert!(local.says("Atlas"), "app row appears immediately");

    // Inject a late stale reply for the old "row" sequence and confirm it is dropped.
    let accepted = local.panel.update(local.driver.cx(), |p, cx| {
        p.apply_search_reply(
            SearchReply {
                seq: old_seq,
                query: "row".to_owned(),
                hits: vec![],
            },
            cx,
        )
    });
    assert!(!accepted, "stale search reply must be dropped");
    assert!(local.says("Atlas"), "current results remain intact");

    drop(local);
    cx.close_window(window);
}

fn hotkeys_toggle_and_preserve_paste_target(ui: &mut Ui) {
    // Verify registration never panics (may return None if another process holds the chord).
    let _hk = mac::HotKeyHandle::register(|_| {});

    let host_state = Rc::new(RefCell::new(TestHostState::default()));
    host_state.borrow_mut().frontmost_app = Some(FrontApp {
        pid: 4242,
        bundle_id: "com.apple.Notes".to_owned(),
        name: "Notes".to_owned(),
    });
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    let panel = open(
        cx,
        Panel::new(base_places(&root)).with_host(Rc::new(TestHost::new(Rc::clone(&host_state)))),
    );
    let window = *cx.windows().last().expect("panel window");
    let other = cx.window(
        coffee::Window::new("Other").size(200, 100),
        cx.new(OtherWin),
    );
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    // Hide first, then summon search via Option-Space from hidden (records Notes as target).
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hide_panel(cx));
    local.driver.settle();
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_search(cx));
    assert!(
        !local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden())
    );
    assert_eq!(
        local.panel.update(local.driver.cx(), |p, _| p.mode),
        Mode::Search
    );

    // Switch to board in place with Option-Shift-C, preserving Notes paste target.
    host_state.borrow_mut().frontmost_app = Some(FrontApp {
        pid: 9999,
        bundle_id: "com.other.App".to_owned(),
        name: "Other".to_owned(),
    });
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_board(cx));
    assert_eq!(
        local.panel.update(local.driver.cx(), |p, _| p.mode),
        Mode::Board
    );
    assert!(
        !local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden()),
        "switching search->board stays visible"
    );

    // Focused board hides on second Option-Shift-C.
    local.driver.cx().activate_window(window);
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_board(cx));
    assert!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden())
    );

    // Summon search, focus another window so search is unfocused -> raises without hiding.
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_search(cx));
    local.driver.cx().activate_window(other);
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_search(cx));
    assert!(
        !local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden()),
        "unfocused search raises instead of hiding"
    );

    // Focused search hides on Option-Space.
    local.driver.cx().activate_window(window);
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_search(cx));
    assert!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden())
    );

    drop(local);
    cx.close_window(other);
    cx.close_window(window);
}

struct OtherWin;
impl coffee::View for OtherWin {
    fn render(&mut self, _: &mut Cx) -> coffee::Node {
        coffee::col().size_full()
    }
}

fn presence_retains_five_minutes_then_releases(ui: &mut Ui) {
    let clock = Rc::new(Cell::new(10_000.0));
    let clock_fn = Rc::clone(&clock);
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    std::fs::create_dir_all(root.join("apps/Atlas.app")).expect("Atlas.app");
    write_file(&root.join("home/atlas notes.txt"), "notes");

    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_retention_seconds(300.0)
            .with_clock(Rc::new(move || clock_fn.get())),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local.find("atlas");
    local.press("down");
    assert_eq!(local.selected(), 1);
    local.press("escape");
    assert!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden())
    );

    // Within 5 minutes (+60s): query and selection restore.
    clock.set(10_060.0);
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_search(cx));
    local.driver.settle();
    assert_eq!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.query.clone()),
        "atlas"
    );
    assert_eq!(local.selected(), 1);

    // Hide again, advance past 300s (+301s), trigger expiry -> memory released.
    local.press("escape");
    clock.set(10_362.0);
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.check_expiry(cx));
    assert!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.is_memory_released()),
        "expired retained session releases memory"
    );

    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_search(cx));
    local.driver.settle();
    assert_eq!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.query.clone()),
        "",
        "re-summon after expiry starts clean"
    );

    drop(local);
    cx.close_window(window);
}

fn panel_size_resizes_keeping_top_edge(ui: &mut Ui) {
    let window = ui.driver.window();
    let (cw, ch) = ui.panel.update(ui.driver.cx(), |p, _| p.desired_size());
    assert_eq!((cw, ch), (PANEL_W, SEARCH_H));
    let top_empty = ui.driver.cx().window_frame(window).y;

    ui.find("atlas");
    let (ew, eh) = ui.panel.update(ui.driver.cx(), |p, _| p.desired_size());
    assert_eq!((ew, eh), (PANEL_W, EXPANDED_H));
    let frame_expanded = ui.driver.cx().window_frame(window);
    assert!(
        (frame_expanded.y - top_empty).abs() < 0.5,
        "top edge stays anchored across expand: {top_empty} vs {}",
        frame_expanded.y
    );

    ui.find("");
    let (_, ch2) = ui.panel.update(ui.driver.cx(), |p, _| p.desired_size());
    assert_eq!(ch2, SEARCH_H);
    let top_collapsed = ui.driver.cx().window_frame(window).y;
    assert!((top_collapsed - top_empty).abs() < 0.5);

    // Check cursor-screen placement across primary, secondary (negative X), and compact screens.
    let primary = panel_frame(Rect::new(0.0, 0.0, 1440.0, 900.0), PANEL_W, EXPANDED_H);
    assert!(primary.x >= 0.0 && primary.y >= 0.0);
    assert!(primary.y + primary.h <= 900.0);
    let left_screen = panel_frame(Rect::new(-1920.0, 0.0, 1920.0, 1080.0), PANEL_W, SEARCH_H);
    assert!(left_screen.x < 0.0 && left_screen.x + left_screen.w < 0.0);
    let small = panel_frame(Rect::new(0.0, 0.0, 800.0, 500.0), PANEL_W, EXPANDED_H);
    assert!(small.y >= 0.0, "clamps to screen top when tight");
}

fn glass_renders_light_and_dark_modes(ui: &mut Ui) {
    let dir = tempfile::tempdir().expect("temp shot dir");
    ui.panel
        .update(ui.driver.cx(), |p, cx| p.set_dark_override(Some(true), cx));
    ui.find("atlas");
    let dark_path = dir.path().join("dark.png");
    ui.driver.shot(&dark_path.to_string_lossy());
    ui.shot("glass-dark");

    ui.panel
        .update(ui.driver.cx(), |p, cx| p.set_dark_override(Some(false), cx));
    ui.driver.settle();
    let light_path = dir.path().join("light.png");
    ui.driver.shot(&light_path.to_string_lossy());
    ui.shot("glass-light");

    let dark_bytes = std::fs::read(&dark_path).expect("read dark shot");
    let light_bytes = std::fs::read(&light_path).expect("read light shot");
    assert!(!dark_bytes.is_empty() && !light_bytes.is_empty());
    assert_ne!(
        dark_bytes, light_bytes,
        "dark and light glass renders must differ visually"
    );
}

fn clipboard_capture_skips_private_and_enforces_caps(ui: &mut Ui) {
    let dir = tempfile::tempdir().expect("temp clip dir");
    let db = dir.path().join("clip.sqlite3");
    let imgs = dir.path().join("imgs");
    let mut store = Store::open_path(&db, &imgs).expect("temp store");
    let pb = pasteboard::unique();
    let now = 5_000_000.0;

    let sample_file = dir.path().join("note.txt");
    write_file(&sample_file, "hello");

    // Capture plain, link, color, code, file, and PNG image.
    pb.set(&[pasteboard::Item::Text("hello world")]);
    let snap = ClipboardSnapshot::from_coffee_pasteboard(&pb, "com.apple.TextEdit", "TextEdit");
    assert!(store.capture_snapshot(&snap, now).expect("plain"));

    // Consecutive duplicate skipped.
    assert!(!store.capture_snapshot(&snap, now + 1.0).expect("dup"));

    pb.set(&[pasteboard::Item::Text("https://example.com/docs")]);
    let snap = ClipboardSnapshot::from_coffee_pasteboard(&pb, "com.apple.Safari", "Safari");
    assert!(store.capture_snapshot(&snap, now + 2.0).expect("link"));

    pb.set(&[pasteboard::Item::Text("#ff5500")]);
    let snap = ClipboardSnapshot::from_coffee_pasteboard(&pb, "com.apple.TextEdit", "TextEdit");
    assert!(store.capture_snapshot(&snap, now + 3.0).expect("color"));

    pb.set(&[pasteboard::Item::Text("{\"ok\":true}")]);
    let snap = ClipboardSnapshot::from_coffee_pasteboard(&pb, "com.apple.TextEdit", "TextEdit");
    assert!(store.capture_snapshot(&snap, now + 4.0).expect("json"));

    pb.set(&[pasteboard::Item::Files(std::slice::from_ref(&sample_file))]);
    let snap = ClipboardSnapshot::from_coffee_pasteboard(&pb, "com.apple.finder", "Finder");
    assert!(store.capture_snapshot(&snap, now + 5.0).expect("file"));

    pb.set(&[pasteboard::Item::Png(SAMPLE_PNG)]);
    let snap =
        ClipboardSnapshot::from_coffee_pasteboard(&pb, "com.apple.screencaptureui", "Screenshot");
    assert!(store.capture_snapshot(&snap, now + 6.0).expect("png"));

    let entries = store.list_entries("", 50).expect("list");
    assert_eq!(entries.len(), 6);
    assert!(entries.iter().any(|e| e.content_kind == ContentKind::Link));
    assert!(entries.iter().any(|e| e.content_kind == ContentKind::Color));
    assert!(entries.iter().any(|e| e.content_kind == ContentKind::Code));
    assert!(entries.iter().any(|e| e.kind == EntryKind::File));
    assert!(
        entries
            .iter()
            .any(|e| e.kind == EntryKind::Image && e.title() == "Screenshot")
    );

    // All 5 privacy skip types MUST be skipped.
    for skip_ty in [
        OWN_WRITE_TYPE,
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.apple.is-sensitive",
    ] {
        pb.set(&[
            pasteboard::Item::Text("secret"),
            pasteboard::Item::Data(skip_ty, b"1"),
        ]);
        let s = ClipboardSnapshot::from_coffee_pasteboard(&pb, "com.example.App", "App");
        assert!(
            !store.capture_snapshot(&s, now + 10.0).expect("skip check"),
            "{skip_ty} must be skipped"
        );
    }

    // Oversized text rejected; >100 files rejected.
    let huge = "x".repeat(MAX_TEXT_BYTES + 1);
    assert!(
        !store
            .capture_text(&huge, "a", "A", now + 20.0)
            .expect("huge")
    );
    let many_files: Vec<PathBuf> = (0..=MAX_FILE_COUNT)
        .map(|i| dir.path().join(format!("f{i}.txt")))
        .collect();
    let many_snap = ClipboardSnapshot {
        files: many_files,
        source_bundle: "com.apple.finder".to_owned(),
        source_name: "Finder".to_owned(),
        ..Default::default()
    };
    assert!(
        !store
            .capture_snapshot(&many_snap, now + 21.0)
            .expect("too many files")
    );
    assert_eq!(store.list_entries("", 50).expect("still 6").len(), 6);

    // Pin survives 30-day prune.
    let first_id = entries[0].id;
    store.toggle_pin(first_id, now + 30.0).expect("pin");
    let pruned = store.prune_expired(now + 40.0 * 86_400.0).expect("prune");
    assert_eq!(pruned, 5);
    assert_eq!(store.list_entries("", 50).expect("pin kept").len(), 1);

    pb.release();
    let _ = ui;
}

fn clipboard_board_filters_pins_menu_deletes(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    let db = root.join("board/clip.sqlite3");
    let imgs = root.join("board/imgs");
    let mut store = Store::open_path(&db, &imgs).expect("temp board store");
    let now = 6_000_000.0;
    let doc_path = root.join("home/board-doc.txt");
    write_file(&doc_path, "fn main() {}\n");

    store
        .capture_text("plain meeting note", "com.apple.Notes", "Notes", now)
        .expect("text");
    store
        .capture_text(
            "https://instant.coffee",
            "com.apple.Safari",
            "Safari",
            now + 1.0,
        )
        .expect("link");
    store
        .capture_text("#0a84ff", "com.apple.Notes", "Notes", now + 2.0)
        .expect("color");
    let file_snap = ClipboardSnapshot {
        files: vec![doc_path],
        source_bundle: "com.apple.finder".to_owned(),
        source_name: "Finder".to_owned(),
        ..Default::default()
    };
    store.capture_snapshot(&file_snap, now + 3.0).expect("file");
    let img_snap = ClipboardSnapshot {
        image: Some((SAMPLE_PNG.to_vec(), false)),
        source_bundle: "com.apple.screencaptureui".to_owned(),
        source_name: "Screenshot".to_owned(),
        ..Default::default()
    };
    store.capture_snapshot(&img_snap, now + 4.0).expect("image");

    let panel = open(cx, Panel::new(base_places(&root)).with_store(store));
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_board(cx));
    local.driver.settle();
    assert!(local.says("Filter clipboard"));
    assert!(local.says("5 entries"));
    assert!(local.says("Information"));
    local.shot("board");

    // Filters Cmd-2 (Text), Cmd-3 (Files), Cmd-4 (Images), Cmd-1 (All).
    local.press("cmd-2");
    assert!(local.says("3 entries"));
    local.press("cmd-3");
    assert!(local.says("1 entry"));
    local.press("cmd-4");
    assert!(local.says("1 entry"));
    local.press("cmd-1");
    assert!(local.says("5 entries"));

    // Pin bottom entry -> moves to top and selection follows it.
    for _ in 0..4 {
        local.press("down");
    }
    let pinned_id = local
        .panel
        .update(local.driver.cx(), |p, _| {
            p.board.selected_entry().map(|e| e.id)
        })
        .expect("selected entry");
    local.press("cmd-.");
    assert_eq!(
        local.panel.update(local.driver.cx(), |p, _| p
            .board
            .selected_entry()
            .map(|e| e.id)),
        Some(pinned_id),
        "selection follows pinned entry"
    );
    assert_eq!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.board.selected),
        0,
        "pinned entry moved to top"
    );

    // Cmd-K actions menu populates exact 6 items; Delete removes entry in place.
    local.press("cmd-k");
    let menu_titles: Vec<String> = local.panel.update(local.driver.cx(), |p, _| {
        p.last_board_menu.iter().map(|m| m.title.clone()).collect()
    });
    assert_eq!(menu_titles.len(), 6, "6 Cmd-K items: {menu_titles:?}");
    assert_eq!(menu_titles[4], "Unpin");
    assert_eq!(menu_titles[5], "Delete");

    local.panel.update(local.driver.cx(), |p, cx| {
        p.run_board_menu_action(MenuAction::Delete, cx);
    });
    local.driver.settle();
    assert!(local.says("4 entries"), "deleted entry in place");

    drop(local);
    cx.close_window(window);
}

fn clipboard_paste_delivers_or_falls_back(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    let mut store = Store::open_in_memory().expect("mem store");
    store
        .capture_text("paste me", "com.apple.Notes", "Notes", 100.0)
        .expect("seed");
    let host_state = Rc::new(RefCell::new(TestHostState {
        frontmost_app: Some(FrontApp {
            pid: 4242,
            bundle_id: "com.apple.Notes".to_owned(),
            name: "Notes".to_owned(),
        }),
        ax_trusted: true,
        pid_active: false,
        ..Default::default()
    }));
    let pb = pasteboard::unique();

    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_store(store)
            .with_host(Rc::new(TestHost::new(Rc::clone(&host_state))))
            .with_pasteboard(pb.clone()),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    // Hide so hotkey_board notes Notes (pid 4242) as paste target.
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hide_panel(cx));
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_board(cx));
    local.driver.settle();
    assert_eq!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.current_paste_label()),
        "Paste to Notes"
    );

    // Return writes entry with own-write marker, hides panel BEFORE pasting, then delivers Cmd-V.
    local.press("enter");
    assert!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden())
    );
    assert_eq!(pb.text().as_deref(), Some("paste me"));
    assert!(pb.has(OWN_WRITE_TYPE));
    assert!(
        !local
            .panel
            .update(local.driver.cx(), |p, cx| p.poll_clipboard(cx)),
        "own-write skipped"
    );

    // Target activates and settles -> posts Cmd-V once.
    host_state.borrow_mut().pid_active = true;
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.tick_paste_delivery(cx));
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.tick_paste_delivery(cx));
    assert_eq!(host_state.borrow().cmd_v_posts, 1);

    // Copy-only with Cmd-C keeps board open and posts no Cmd-V.
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_board(cx));
    local.driver.settle();
    local.press("cmd-c");
    assert!(
        !local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden())
    );
    assert_eq!(host_state.borrow().cmd_v_posts, 1);

    // Without Accessibility permission: copy-only fallback (0 new Cmd-V posts).
    host_state.borrow_mut().ax_trusted = false;
    assert_eq!(
        local
            .panel
            .update(local.driver.cx(), |p, _| p.current_paste_label()),
        "Copy"
    );
    local.press("enter");
    assert_eq!(host_state.borrow().cmd_v_posts, 1);

    drop(local);
    cx.close_window(window);
    pb.release();
}

fn quick_look_previews_files_and_images(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    let file_path = root.join("home/preview.txt");
    write_file(&file_path, "preview content");
    let db = root.join("ql/clip.sqlite3");
    let imgs = root.join("ql/imgs");
    let mut store = Store::open_path(&db, &imgs).expect("temp ql store");
    store
        .capture_text("plain text", "com.apple.Notes", "Notes", 10.0)
        .expect("text");
    let file_snap = ClipboardSnapshot {
        files: vec![file_path.clone()],
        source_bundle: "com.apple.finder".to_owned(),
        source_name: "Finder".to_owned(),
        ..Default::default()
    };
    store.capture_snapshot(&file_snap, 11.0).expect("file");
    let img_snap = ClipboardSnapshot {
        image: Some((SAMPLE_PNG.to_vec(), false)),
        source_bundle: "com.apple.screencaptureui".to_owned(),
        source_name: "Screenshot".to_owned(),
        ..Default::default()
    };
    store.capture_snapshot(&img_snap, 12.0).expect("image");

    let host_state = Rc::new(RefCell::new(TestHostState::default()));
    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_store(store)
            .with_host(Rc::new(TestHost::new(Rc::clone(&host_state)))),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);
    let mut local = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };

    local
        .panel
        .update(local.driver.cx(), |p, cx| p.hotkey_board(cx));
    local.driver.settle();

    // Row 0 is image: Cmd-Y writes temp PNG and toggles Quick Look.
    local.press("cmd-y");
    assert_eq!(host_state.borrow().quick_looks.len(), 1);
    assert!(
        host_state.borrow().quick_looks[0]
            .extension()
            .is_some_and(|e| e == "png")
    );

    // Quick Look visible keeps board open on deactivate.
    local
        .panel
        .update(local.driver.cx(), |p, cx| p.handle_deactivate(cx));
    assert!(
        !local
            .panel
            .update(local.driver.cx(), |p, _| p.presence.is_hidden())
    );
    host_state.borrow_mut().quick_look_visible = false;

    // Row 1 is file: empty filter + Space previews the file path.
    local.press("down");
    local.press("space");
    assert_eq!(host_state.borrow().quick_looks.last(), Some(&file_path));

    // Row 2 is plain text: Space does not trigger Quick Look.
    local.press("down");
    let before = host_state.borrow().quick_looks.len();
    local.press("space");
    assert_eq!(host_state.borrow().quick_looks.len(), before);

    drop(local);
    cx.close_window(window);
}

fn disk_access_guide_drag_card_and_grant(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    let host_state = Rc::new(RefCell::new(TestHostState {
        fda_granted: false,
        ..Default::default()
    }));
    let panel = open(
        cx,
        Panel::new(base_places(&root)).with_host(Rc::new(TestHost::new(Rc::clone(&host_state)))),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);

    panel.update(cx, |p, cx| p.check_full_disk_access(cx));
    let fda_win = panel
        .update(cx, |p, _| p.permission_window_id())
        .expect("FDA guide window opened");
    let fda_frame = cx.window_frame(fda_win);
    assert_eq!((fda_frame.w, fda_frame.h), (FDA_W, FDA_H));
    assert_eq!(host_state.borrow().fda_settings_opens, 1);

    let mut fda_driver = cx.driver(fda_win);
    fda_driver.settle();
    let tree = fda_driver.tree(None);
    assert!(tree.contains("Drag Nanospot into the Full Disk Access list"));
    assert!(fda_driver.anchor("drag-card").is_some());
    assert!(tree.contains("Or click + in System Settings and choose Nanospot"));
    drop(fda_driver);
    shot_window(cx, fda_win, "disk-access");

    // Granting flips to "Full Disk Access Granted".
    host_state.borrow_mut().fda_granted = true;
    panel.update(cx, |p, cx| p.poll_full_disk_access(cx));
    let mut fda_driver = cx.driver(fda_win);
    fda_driver.settle();
    assert!(fda_driver.tree(None).contains("Full Disk Access Granted"));
    drop(fda_driver);

    // Close dismisses FDA window cleanly.
    panel.update(cx, |p, cx| p.close_permission_window(cx));
    assert!(panel.update(cx, |p, _| p.permission_window_id().is_none()));
    cx.close_window(window);
}

fn settings_window_persists_and_toggles_web(ui: &mut Ui) {
    let cx = ui.driver.cx();
    let (_tmp, root) = fresh_root();
    let settings_file = root.join("temp-settings.cfg");
    let panel = open(
        cx,
        Panel::new(base_places(&root))
            .with_web_search(true)
            .with_settings_backend(SettingsBackend::TempFile(settings_file.clone())),
    );
    let window = *cx.windows().last().expect("panel window");
    wait_until_indexed(cx, panel, window);

    let mut driver = cx.driver(window);
    driver.cx().activate_window(window);
    driver.key("cmd-,");
    driver.settle();
    drop(driver);

    let settings_win = panel
        .update(cx, |p, _| p.settings_window_id())
        .expect("Settings window opened via Cmd-,");
    let frame = cx.window_frame(settings_win);
    assert_eq!((frame.w, frame.h), (SETTINGS_W, SETTINGS_H));

    let mut sd = cx.driver(settings_win);
    sd.settle();
    let tree = sd.tree(None);
    assert!(tree.contains("Open at login"), "Open at login row: {tree}");
    assert!(
        tree.contains("Web suggestions"),
        "Web suggestions row: {tree}"
    );
    assert!(tree.contains("Made with Coffee"));
    drop(sd);
    shot_window(cx, settings_win, "settings");

    // Toggle Web suggestions off via hosted switch command and verify persistence.
    let mut sd = cx.driver(settings_win);
    sd.command("set web-suggestions 0");
    sd.settle();
    sd.cx().activate_window(settings_win);
    sd.key("escape");
    sd.settle();
    drop(sd);
    assert!(panel.update(cx, |p, _| p.settings_window_id().is_none()));
    let saved = std::fs::read_to_string(&settings_file).expect("read temp settings");
    assert!(
        saved.contains("web_suggestions=0"),
        "web_suggestions persisted: {saved}"
    );
    assert!(
        !panel.update(cx, |p, _| p.suggestions.enabled),
        "panel received disabled web suggestions"
    );

    // Reopen Settings and confirm persisted value, then close with Cmd-W.
    let mut driver = cx.driver(window);
    driver.cx().activate_window(window);
    driver.key("cmd-,");
    driver.settle();
    drop(driver);
    let settings_win2 = panel
        .update(cx, |p, _| p.settings_window_id())
        .expect("Settings reopened");
    let mut sd2 = cx.driver(settings_win2);
    sd2.settle();
    sd2.cx().activate_window(settings_win2);
    sd2.key("cmd-w");
    sd2.settle();
    drop(sd2);
    assert!(panel.update(cx, |p, _| p.settings_window_id().is_none()));

    cx.close_window(window);
}

fn check_list() {
    let cases: BTreeSet<&str> = CASES.iter().map(|(id, _)| *id).collect();
    assert_eq!(cases.len(), CASES.len(), "every case needs its own id");
    for id in TODO {
        assert!(!cases.contains(id), "{id} has a case; remove it from TODO");
    }
    println!("parity {} of {}", CASES.len(), CASES.len() + TODO.len());
    if std::env::var_os("PARITY_STRICT").is_some() {
        assert!(TODO.is_empty(), "still to port: {TODO:?}");
    }
}

fn check(cx: &mut Cx, id: &str, case: Case) {
    let dir = tempfile::tempdir().expect("create a temporary folder");
    let root = dir.path().canonicalize().expect("resolve the folder");
    for folder in ["home/atlas maps", "home/many", "apps/Atlas.app"] {
        std::fs::create_dir_all(root.join(folder)).expect("create a folder");
    }
    std::fs::write(root.join("home/atlas notes.txt"), "notes").expect("write a file");
    for at in 0..MANY {
        let file = root.join(format!("home/many/row{at:03}.txt"));
        std::fs::write(file, "").expect("write a file");
    }
    let places = Places {
        home: root.join("home"),
        index: root.join("index/names.flix"),
        apps: vec![root.join("apps")],
    };
    let panel = open(cx, Panel::new(places));
    let window = *cx.windows().last().expect("the test window is open");
    let mut ui = Ui {
        driver: cx.driver(window),
        panel,
        root,
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    while ui.panel.update(ui.driver.cx(), |panel, _| panel.indexing) {
        assert!(Instant::now() < deadline, "no index within 10 s");
        std::thread::sleep(Duration::from_millis(5));
        ui.driver.settle();
    }
    case(&mut ui);
    println!("ok {id}");
    drop(ui);
    cx.close_window(window);
}

fn main() {
    check_list();
    coffee::run_test(
        |cx| cx.stay_open_without_windows(),
        |cx| {
            for (id, case) in CASES {
                check(cx, id, case);
            }
        },
    )
}
