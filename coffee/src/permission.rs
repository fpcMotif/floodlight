//! Full Disk Access guidance flow: state machine, panel geometry, and Coffee view.

use std::path::PathBuf;
use std::rc::Rc;

use coffee::{
    Cx, Entity, Rect, View, Window, WindowId, button, col, native, row, spacer, stack, symbol, text,
};

use crate::mac;
use crate::theme::{
    BODY_SIZE, CHIP_SIZE, EMPTY_STATE_SIZE, FDA_CARD_H, FDA_CARD_RADIUS, FDA_H, FDA_RADIUS, FDA_W,
    HAIRLINE, INSPECTOR_ROW_SIZE, KEY_CHIP_SIZE_TEXT, MICRO_SIZE, Palette, SPACE_EDGE, SPACE_GAP,
    SPACE_PAD, SPACE_SNUG, SPACE_TIGHT,
};

pub const POLL_MS: u64 = 500;
pub const SLOW_POLL_MS: u64 = 5000;
pub const FAST_POLLS: u32 = 120;
pub const GRANTED_LINGER_MS: u64 = 1500;

const CLOSE_HIT_SIZE: f32 = 24.0;
const APP_SYMBOL_SIZE: f32 = 18.0;
const CHECK_SIZE: f32 = 24.0;
const MOVE_THRESHOLD: f32 = 4.0;
const SETTINGS_OVERLAP: f32 = 20.0;
const PARENT_OVERLAP: f32 = 16.0;
const SCREEN_BOTTOM_OFFSET: f32 = 80.0;
const SCREEN_MARGIN_X: f32 = 12.0;
const SCREEN_MARGIN_Y: f32 = 8.0;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum GrantPhase {
    #[default]
    Idle,
    Guiding,
    Granted,
    Dismissed,
}

/// Windowless state machine for the Full Disk Access grant flow.
#[derive(Clone, Debug, Default)]
pub struct GrantState {
    pub phase: GrantPhase,
    pub polls: u32,
    pub rebuild_index: bool,
    pub should_open_settings: bool,
    pub should_show: bool,
    pub should_hide: bool,
    pub anchor: Option<Rect>,
    pub close_requested: bool,
    visible: bool,
    lingering: bool,
}

impl GrantState {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn begin(&mut self, granted: bool) {
        if self.phase == GrantPhase::Granted {
            return;
        }
        if granted {
            self.enter_granted();
            return;
        }
        self.close_requested = false;
        if self.phase != GrantPhase::Guiding {
            self.polls = 0;
            self.phase = GrantPhase::Guiding;
            self.should_open_settings = true;
        }
        self.visible = true;
        self.should_show = true;
        self.should_hide = false;
    }

    pub fn request_close(&mut self) {
        self.close_requested = true;
    }

    pub fn poll(
        &mut self,
        granted: bool,
        settings: Option<Rect>,
        parent: Option<Rect>,
        screen: Rect,
    ) {
        if self.close_requested {
            self.dismiss();
            if granted && self.phase == GrantPhase::Dismissed {
                self.phase = GrantPhase::Granted;
                self.rebuild_index = true;
            }
            return;
        }
        match self.phase {
            GrantPhase::Idle | GrantPhase::Granted => return,
            GrantPhase::Dismissed => {
                if granted {
                    self.phase = GrantPhase::Granted;
                    self.rebuild_index = true;
                }
                return;
            }
            GrantPhase::Guiding => {}
        }
        self.polls = self.polls.saturating_add(1);
        if granted {
            self.enter_granted();
            return;
        }
        let next = anchor_frame(settings, parent, screen);
        if !self.visible {
            self.visible = true;
            self.anchor = Some(next);
            self.should_show = true;
        } else if should_move(self.anchor, next) {
            self.anchor = Some(next);
            self.should_show = true;
        }
    }

    pub fn dismiss(&mut self) {
        self.close_requested = false;
        match self.phase {
            GrantPhase::Guiding => {
                self.phase = GrantPhase::Dismissed;
                self.hide_panel();
            }
            GrantPhase::Granted => {
                if self.visible {
                    self.hide_panel();
                }
            }
            GrantPhase::Idle | GrantPhase::Dismissed => {}
        }
    }

    pub fn linger_timed_out(&mut self) {
        self.lingering = false;
        if self.phase == GrantPhase::Granted && self.visible {
            self.hide_panel();
        }
    }

    pub fn poll_interval_ms(&self) -> Option<u64> {
        match self.phase {
            GrantPhase::Idle | GrantPhase::Granted => None,
            GrantPhase::Dismissed => Some(SLOW_POLL_MS),
            GrantPhase::Guiding => Some(if self.polls >= FAST_POLLS {
                SLOW_POLL_MS
            } else {
                POLL_MS
            }),
        }
    }

    pub fn take_rebuild_index(&mut self) -> bool {
        std::mem::take(&mut self.rebuild_index)
    }

    pub fn take_open_settings(&mut self) -> bool {
        std::mem::take(&mut self.should_open_settings)
    }

    pub fn take_show(&mut self) -> bool {
        std::mem::take(&mut self.should_show)
    }

    pub fn take_hide(&mut self) -> bool {
        std::mem::take(&mut self.should_hide)
    }

    fn enter_granted(&mut self) {
        self.phase = GrantPhase::Granted;
        self.close_requested = false;
        self.anchor = None;
        self.rebuild_index = true;
        if self.visible {
            self.should_show = true;
            self.lingering = true;
        }
    }

    fn hide_panel(&mut self) {
        self.visible = false;
        self.anchor = None;
        self.should_show = false;
        self.should_hide = true;
    }
}

/// Computes the guidance panel frame in top-left screen coordinates.
///
/// Anchors under System Settings when present, else under the parent panel,
/// else near the bottom center of `screen`, always clamped inside `screen`.
pub fn anchor_frame(settings: Option<Rect>, parent: Option<Rect>, screen: Rect) -> Rect {
    let (x, y) = if let Some(target) = settings {
        (
            target.x + target.w * 0.5 - FDA_W * 0.5,
            target.y + target.h - SETTINGS_OVERLAP,
        )
    } else if let Some(p) = parent {
        (p.x + p.w * 0.5 - FDA_W * 0.5, p.y + p.h - PARENT_OVERLAP)
    } else {
        (
            screen.x + screen.w * 0.5 - FDA_W * 0.5,
            screen.y + screen.h - FDA_H - SCREEN_BOTTOM_OFFSET,
        )
    };
    let min_x = screen.x + SCREEN_MARGIN_X;
    let max_x = (screen.x + screen.w - FDA_W - SCREEN_MARGIN_X).max(min_x);
    let min_y = screen.y + SCREEN_MARGIN_Y;
    let max_y = (screen.y + screen.h - FDA_H - SCREEN_MARGIN_Y).max(min_y);
    Rect::new(x.clamp(min_x, max_x), y.clamp(min_y, max_y), FDA_W, FDA_H)
}

/// Returns whether moving from `current` to `next` exceeds the jitter hysteresis threshold.
pub fn should_move(current: Option<Rect>, next: Rect) -> bool {
    match current {
        None => true,
        Some(cur) => {
            (next.x - cur.x).abs() > MOVE_THRESHOLD || (next.y - cur.y).abs() > MOVE_THRESHOLD
        }
    }
}

type CloseCallback = Rc<dyn Fn(&mut Cx)>;

/// Coffee view for the floating Full Disk Access guidance panel.
pub struct PermissionView {
    pub state: GrantState,
    bundle_path: Option<PathBuf>,
    dark_override: Option<bool>,
    use_native_drag: bool,
    on_close: Option<CloseCallback>,
}

impl PermissionView {
    pub fn new(bundle_path: Option<PathBuf>) -> Self {
        Self {
            state: GrantState::new(),
            bundle_path,
            dark_override: None,
            use_native_drag: true,
            on_close: None,
        }
    }

    pub fn with_state(mut self, state: GrantState) -> Self {
        self.state = state;
        self
    }

    pub fn with_dark_override(mut self, dark: Option<bool>) -> Self {
        self.dark_override = dark;
        self
    }

    pub fn with_native_drag(mut self, use_native_drag: bool) -> Self {
        self.use_native_drag = use_native_drag;
        self
    }

    pub fn with_on_close(mut self, cb: impl Fn(&mut Cx) + 'static) -> Self {
        self.on_close = Some(Rc::new(cb));
        self
    }

    pub fn set_granted(&mut self, granted: bool) {
        if granted {
            if self.state.phase != GrantPhase::Granted {
                self.state.enter_granted();
            }
        } else if self.state.phase == GrantPhase::Granted {
            self.state.phase = GrantPhase::Guiding;
            self.state.lingering = false;
        }
    }
}

impl View for PermissionView {
    fn render(&mut self, cx: &mut Cx) -> coffee::Node {
        let dark = self.dark_override.unwrap_or_else(|| cx.is_dark());
        let palette = Palette::for_mode(dark);

        let mut content = col()
            .size_full()
            .px(SPACE_EDGE)
            .py(SPACE_GAP)
            .gap(SPACE_PAD)
            .rounded(FDA_RADIUS)
            .border(HAIRLINE, palette.outline);

        match self.state.phase {
            GrantPhase::Guiding => {
                let header = row()
                    .w_full()
                    .gap(SPACE_SNUG)
                    .items_center()
                    .child(
                        symbol("arrow.up")
                            .size(CHIP_SIZE)
                            .weight(600.0)
                            .color(palette.blue),
                    )
                    .child(
                        text("Drag Nanospot into the Full Disk Access list")
                            .size(BODY_SIZE)
                            .weight(500.0)
                            .color(palette.text)
                            .truncate()
                            .key("fda-title"),
                    )
                    .child(spacer())
                    .child(
                        button(
                            symbol("xmark")
                                .size(MICRO_SIZE)
                                .weight(700.0)
                                .color(palette.secondary),
                        )
                        .key("fda-close")
                        .label("Close")
                        .w(CLOSE_HIT_SIZE)
                        .h(CLOSE_HIT_SIZE)
                        .p(0.0)
                        .rounded_full()
                        .hover(|n| n.bg(palette.muted.alpha(0.10)))
                        .active(|n| n.bg(palette.muted.alpha(0.18)))
                        .on_click(|this: &mut Self, _, cx| {
                            this.state.request_close();
                            if let Some(cb) = this.on_close.clone() {
                                cb(cx);
                            }
                        }),
                    );

                let card_visual = row()
                    .w_full()
                    .h(FDA_CARD_H)
                    .px(SPACE_GAP)
                    .gap(SPACE_PAD)
                    .items_center()
                    .rounded(FDA_CARD_RADIUS)
                    .bg(palette.card_fill)
                    .child(symbol("app.fill").size(APP_SYMBOL_SIZE).color(palette.blue))
                    .child(
                        text("Nanospot")
                            .size(INSPECTOR_ROW_SIZE)
                            .weight(500.0)
                            .color(palette.text),
                    )
                    .child(spacer())
                    .child(
                        symbol("line.3.horizontal")
                            .size(KEY_CHIP_SIZE_TEXT)
                            .color(palette.tertiary),
                    );

                let mut card = stack()
                    .w_full()
                    .h(FDA_CARD_H)
                    .key("drag-card")
                    .child(card_visual);
                if cfg!(target_os = "macos")
                    && self.use_native_drag
                    && !cx.is_headless()
                    && let Some(bp) = self.bundle_path.as_deref()
                {
                    // SAFETY: `mac::create_file_drag_view` returns a retained (+1) `NSView`
                    // subclass on macOS; `native::keyed` adopts ownership for this key.
                    let drag_view = unsafe {
                        native::view(native::keyed("fda-drag-nsview", || {
                            mac::create_file_drag_view(bp)
                        }))
                    }
                    .size_full();
                    card = card.child(drag_view);
                }

                let hint = text("Or click + in System Settings and choose Nanospot")
                    .size(KEY_CHIP_SIZE_TEXT)
                    .color(palette.secondary)
                    .key("fda-hint");

                content = content.child(header).child(card).child(hint);
            }
            GrantPhase::Granted => {
                let granted = row()
                    .size_full()
                    .px(SPACE_PAD)
                    .gap(SPACE_GAP)
                    .items_center()
                    .child(
                        symbol("checkmark.circle.fill")
                            .size(CHECK_SIZE)
                            .color(palette.green),
                    )
                    .child(
                        col()
                            .gap(SPACE_TIGHT)
                            .child(
                                text("Full Disk Access Granted")
                                    .size(EMPTY_STATE_SIZE)
                                    .weight(600.0)
                                    .color(palette.text)
                                    .key("fda-granted"),
                            )
                            .child(
                                text("You\u{2019}re ready to search everywhere.")
                                    .size(CHIP_SIZE)
                                    .color(palette.secondary),
                            ),
                    );
                content = content.child(granted);
            }
            GrantPhase::Idle | GrantPhase::Dismissed => {}
        }

        stack()
            .size_full()
            .child(native::glass(FDA_RADIUS).size_full().below())
            .child(content)
    }
}

/// Opens the floating borderless transparent guidance panel window at `frame`.
pub fn open_permission_window(cx: &mut Cx, view: Entity<PermissionView>, frame: Rect) -> WindowId {
    let id = cx.window(
        Window::new("Full Disk Access")
            .size(FDA_W, FDA_H)
            .position(frame.x, frame.y)
            .resizable(false)
            .minimizable(false)
            .panel()
            .floating()
            .borderless()
            .transparent()
            .activate(false),
        view,
    );
    mac::configure_panel_window(
        cx.ns_window(id),
        mac::LEVEL_FLOATING,
        f64::from(FDA_RADIUS),
        false,
    );
    id
}

#[cfg(test)]
mod tests {
    use super::*;

    const SCREEN: Rect = Rect::new(0.0, 0.0, 1440.0, 900.0);

    #[test]
    fn begin_opens_settings_once_and_reshows_without_reopening() {
        let mut s = GrantState::new();
        assert_eq!(s.phase, GrantPhase::Idle);
        assert_eq!(s.poll_interval_ms(), None);

        s.begin(false);
        assert_eq!(s.phase, GrantPhase::Guiding);
        assert!(s.take_open_settings());
        assert!(s.take_show());
        assert!(!s.take_hide());
        assert!(!s.take_rebuild_index());
        assert_eq!(s.poll_interval_ms(), Some(POLL_MS));

        s.begin(false);
        assert!(!s.take_open_settings());
        assert!(s.take_show());
        assert_eq!(s.poll_interval_ms(), Some(POLL_MS));
    }

    #[test]
    fn begin_when_already_granted_skips_settings_and_rebuilds_once() {
        let mut s = GrantState::new();
        s.begin(true);
        assert_eq!(s.phase, GrantPhase::Granted);
        assert!(s.take_rebuild_index());
        assert!(!s.take_open_settings());
        assert!(!s.take_show());
        assert_eq!(s.poll_interval_ms(), None);

        s.begin(true);
        assert!(!s.take_rebuild_index());
    }

    #[test]
    fn finding_5_close_requested_takes_priority_over_poll() {
        let mut s = GrantState::new();
        s.begin(false);
        assert!(s.take_open_settings());
        assert!(s.take_show());

        s.request_close();
        s.poll(
            false,
            Some(Rect::new(400.0, 120.0, 640.0, 480.0)),
            None,
            SCREEN,
        );
        assert_eq!(s.phase, GrantPhase::Dismissed);
        assert!(!s.close_requested);
        assert!(s.take_hide());
        assert!(!s.take_show());
        assert!(!s.take_rebuild_index());
        assert_eq!(s.poll_interval_ms(), Some(SLOW_POLL_MS));

        // Close requested while grant arrives simultaneously: still hides, rebuilds once, stops polling.
        let mut s2 = GrantState::new();
        s2.begin(false);
        let _ = s2.take_show();
        s2.request_close();
        s2.poll(true, None, None, SCREEN);
        assert_eq!(s2.phase, GrantPhase::Granted);
        assert!(s2.take_hide());
        assert!(!s2.take_show());
        assert!(s2.take_rebuild_index());
        assert_eq!(s2.poll_interval_ms(), None);
    }

    #[test]
    fn finding_8_dismissed_polls_silently_at_slow_interval_and_rebuilds_once_on_grant() {
        let mut s = GrantState::new();
        s.begin(false);
        let _ = s.take_open_settings();
        let _ = s.take_show();

        let initial_settings = Rect::new(400.0, 120.0, 640.0, 480.0);
        s.poll(false, Some(initial_settings), None, SCREEN);
        assert!(s.take_show());
        assert!(s.anchor.is_some());

        s.dismiss();
        assert_eq!(s.phase, GrantPhase::Dismissed);
        assert!(s.take_hide());
        assert!(s.anchor.is_none());
        assert_eq!(s.poll_interval_ms(), Some(SLOW_POLL_MS));

        let moved_settings = Rect::new(600.0, 200.0, 640.0, 480.0);
        let polls_before = s.polls;
        s.poll(false, Some(moved_settings), None, SCREEN);
        assert_eq!(s.phase, GrantPhase::Dismissed);
        assert_eq!(s.polls, polls_before);
        assert!(s.anchor.is_none());
        assert!(!s.take_show());
        assert!(!s.take_hide());
        assert!(!s.take_rebuild_index());
        assert_eq!(s.poll_interval_ms(), Some(SLOW_POLL_MS));

        s.poll(true, Some(moved_settings), None, SCREEN);
        assert_eq!(s.phase, GrantPhase::Granted);
        assert!(s.take_rebuild_index());
        assert!(!s.take_show());
        assert!(!s.take_hide());
        assert_eq!(s.poll_interval_ms(), None);

        s.poll(true, Some(moved_settings), None, SCREEN);
        assert!(!s.take_rebuild_index());
    }

    #[test]
    fn poll_slows_after_fast_polls_and_resets_on_begin() {
        let mut s = GrantState::new();
        s.begin(false);
        assert_eq!(s.poll_interval_ms(), Some(POLL_MS));
        for _ in 0..(FAST_POLLS - 1) {
            s.poll(false, None, None, SCREEN);
            assert_eq!(s.poll_interval_ms(), Some(POLL_MS));
        }
        s.poll(false, None, None, SCREEN);
        assert_eq!(s.poll_interval_ms(), Some(SLOW_POLL_MS));

        s.dismiss();
        s.begin(false);
        assert_eq!(s.polls, 0);
        assert_eq!(s.poll_interval_ms(), Some(POLL_MS));
    }

    #[test]
    fn poll_tracks_moves_past_hysteresis_then_lingers_on_grant() {
        let mut s = GrantState::new();
        s.begin(false);
        let _ = s.take_show();

        let mut settings = Rect::new(400.0, 120.0, 640.0, 480.0);
        s.poll(false, Some(settings), None, SCREEN);
        assert!(s.take_show());
        assert_eq!(s.anchor, Some(Rect::new(530.0, 580.0, FDA_W, FDA_H)));

        settings.x += 3.0;
        s.poll(false, Some(settings), None, SCREEN);
        assert!(!s.take_show());

        settings.x += 10.0;
        s.poll(false, Some(settings), None, SCREEN);
        assert!(s.take_show());
        assert_eq!(s.anchor, Some(Rect::new(543.0, 580.0, FDA_W, FDA_H)));

        s.poll(true, Some(settings), None, SCREEN);
        assert_eq!(s.phase, GrantPhase::Granted);
        assert!(s.take_rebuild_index());
        assert!(s.take_show());
        assert!(!s.take_hide());
        assert!(s.anchor.is_none());
        assert_eq!(s.poll_interval_ms(), None);

        s.linger_timed_out();
        assert_eq!(s.phase, GrantPhase::Granted);
        assert!(s.take_hide());

        s.linger_timed_out();
        assert!(!s.take_hide());
    }

    #[test]
    fn anchor_frame_and_should_move_top_left_coords() {
        let under_settings =
            anchor_frame(Some(Rect::new(400.0, 120.0, 640.0, 480.0)), None, SCREEN);
        assert_eq!(under_settings, Rect::new(530.0, 580.0, FDA_W, FDA_H));

        let under_parent = anchor_frame(None, Some(Rect::new(200.0, 300.0, 600.0, 400.0)), SCREEN);
        assert_eq!(under_parent, Rect::new(310.0, 684.0, FDA_W, FDA_H));

        let alone = anchor_frame(None, None, SCREEN);
        assert_eq!(alone, Rect::new(530.0, 710.0, FDA_W, FDA_H));

        let low = anchor_frame(Some(Rect::new(400.0, 400.0, 640.0, 480.0)), None, SCREEN);
        assert_eq!(low.y, SCREEN.h - FDA_H - SCREEN_MARGIN_Y);
        assert_eq!(low.x, 530.0);

        let right = anchor_frame(Some(Rect::new(1200.0, 100.0, 400.0, 400.0)), None, SCREEN);
        assert!(right.x + right.w <= SCREEN.w - SCREEN_MARGIN_X);

        let left = anchor_frame(Some(Rect::new(-100.0, 100.0, 400.0, 400.0)), None, SCREEN);
        assert!(left.x >= SCREEN_MARGIN_X);

        let base = Rect::new(100.0, 200.0, FDA_W, FDA_H);
        assert!(should_move(None, base));
        assert!(!should_move(
            Some(base),
            Rect::new(104.0, 204.0, FDA_W, FDA_H)
        ));
        assert!(should_move(
            Some(base),
            Rect::new(104.1, 200.0, FDA_W, FDA_H)
        ));
        assert!(should_move(
            Some(base),
            Rect::new(100.0, 195.9, FDA_W, FDA_H)
        ));
    }
}
