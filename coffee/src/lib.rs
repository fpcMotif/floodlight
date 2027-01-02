pub mod bench;
pub mod board;
pub mod icons;
pub mod index;
pub mod mac;
pub mod panel;
pub mod permission;
pub mod presence;
pub mod search;
pub mod settings;
pub mod store;
pub mod suggestions;
pub mod theme;
mod view;

use std::time::Duration;

use coffee::{Cx, Entity, Menu, StatusItem, Window, WindowId};

use crate::panel::Panel;
use crate::theme::{CORNER_RADIUS, EXPANDED_H, PANEL_W, SEARCH_H};

const CLIPBOARD_POLL_INTERVAL: Duration = Duration::from_millis(500);
const PRUNE_INTERVAL: Duration = Duration::from_secs(3600);
const COMPACT_INITIAL_DELAY: Duration = Duration::from_secs(2);

const OWNED_CHORDS: [&str; 18] = [
    "cmd-c",
    "cmd-,",
    "cmd-w",
    "cmd-r",
    "cmd-k",
    "cmd-d",
    "cmd-o",
    "cmd-y",
    "cmd-.",
    "cmd-enter",
    "cmd-1",
    "cmd-2",
    "cmd-3",
    "cmd-4",
    "cmd-5",
    "cmd-6",
    "shift-cmd-backspace",
    "alt-cmd-backspace",
];

fn panel_window_spec(height: f32) -> Window {
    let mut window = Window::new("Nanospot Coffee")
        .size(PANEL_W, height)
        .resizable(false)
        .panel()
        .floating()
        .transparent_titlebar()
        .transparent();
    for chord in OWNED_CHORDS {
        window = window.own_key(chord);
    }
    window
}

fn configure_window(cx: &mut Cx, window: WindowId, dark_override: Option<bool>) {
    let ns_window = cx.ns_window(window);
    mac::configure_panel_window(ns_window, mac::LEVEL_STATUS, f64::from(CORNER_RADIUS), true);
    if dark_override.is_some() {
        mac::set_window_appearance(ns_window, dark_override);
    }
}

fn initial_height(panel: &Panel) -> f32 {
    if panel.query.trim().is_empty() && panel.suggested_count() == 0 && !panel.is_board() {
        SEARCH_H
    } else {
        EXPANDED_H
    }
}

/// Opens the panel window for parity tests and standalone embedded runs.
pub fn open(cx: &mut Cx, panel: Panel) -> Entity<Panel> {
    let height = initial_height(&panel);
    let dark_override = panel.dark_override();
    let root = cx.new(panel);
    let window = cx.window(panel_window_spec(height), root);
    configure_window(cx, window, dark_override);
    cx.focus("search");
    root.update(cx, |panel, cx| {
        panel.attach_window(window, cx);
        panel.build_index(cx);
    });
    root
}

/// Opens a visible panel window for GUI latency benchmarks without global hotkeys,
/// status-bar integration, Full Disk Access prompts, or clipboard polling.
pub fn open_bench(cx: &mut Cx, panel: Panel) -> (Entity<Panel>, WindowId) {
    let height = initial_height(&panel);
    let dark_override = panel.dark_override();
    let root = cx.new(panel);
    let window = cx.window(panel_window_spec(height), root);
    configure_window(cx, window, dark_override);
    cx.focus("search");
    root.update(cx, |panel, cx| {
        panel.attach_window(window, cx);
        panel.place_on_pointer_screen(cx);
        panel.build_index(cx);
    });
    (root, window)
}

/// Launches the full Nanospot Coffee accessory app with global hotkeys, menu bar item,
/// live FSEvents index watcher, clipboard polling, periodic pruning/compaction, and
/// Full Disk Access guidance.
pub fn open_app(cx: &mut Cx, panel: Panel) -> (Entity<Panel>, WindowId) {
    coffee::accessory();
    let height = initial_height(&panel);
    let dark_override = panel.dark_override();
    let root = cx.new(panel);
    let window = cx.window(panel_window_spec(height), root);
    configure_window(cx, window, dark_override);

    let tray_menu = Menu::new("Nanospot")
        .item("Search Files and Apps", "", &root, |p, _, cx| {
            p.hotkey_search(cx);
        })
        .item("Clipboard History", "", &root, |p, _, cx| {
            p.hotkey_board(cx);
        })
        .separator()
        .item("Settings…", "cmd-,", &root, |p, _, cx| {
            p.open_settings(cx);
        })
        .separator()
        .item("Quit Nanospot Coffee", "cmd-q", &root, |_, _, cx| {
            cx.quit();
        });
    let status_item = cx.status_menu(
        StatusItem::new()
            .symbol("magnifyingglass", "Nanospot")
            .tooltip("Nanospot"),
        tray_menu,
    );

    let (hk_tx, hk_rx) = coffee::channel::<u32>();
    let hotkeys = mac::HotKeyHandle::register(move |id| {
        hk_tx.send(id);
    });
    cx.on_message(&root, hk_rx, |panel, id, cx| match id {
        mac::HOTKEY_SEARCH_ID => panel.hotkey_search(cx),
        mac::HOTKEY_BOARD_ID => panel.hotkey_board(cx),
        _ => {}
    });

    cx.on_deactivate(&root, |panel, cx| {
        panel.handle_deactivate(cx);
    });

    let poll_timer = cx.every(CLIPBOARD_POLL_INTERVAL, &root, |panel, cx| {
        let _ = panel.poll_clipboard(cx);
    });
    let prune_timer = cx.every(PRUNE_INTERVAL, &root, |panel, _| {
        panel.prune_clipboard();
    });
    let compact_init = cx.after(COMPACT_INITIAL_DELAY, &root, |panel, cx| {
        panel.compact_clipboard_once();
        panel.schedule_hourly_compaction(cx);
    });

    cx.focus("search");
    root.update(cx, |panel, cx| {
        panel.attach_window(window, cx);
        panel.set_status_item(status_item);
        panel.set_hotkeys(hotkeys);
        panel.store_app_timers(poll_timer, prune_timer, compact_init);
        panel.place_on_pointer_screen(cx);
        panel.mark_shown();
        panel.maybe_auto_register_login_item(cx);
        panel.check_full_disk_access(cx);
        panel.build_index(cx);
    });

    (root, window)
}
