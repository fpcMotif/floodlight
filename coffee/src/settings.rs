//! Settings persistence helpers, login-item policy, and Coffee SettingsView.

use std::fs;
use std::path::{Path, PathBuf};
use std::rc::Rc;

use coffee::{Cx, Entity, LoginItem, Rect, View, Window, WindowId, col, native, row, spacer, text};

use crate::mac;
use crate::theme::{
    HAIRLINE, MICRO_SIZE, Palette, SETTINGS_GROUP_RADIUS, SETTINGS_H, SETTINGS_ROW_H, SETTINGS_W,
    SPACE_BAR, SPACE_EDGE, SPACE_GAP, VALUE_SIZE,
};

pub const KEY_OPEN_AT_LOGIN: &str = "open_at_login";
pub const KEY_WEB_SUGGESTIONS: &str = "web_suggestions";
pub const KEY_RETENTION_SECS: &str = "sessionRetentionSeconds";

/// Parses a persisted boolean flag (`"1"`/`"true"` or `"0"`/`"false"`, case-insensitive).
pub fn parse_bool_flag(s: &str) -> Option<bool> {
    let trimmed = s.trim();
    if trimmed == "1" || trimmed.eq_ignore_ascii_case("true") {
        Some(true)
    } else if trimmed == "0" || trimmed.eq_ignore_ascii_case("false") {
        Some(false)
    } else {
        None
    }
}

/// Returns whether launch should automatically register the app as a login item.
///
/// Only fires when no preference is stored yet, login item status is `Off`, and
/// `bundle_path` is an installed `.app` directly inside `/Applications/` (not translocated
/// and with no extra path components after `.app`).
pub fn maybe_auto_register_login_item(
    bundle_path: Option<&Path>,
    stored_choice: Option<bool>,
    status: LoginItem,
) -> bool {
    if stored_choice.is_some() || status != LoginItem::Off {
        return false;
    }
    let Some(s) = bundle_path.and_then(Path::to_str) else {
        return false;
    };
    if s.contains("AppTranslocation") {
        return false;
    }
    let Some(rest) = s.strip_prefix("/Applications/") else {
        return false;
    };
    rest.len() > ".app".len() && rest.ends_with(".app") && !rest.contains('/')
}

/// Centers a `w × h` frame inside `screen`, clamping the origin when `screen` is smaller.
pub fn centred_frame(screen: Rect, w: f32, h: f32) -> Rect {
    Rect::new(
        screen.x + (screen.w - w).max(0.0) * 0.5,
        screen.y + (screen.h - h).max(0.0) * 0.5,
        w,
        h,
    )
}

/// Persistence backend for settings values (`NSUserDefaults` in production, flat file in tests).
#[derive(Clone, Debug)]
pub enum SettingsBackend {
    Defaults,
    TempFile(PathBuf),
}

impl SettingsBackend {
    pub fn get(&self, key: &str) -> Option<String> {
        match self {
            SettingsBackend::Defaults => mac::defaults_get_string(key),
            SettingsBackend::TempFile(path) => {
                let content = fs::read_to_string(path).ok()?;
                content
                    .lines()
                    .rev()
                    .filter_map(|line| line.split_once('='))
                    .find(|(k, _)| *k == key)
                    .map(|(_, v)| v.to_owned())
            }
        }
    }

    pub fn set(&self, key: &str, val: &str) {
        match self {
            SettingsBackend::Defaults => mac::defaults_set_string(key, val),
            SettingsBackend::TempFile(path) => {
                let clean_key = key.replace(['=', '\r', '\n'], "");
                let clean_val = val.replace(['\r', '\n'], "");
                let mut lines: Vec<String> = fs::read_to_string(path)
                    .ok()
                    .map(|content| {
                        content
                            .lines()
                            .filter(|line| line.split_once('=').is_none_or(|(k, _)| k != clean_key))
                            .map(str::to_owned)
                            .collect()
                    })
                    .unwrap_or_default();
                lines.push(format!("{clean_key}={clean_val}"));
                if let Some(parent) = path.parent()
                    && !parent.as_os_str().is_empty()
                {
                    let _ = fs::create_dir_all(parent);
                }
                let mut out = lines.join("\n");
                out.push('\n');
                let _ = fs::write(path, out);
            }
        }
    }
}

type BoolCallback = Rc<dyn Fn(bool, &mut Cx)>;
type CloseCallback = Rc<dyn Fn(&mut Cx)>;

/// Coffee view for the Nanospot Settings window.
pub struct SettingsView {
    pub backend: SettingsBackend,
    pub web_suggestions: bool,
    pub open_at_login: LoginItem,
    dark_override: Option<bool>,
    on_web_suggestions: Option<BoolCallback>,
    on_close: Option<CloseCallback>,
}

impl SettingsView {
    pub fn new(backend: SettingsBackend) -> Self {
        let web_suggestions = backend
            .get(KEY_WEB_SUGGESTIONS)
            .as_deref()
            .and_then(parse_bool_flag)
            .unwrap_or(true);
        Self {
            backend,
            web_suggestions,
            open_at_login: LoginItem::Unavailable,
            dark_override: None,
            on_web_suggestions: None,
            on_close: None,
        }
    }

    pub fn with_dark_override(mut self, dark: Option<bool>) -> Self {
        self.dark_override = dark;
        self
    }

    pub fn with_web_suggestions_cb(mut self, cb: impl Fn(bool, &mut Cx) + 'static) -> Self {
        self.on_web_suggestions = Some(Rc::new(cb));
        self
    }

    pub fn with_on_close(mut self, cb: impl Fn(&mut Cx) + 'static) -> Self {
        self.on_close = Some(Rc::new(cb));
        self
    }

    pub fn refresh_login_item(&mut self, cx: &Cx) {
        self.open_at_login = cx.login_item();
    }

    pub fn toggle_web_suggestions(&mut self, on: bool, cx: &mut Cx) {
        self.web_suggestions = on;
        self.backend
            .set(KEY_WEB_SUGGESTIONS, if on { "1" } else { "0" });
        if let Some(cb) = self.on_web_suggestions.clone() {
            cb(on, cx);
        }
    }

    pub fn toggle_open_at_login(&mut self, on: bool, cx: &mut Cx) {
        match cx.set_login_item(on) {
            Ok(status) => {
                self.open_at_login = status;
                if status != LoginItem::Unavailable {
                    let wanted = matches!(status, LoginItem::On | LoginItem::NeedsApproval);
                    self.backend
                        .set(KEY_OPEN_AT_LOGIN, if wanted { "1" } else { "0" });
                }
            }
            Err(_) => {
                self.open_at_login = cx.login_item();
            }
        }
    }

    fn close(&mut self, cx: &mut Cx) {
        if let Some(cb) = self.on_close.clone() {
            cb(cx);
        } else {
            cx.close_window(cx.this_window());
        }
    }
}

impl View for SettingsView {
    fn render(&mut self, cx: &mut Cx) -> coffee::Node {
        let dark = self.dark_override.unwrap_or_else(|| cx.is_dark());
        let palette = Palette::for_mode(dark);

        let mut login_row = row()
            .w_full()
            .h(SETTINGS_ROW_H)
            .px(SPACE_EDGE)
            .gap(SPACE_GAP)
            .items_center()
            .child(
                text("Open at login")
                    .size(VALUE_SIZE)
                    .weight(500.0)
                    .color(palette.text),
            )
            .child(spacer());

        match self.open_at_login {
            LoginItem::Unavailable => {}
            LoginItem::NeedsApproval => {
                login_row = login_row
                    .child(
                        native::button("Open Login Items")
                            .key("open-login-items")
                            .on_change(|_: &mut Self, e, _| {
                                if e.value != 0.0 {
                                    mac::open_login_items_settings();
                                }
                            }),
                    )
                    .child(
                        native::switch(true)
                            .key("open-at-login")
                            .label("Open at login")
                            .on_change(|this: &mut Self, e, cx| {
                                this.toggle_open_at_login(e.value != 0.0, cx);
                            }),
                    );
            }
            LoginItem::Off | LoginItem::On => {
                login_row = login_row.child(
                    native::switch(self.open_at_login == LoginItem::On)
                        .key("open-at-login")
                        .label("Open at login")
                        .on_change(|this: &mut Self, e, cx| {
                            this.toggle_open_at_login(e.value != 0.0, cx);
                        }),
                );
            }
        }

        let suggestions_row = row()
            .w_full()
            .h(SETTINGS_ROW_H)
            .px(SPACE_EDGE)
            .gap(SPACE_GAP)
            .items_center()
            .child(
                text("Web suggestions")
                    .size(VALUE_SIZE)
                    .weight(500.0)
                    .color(palette.text),
            )
            .child(spacer())
            .child(
                native::switch(self.web_suggestions)
                    .key("web-suggestions")
                    .label("Web suggestions")
                    .on_change(|this: &mut Self, e, cx| {
                        this.toggle_web_suggestions(e.value != 0.0, cx);
                    }),
            );

        let group = col()
            .w_full()
            .rounded(SETTINGS_GROUP_RADIUS)
            .bg(palette.inspector_fill)
            .border(HAIRLINE, palette.outline)
            .clip()
            .child(login_row)
            .child(row().w_full().h(HAIRLINE).bg(palette.divider))
            .child(suggestions_row);

        let footer = row().w_full().grow().items_center().justify_center().child(
            text("Made with Coffee")
                .size(MICRO_SIZE)
                .color(palette.tertiary),
        );

        col()
            .size_full()
            .bg(palette.background)
            .pt(SPACE_BAR)
            .px(SPACE_BAR)
            .child(group)
            .child(footer)
            .on_key("escape", |this: &mut Self, _, cx| this.close(cx))
            .on_key("cmd-w", |this: &mut Self, _, cx| this.close(cx))
    }
}

/// Opens the non-resizable Settings window at `frame`.
pub fn open_settings_window(cx: &mut Cx, view: Entity<SettingsView>, frame: Rect) -> WindowId {
    cx.window(
        Window::new("Nanospot Settings")
            .size(SETTINGS_W, SETTINGS_H)
            .position(frame.x, frame.y)
            .resizable(false)
            .minimizable(false)
            .own_key("escape")
            .own_key("cmd-w"),
        view,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_bool_flag_accepts_expected_values_and_rejects_others() {
        assert_eq!(parse_bool_flag("1"), Some(true));
        assert_eq!(parse_bool_flag("true"), Some(true));
        assert_eq!(parse_bool_flag("TRUE"), Some(true));
        assert_eq!(parse_bool_flag(" True\n"), Some(true));
        assert_eq!(parse_bool_flag("0"), Some(false));
        assert_eq!(parse_bool_flag("false"), Some(false));
        assert_eq!(parse_bool_flag("False"), Some(false));
        assert_eq!(parse_bool_flag(" 0 "), Some(false));
        assert_eq!(parse_bool_flag(""), None);
        assert_eq!(parse_bool_flag("maybe"), None);
        assert_eq!(parse_bool_flag("2"), None);
    }

    #[test]
    fn maybe_auto_register_login_item_enforces_bundle_and_status_policy() {
        let installed = Some(Path::new("/Applications/Nanospot.app"));
        assert!(maybe_auto_register_login_item(
            installed,
            None,
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            installed,
            Some(false),
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            installed,
            Some(true),
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            installed,
            None,
            LoginItem::On
        ));
        assert!(!maybe_auto_register_login_item(
            installed,
            None,
            LoginItem::NeedsApproval
        ));
        assert!(!maybe_auto_register_login_item(
            installed,
            None,
            LoginItem::Unavailable
        ));
        assert!(!maybe_auto_register_login_item(None, None, LoginItem::Off));
        assert!(!maybe_auto_register_login_item(
            Some(Path::new("/Users/me/floodlight/app/zig-out/Nanospot.app")),
            None,
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            Some(Path::new(
                "/Applications/Nanospot.app/Contents/MacOS/nanospot"
            )),
            None,
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            Some(Path::new("/Applications/Nanospot.app/")),
            None,
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            Some(Path::new("/Applications/Outer.app/Inner.app")),
            None,
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            Some(Path::new("/Applications/.app")),
            None,
            LoginItem::Off
        ));
        assert!(!maybe_auto_register_login_item(
            Some(Path::new(
                "/private/var/folders/x/AppTranslocation/y/d/Nanospot.app"
            )),
            None,
            LoginItem::Off
        ));
    }

    #[test]
    fn centred_frame_centers_and_clamps_on_small_or_secondary_screens() {
        let ipad = Rect::new(-1314.0, 95.0, 1314.0, 985.0);
        let centered = centred_frame(ipad, 460.0, 330.0);
        assert_eq!(centered, Rect::new(-887.0, 422.5, 460.0, 330.0));

        let narrow = Rect::new(-400.0, 0.0, 400.0, 900.0);
        let clamped_x = centred_frame(narrow, 460.0, 330.0);
        assert_eq!(clamped_x.x, -400.0);

        let short = Rect::new(0.0, 25.0, 800.0, 100.0);
        let clamped_y = centred_frame(short, 360.0, 129.0);
        assert_eq!(clamped_y.y, 25.0);
    }

    #[test]
    fn tempfile_backend_round_trips_and_overwrites_keys() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("nested").join("settings.kv");
        let backend = SettingsBackend::TempFile(path.clone());

        assert_eq!(backend.get(KEY_WEB_SUGGESTIONS), None);
        assert!(SettingsView::new(backend.clone()).web_suggestions);

        backend.set(KEY_WEB_SUGGESTIONS, "0");
        backend.set(KEY_OPEN_AT_LOGIN, "1");
        backend.set(KEY_RETENTION_SECS, "604800\n");

        assert_eq!(backend.get(KEY_WEB_SUGGESTIONS).as_deref(), Some("0"));
        assert_eq!(backend.get(KEY_OPEN_AT_LOGIN).as_deref(), Some("1"));
        assert_eq!(backend.get(KEY_RETENTION_SECS).as_deref(), Some("604800"));
        assert!(!SettingsView::new(backend.clone()).web_suggestions);

        backend.set(KEY_WEB_SUGGESTIONS, "1");
        assert_eq!(backend.get(KEY_WEB_SUGGESTIONS).as_deref(), Some("1"));
        assert!(SettingsView::new(backend).web_suggestions);

        let raw = fs::read_to_string(path).expect("read settings file");
        assert_eq!(
            raw.lines()
                .filter(|line| line.starts_with("web_suggestions="))
                .count(),
            1
        );
    }
}
