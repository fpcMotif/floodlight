use coffee::Rect;

pub const DEFAULT_RETENTION_SECS: f64 = 300.0;
pub const ENTRANCE_TIMEOUT_MS: u64 = 250;
pub const ENTRANCE_ALPHA: f64 = 0.01;
pub const SEARCH_FIELD_CENTRE: f32 = 0.68;

const SEARCH_FIELD_HALF_H: f32 = 30.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Hidden,
    Entering,
    Shown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Search,
    Board,
}

#[derive(Clone, Debug, PartialEq)]
pub struct RetainedSearch {
    pub query: String,
    pub selected_path: Option<String>,
    pub filter_index: usize,
    pub hidden_at: f64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct RetainedBoard {
    pub query: String,
    pub filter_index: usize,
    pub selected_id: Option<i64>,
    pub hidden_at: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PresenceOp {
    None,
    ShowUnseen,
    ShowSeen,
    OrderFront,
    Hide,
}

pub struct Presence {
    pub phase: Phase,
    pub entrances: u32,
    pub timers_fired: u32,
    pub retention_seconds: f64,
    pub retained_search: Option<RetainedSearch>,
    pub retained_board: Option<RetainedBoard>,
}

impl Default for Presence {
    fn default() -> Presence {
        Presence {
            phase: Phase::Hidden,
            entrances: 0,
            timers_fired: 0,
            retention_seconds: DEFAULT_RETENTION_SECS,
            retained_search: None,
            retained_board: None,
        }
    }
}

impl Presence {
    pub fn new() -> Presence {
        Presence::default()
    }

    /// Search hotkey: hides only a focused panel that already shows Search.
    pub fn hotkey_search(
        &mut self,
        focused: bool,
        on_board: bool,
        valid_frame: bool,
    ) -> (PresenceOp, bool, Mode) {
        if self.phase != Phase::Hidden && focused && !on_board {
            self.hide();
            return (PresenceOp::Hide, false, Mode::Search);
        }
        self.show(valid_frame, Mode::Search)
    }

    /// Board hotkey: hides only a focused panel that already shows Board.
    pub fn hotkey_board(
        &mut self,
        focused: bool,
        on_board: bool,
        valid_frame: bool,
    ) -> (PresenceOp, bool, Mode) {
        if self.phase != Phase::Hidden && focused && on_board {
            self.hide();
            return (PresenceOp::Hide, false, Mode::Board);
        }
        self.show(valid_frame, Mode::Board)
    }

    /// Dismisses on focus loss unless Quick Look is open over the board.
    pub fn focus_lost(&mut self, quick_look_open: bool) -> bool {
        if self.phase != Phase::Hidden && !quick_look_open {
            self.hide();
            return true;
        }
        false
    }

    /// Reveals an entering window once a frame is actually presented.
    pub fn frame_presented(&mut self, presented: bool) -> bool {
        if self.phase != Phase::Entering || !presented {
            return false;
        }
        self.phase = Phase::Shown;
        true
    }

    /// Fallback reveal if the entrance timeout fires before a frame presents.
    /// Overlapping entrances share one delay on the main queue, so only the
    /// timeout matching the latest entrance reveals.
    pub fn entrance_timed_out(&mut self) -> bool {
        self.timers_fired = self.timers_fired.saturating_add(1);
        debug_assert!(self.timers_fired <= self.entrances);
        if self.phase == Phase::Entering && self.timers_fired == self.entrances {
            self.phase = Phase::Shown;
            return true;
        }
        false
    }

    pub fn hide(&mut self) {
        self.phase = Phase::Hidden;
    }

    pub fn is_hidden(&self) -> bool {
        self.phase == Phase::Hidden
    }

    pub fn wants_presented_frame(&self) -> bool {
        self.phase == Phase::Entering
    }

    pub fn save_search(
        &mut self,
        query: &str,
        selected_path: Option<String>,
        filter_index: usize,
        now: f64,
    ) {
        if self.retention_seconds <= 0.0 || query.is_empty() {
            self.forget_search();
            return;
        }
        self.retained_search = Some(RetainedSearch {
            query: query.to_owned(),
            selected_path,
            filter_index,
            hidden_at: now,
        });
    }

    pub fn save_board(
        &mut self,
        query: &str,
        filter_index: usize,
        selected_id: Option<i64>,
        now: f64,
    ) {
        if self.retention_seconds <= 0.0
            || (query.is_empty() && filter_index == 0 && selected_id.is_none())
        {
            self.forget_board();
            return;
        }
        self.retained_board = Some(RetainedBoard {
            query: query.to_owned(),
            filter_index,
            selected_id,
            hidden_at: now,
        });
    }

    pub fn expire_if_due(&mut self, now: f64) -> (bool, bool) {
        let search_expired = self.retained_search.as_ref().is_some_and(|saved| {
            self.retention_seconds <= 0.0 || now - saved.hidden_at >= self.retention_seconds
        });
        if search_expired {
            self.retained_search = None;
        }
        let board_expired = self.retained_board.as_ref().is_some_and(|saved| {
            self.retention_seconds <= 0.0 || now - saved.hidden_at >= self.retention_seconds
        });
        if board_expired {
            self.retained_board = None;
        }
        (search_expired, board_expired)
    }

    pub fn next_expiry_delay_ms(&self, now: f64) -> Option<u64> {
        if self.retention_seconds <= 0.0 || !self.retention_seconds.is_finite() || !now.is_finite()
        {
            return None;
        }
        let mut earliest: Option<f64> = None;
        if let Some(saved) = &self.retained_search {
            earliest = Some(saved.hidden_at + self.retention_seconds);
        }
        if let Some(saved) = &self.retained_board {
            let due = saved.hidden_at + self.retention_seconds;
            earliest = Some(earliest.map_or(due, |e| e.min(due)));
        }
        let due = earliest?;
        if !due.is_finite() {
            return None;
        }
        let rem_s = (due - now).max(0.0);
        let ms_f = (rem_s * 1000.0).ceil() + 1.0;
        if !ms_f.is_finite() || ms_f >= u64::MAX as f64 {
            return Some(u64::MAX);
        }
        Some(ms_f as u64)
    }

    pub fn forget_search(&mut self) {
        self.retained_search = None;
    }

    pub fn forget_board(&mut self) {
        self.retained_board = None;
    }

    fn show(&mut self, valid_frame: bool, mode: Mode) -> (PresenceOp, bool, Mode) {
        if self.phase != Phase::Hidden {
            return (PresenceOp::OrderFront, false, mode);
        }
        if valid_frame {
            self.phase = Phase::Shown;
            return (PresenceOp::ShowSeen, true, mode);
        }
        self.phase = Phase::Entering;
        self.entrances = self.entrances.wrapping_add(1);
        (PresenceOp::ShowUnseen, true, mode)
    }
}

/// Computes the panel's frame in top-left screen coordinates so the search field
/// center sits at `SEARCH_FIELD_CENTRE` up from the bottom edge (matching Cocoa).
pub fn panel_frame(screen: Rect, w: f32, h: f32) -> Rect {
    let search_field_y = screen.y + screen.h * (1.0 - SEARCH_FIELD_CENTRE);
    let top = search_field_y - SEARCH_FIELD_HALF_H;
    let x = screen.x + (screen.w - w) * 0.5;
    let y = top.min(screen.y + screen.h - h).max(screen.y);
    Rect::new(x, y, w, h)
}

/// Resizes a window around its horizontal center while keeping its top edge fixed
/// in top-left coordinates.
pub fn resize_keeping_top(current: Rect, w: f32, h: f32) -> Rect {
    Rect::new(current.x + (current.w - w) * 0.5, current.y, w, h)
}

pub fn same_frame(a: Rect, b: Rect) -> bool {
    (a.x - b.x).abs() < 0.5
        && (a.y - b.y).abs() < 0.5
        && (a.w - b.w).abs() < 0.5
        && (a.h - b.h).abs() < 0.5
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PastePhase {
    Idle,
    Activating { pid: i32, tries: u32 },
    Settling { pid: i32 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PasteTick {
    None,
    Poll,
    Settle,
    Fail,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PasteDelivery {
    phase: PastePhase,
}

impl Default for PasteDelivery {
    fn default() -> PasteDelivery {
        PasteDelivery {
            phase: PastePhase::Idle,
        }
    }
}

impl PasteDelivery {
    pub const MAX_TRIES: u32 = 40;
    pub const POLL_MS: u64 = 15;
    pub const SETTLE_MS: u64 = 80;

    pub fn new() -> PasteDelivery {
        PasteDelivery::default()
    }

    pub fn phase(&self) -> PastePhase {
        self.phase
    }

    pub fn pending_pid(&self) -> Option<i32> {
        match self.phase {
            PastePhase::Idle => None,
            PastePhase::Activating { pid, .. } | PastePhase::Settling { pid } => Some(pid),
        }
    }

    pub fn start(&mut self, pid: i32, already_active: bool) -> PastePhase {
        if pid <= 0 {
            self.phase = PastePhase::Idle;
            return self.phase;
        }
        self.phase = if already_active {
            PastePhase::Settling { pid }
        } else {
            PastePhase::Activating { pid, tries: 0 }
        };
        self.phase
    }

    pub fn tick_activate(&mut self, is_active: bool) -> PasteTick {
        let PastePhase::Activating { pid, tries } = self.phase else {
            return PasteTick::None;
        };
        if is_active {
            self.phase = PastePhase::Settling { pid };
            return PasteTick::Settle;
        }
        let next_tries = tries + 1;
        if next_tries >= Self::MAX_TRIES {
            self.phase = PastePhase::Idle;
            return PasteTick::Fail;
        }
        self.phase = PastePhase::Activating {
            pid,
            tries: next_tries,
        };
        PasteTick::Poll
    }

    pub fn tick_settle(&mut self, is_active: bool) -> bool {
        let PastePhase::Settling { .. } = self.phase else {
            return false;
        };
        self.phase = PastePhase::Idle;
        is_active
    }

    pub fn cancel(&mut self) {
        self.phase = PastePhase::Idle;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn presence_hotkey_transitions_match_presence_zig() {
        let mut p = Presence::new();
        assert_eq!(p.phase, Phase::Hidden);
        assert!(p.is_hidden());

        assert_eq!(
            p.hotkey_search(false, false, false),
            (PresenceOp::ShowUnseen, true, Mode::Search)
        );
        assert_eq!(p.phase, Phase::Entering);
        assert_eq!(p.entrances, 1);
        assert!(p.wants_presented_frame());

        assert!(!p.frame_presented(false));
        assert_eq!(p.phase, Phase::Entering);
        assert!(p.frame_presented(true));
        assert_eq!(p.phase, Phase::Shown);
        assert!(!p.wants_presented_frame());
        assert!(!p.frame_presented(true));

        // Pressing board hotkey while focused on search switches & orders front.
        assert_eq!(
            p.hotkey_board(true, false, true),
            (PresenceOp::OrderFront, false, Mode::Board)
        );
        assert_eq!(p.phase, Phase::Shown);

        // Pressing board hotkey while focused on board hides.
        assert_eq!(
            p.hotkey_board(true, true, true),
            (PresenceOp::Hide, false, Mode::Board)
        );
        assert_eq!(p.phase, Phase::Hidden);

        // Valid cached frame skips Entering.
        assert_eq!(
            p.hotkey_board(false, false, true),
            (PresenceOp::ShowSeen, true, Mode::Board)
        );
        assert_eq!(p.phase, Phase::Shown);

        // Unfocused search panel is brought forward instead of hidden.
        assert_eq!(
            p.hotkey_search(false, false, true),
            (PresenceOp::OrderFront, false, Mode::Search)
        );
        assert_eq!(
            p.hotkey_search(true, false, true),
            (PresenceOp::Hide, false, Mode::Search)
        );
        assert_eq!(p.phase, Phase::Hidden);
    }

    #[test]
    fn presence_focus_loss_and_entrance_timeout() {
        let mut p = Presence::new();
        p.hotkey_search(false, false, false);
        assert!(!p.focus_lost(true));
        assert_eq!(p.phase, Phase::Entering);
        assert!(p.focus_lost(false));
        assert_eq!(p.phase, Phase::Hidden);

        // Two overlapping entrances: only the second timer reveals.
        p.hotkey_search(false, false, false);
        p.hide();
        p.hotkey_board(false, false, false);
        assert_eq!(p.entrances, 3);
        assert!(!p.entrance_timed_out());
        assert_eq!(p.phase, Phase::Entering);
        assert!(!p.entrance_timed_out());
        assert_eq!(p.phase, Phase::Entering);
        assert!(p.entrance_timed_out());
        assert_eq!(p.phase, Phase::Shown);
    }

    #[test]
    fn retention_save_expiry_and_delay() {
        let mut p = Presence::new();
        p.retention_seconds = 100.0;

        p.save_search("", None, 0, 10.0);
        assert!(p.retained_search.is_none());
        p.save_board("", 0, None, 10.0);
        assert!(p.retained_board.is_none());
        assert_eq!(p.next_expiry_delay_ms(10.0), None);

        p.save_search("rust", Some("/a/b.rs".into()), 2, 10.0);
        p.save_board("clip", 1, Some(42), 30.0);
        assert_eq!(p.next_expiry_delay_ms(50.0), Some(60_001));

        assert_eq!(p.expire_if_due(109.9), (false, false));
        assert_eq!(p.expire_if_due(110.0), (true, false));
        assert!(p.retained_search.is_none());
        assert!(p.retained_board.is_some());
        assert_eq!(p.next_expiry_delay_ms(110.0), Some(20_001));

        assert_eq!(p.expire_if_due(130.0), (false, true));
        assert!(p.retained_board.is_none());
        assert_eq!(p.next_expiry_delay_ms(130.0), None);

        p.save_search("x", None, 0, 200.0);
        p.retention_seconds = 0.0;
        assert_eq!(p.next_expiry_delay_ms(200.0), None);
        assert_eq!(p.expire_if_due(200.0), (true, false));
    }

    #[test]
    fn panel_frame_resize_and_same_frame() {
        let screen = Rect::new(0.0, 0.0, 1440.0, 900.0);
        let collapsed = panel_frame(screen, 760.0, 60.0);
        assert_eq!(collapsed, Rect::new(340.0, 258.0, 760.0, 60.0));

        let expanded = panel_frame(screen, 760.0, 560.0);
        assert_eq!(expanded, Rect::new(340.0, 258.0, 760.0, 560.0));

        let short = Rect::new(100.0, 50.0, 1000.0, 600.0);
        let clamped = panel_frame(short, 760.0, 560.0);
        assert_eq!(clamped, Rect::new(220.0, 90.0, 760.0, 560.0));

        let resized = resize_keeping_top(collapsed, 360.0, 129.0);
        assert_eq!(resized, Rect::new(540.0, 258.0, 360.0, 129.0));

        assert!(same_frame(
            Rect::new(10.0, 20.0, 100.0, 50.0),
            Rect::new(10.4, 19.6, 100.49, 49.51)
        ));
        assert!(!same_frame(
            Rect::new(10.0, 20.0, 100.0, 50.0),
            Rect::new(10.5, 20.0, 100.0, 50.0)
        ));
    }

    #[test]
    fn paste_delivery_state_machine() {
        let mut d = PasteDelivery::new();
        assert_eq!(d.phase(), PastePhase::Idle);
        assert_eq!(d.pending_pid(), None);
        assert_eq!(d.tick_activate(true), PasteTick::None);
        assert!(!d.tick_settle(true));

        assert_eq!(d.start(0, false), PastePhase::Idle);

        assert_eq!(d.start(42, true), PastePhase::Settling { pid: 42 });
        assert_eq!(d.pending_pid(), Some(42));
        assert!(d.tick_settle(true));
        assert_eq!(d.phase(), PastePhase::Idle);

        assert_eq!(
            d.start(99, false),
            PastePhase::Activating { pid: 99, tries: 0 }
        );
        for _ in 0..(PasteDelivery::MAX_TRIES - 1) {
            assert_eq!(d.tick_activate(false), PasteTick::Poll);
        }
        assert_eq!(d.tick_activate(false), PasteTick::Fail);
        assert_eq!(d.phase(), PastePhase::Idle);

        assert_eq!(
            d.start(77, false),
            PastePhase::Activating { pid: 77, tries: 0 }
        );
        assert_eq!(d.tick_activate(false), PasteTick::Poll);
        assert_eq!(d.tick_activate(true), PasteTick::Settle);
        assert_eq!(d.phase(), PastePhase::Settling { pid: 77 });
        assert!(!d.tick_settle(false));
        assert_eq!(d.phase(), PastePhase::Idle);

        d.start(88, false);
        d.cancel();
        assert_eq!(d.phase(), PastePhase::Idle);
    }
}
