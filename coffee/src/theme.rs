//! Design tokens, colors, and pure formatting helpers mirrored from `app/src/chrome.zig`.

use std::time::{SystemTime, UNIX_EPOCH};

use coffee::{Color, rgb, rgba};

// Shared layout metrics (points)
pub const PANEL_W: f32 = 760.0;
pub const SEARCH_H: f32 = 60.0;
pub const FILTER_BAR_H: f32 = 40.0;
pub const FOOTER_H: f32 = 32.0;
pub const HAIRLINE: f32 = 1.0;
pub const EXPANDED_H: f32 = 560.0;
pub const WELL_INSET: f32 = 7.0;
pub const WELL_H: f32 = 493.0;
pub const LIST_H: f32 = 420.0;
pub const ROW_H: f32 = 58.0;
pub const ROW_PAD: f32 = 7.0;
pub const MAX_VISIBLE_ROWS: usize = 7;
pub const MAX_OVERSCROLL: f32 = 29.0;
pub const CORNER_RADIUS: f32 = 30.0;
pub const WELL_RADIUS: f32 = 23.0;
pub const ROW_RADIUS: f32 = 12.0;
pub const ICON_TILE_RADIUS: f32 = 9.0;
pub const KEY_CHIP_RADIUS: f32 = 7.0;
pub const MEDIA_RADIUS: f32 = 6.0;
pub const KEY_GLYPH_RADIUS: f32 = 3.0;
pub const ICON_SIZE: f32 = 38.0;
pub const TOP_HIT_ICON_SIZE: f32 = 46.0;
pub const TOP_HIT_OUTSET: f32 = 4.0;
pub const SEARCH_ICON_SIZE: f32 = 22.0;
pub const CLEAR_BUTTON_SIZE: f32 = 18.0;
pub const CLEAR_HIT_SIZE: f32 = 24.0;
pub const ROW_KEY_W: f32 = 30.0;
pub const EMPTY_ICON_SIZE: f32 = 26.0;
pub const TILE_SYMBOL_SCALE: f32 = 0.58;
pub const CHIP_H: f32 = 26.0;
pub const CHIP_COUNT_W: f32 = 27.0;
pub const CHIP_COUNT_H: f32 = 13.0;
pub const KEY_CHIP_SIZE: f32 = 24.0;

// Clipboard board metrics
pub const BOARD_LIST_W: f32 = 320.0;
pub const BOARD_INSPECTOR_W: f32 = 425.0;
pub const BOARD_CONTENT_H: f32 = 453.0;
pub const BOARD_INFO_LABEL_W: f32 = 84.0;
pub const BOARD_MEDIA_H: f32 = 180.0;
pub const BOARD_SWATCH_H: f32 = 72.0;
pub const BOARD_PIN_SIZE: f32 = 9.0;
pub const BOARD_BODY_LINE_H: f32 = 18.0;
pub const BOARD_TILE_SYMBOL_SCALE: f32 = 0.5;

// Settings window metrics
pub const SETTINGS_W: f32 = 360.0;
pub const SETTINGS_ROW_H: f32 = 44.0;
pub const SETTINGS_H: f32 = 129.0;
pub const SETTINGS_GROUP_RADIUS: f32 = 10.0;

// Full Disk Access guidance panel metrics
pub const FDA_W: f32 = 380.0;
pub const FDA_H: f32 = 110.0;
pub const FDA_RADIUS: f32 = 16.0;
pub const FDA_CARD_H: f32 = 34.0;
pub const FDA_CARD_RADIUS: f32 = 8.0;

// Typography sizes (points)
pub const INPUT_SIZE: f32 = 24.0;
pub const TOP_HIT_TITLE_SIZE: f32 = 19.0;
pub const ROW_TITLE_SIZE: f32 = 15.0;
pub const EMPTY_STATE_SIZE: f32 = 13.5;
pub const VALUE_SIZE: f32 = 13.0;
pub const BODY_SIZE: f32 = 12.5;
pub const INSPECTOR_ROW_SIZE: f32 = 12.0;
pub const CHIP_SIZE: f32 = 11.5;
pub const KEY_CHIP_SIZE_TEXT: f32 = 11.0;
pub const CAPTION_SIZE: f32 = 10.5;
pub const MICRO_SIZE: f32 = 10.0;

// Spacing scale (points)
pub const SPACE_HAIR: f32 = 1.0;
pub const SPACE_TIGHT: f32 = 2.0;
pub const SPACE_TEXT: f32 = 3.0;
pub const SPACE_SNUG: f32 = 5.0;
pub const SPACE_PAD: f32 = 7.0;
pub const SPACE_INSET: f32 = 10.0;
pub const SPACE_GAP: f32 = 12.0;
pub const SPACE_EDGE: f32 = 14.0;
pub const SPACE_BAR: f32 = 20.0;
pub const SPACE_GUTTER: f32 = 40.0;

// Opacity / alpha steps from `app/src/chrome.zig`
const WELL_STROKE_ALPHA: f32 = 0.12;
const INSPECTOR_FILL_ALPHA: f32 = 0.03;
const FOOTER_FILL_ALPHA: f32 = 0.04;
const TOP_HIT_FILL_ALPHA: f32 = 0.045;
const BADGE_FILL_ALPHA: f32 = 0.07;
const CODE_FILL_ALPHA: f32 = 0.08;
const KEY_FILL_ALPHA: f32 = 0.10;
const OUTLINE_ALPHA: f32 = 0.10;
const CARD_FILL_ALPHA: f32 = 0.12;
const TILE_FILL_ALPHA: f32 = 0.14;
const CHIP_SELECTED_FILL_ALPHA: f32 = 0.14;
const KEY_GLYPH_FILL_ALPHA: f32 = 0.25;
const DIVIDER_ALPHA: f32 = 0.45;

/// Semantic palette for dark or light appearance, matching `app/src/chrome.zig`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Palette {
    pub dark: bool,
    pub background: Color,
    pub text: Color,
    pub muted: Color,
    pub border: Color,
    pub secondary: Color,
    pub tertiary: Color,
    pub ink: Color,
    pub blue: Color,
    pub amber: Color,
    pub cyan: Color,
    pub green: Color,
    pub outline: Color,
    pub divider: Color,
    pub well_stroke: Color,
    pub inspector_fill: Color,
    pub footer_fill: Color,
    pub badge_fill: Color,
    pub code_fill: Color,
    pub key_fill: Color,
    pub card_fill: Color,
    pub key_glyph_fill: Color,
    pub top_hit_fill: Color,
    pub chip_selected_fill: Color,
    pub blue_tile: Color,
    pub amber_tile: Color,
    pub cyan_tile: Color,
    pub green_tile: Color,
    pub muted_tile: Color,
    pub slab_fallback: Color,
}

impl Palette {
    /// Returns the complete color palette for dark (`true`) or light (`false`) mode.
    pub const fn for_mode(dark: bool) -> Palette {
        let (
            background,
            text,
            muted,
            border,
            secondary,
            tertiary,
            ink,
            blue,
            amber,
            cyan,
            green,
            slab_fallback,
        ) = if dark {
            (
                rgb(0x1c1c1e),
                rgb(0xf5f5f7),
                rgb(0xebebf5),
                rgba(0xffffff40),
                rgb(0xc2c2c7),
                rgb(0x67676c),
                rgb(0xffffff),
                rgb(0x0a84ff),
                rgb(0xffb020),
                rgb(0x32ade6),
                rgb(0x30d158),
                rgba(0x1e1e21b8),
            )
        } else {
            (
                rgb(0xf5f5f7),
                rgb(0x1d1d1f),
                rgb(0x3c3c43),
                rgba(0x0000002e),
                rgb(0x55555a),
                rgb(0x8d8d92),
                rgb(0x000000),
                rgb(0x0071e3),
                rgb(0xb3660f),
                rgb(0x0071a4),
                rgb(0x248a3d),
                rgba(0xf5f5f7c8),
            )
        };

        Palette {
            dark,
            background,
            text,
            muted,
            border,
            secondary,
            tertiary,
            ink,
            blue,
            amber,
            cyan,
            green,
            outline: ink.alpha(OUTLINE_ALPHA),
            divider: border.alpha(DIVIDER_ALPHA),
            well_stroke: text.alpha(WELL_STROKE_ALPHA),
            inspector_fill: text.alpha(INSPECTOR_FILL_ALPHA),
            footer_fill: muted.alpha(FOOTER_FILL_ALPHA),
            badge_fill: muted.alpha(BADGE_FILL_ALPHA),
            code_fill: muted.alpha(CODE_FILL_ALPHA),
            key_fill: muted.alpha(KEY_FILL_ALPHA),
            card_fill: muted.alpha(CARD_FILL_ALPHA),
            key_glyph_fill: muted.alpha(KEY_GLYPH_FILL_ALPHA),
            top_hit_fill: text.alpha(TOP_HIT_FILL_ALPHA),
            chip_selected_fill: text.alpha(CHIP_SELECTED_FILL_ALPHA),
            blue_tile: blue.alpha(TILE_FILL_ALPHA),
            amber_tile: amber.alpha(TILE_FILL_ALPHA),
            cyan_tile: cyan.alpha(TILE_FILL_ALPHA),
            green_tile: green.alpha(TILE_FILL_ALPHA),
            muted_tile: muted.alpha(TILE_FILL_ALPHA),
            slab_fallback,
        }
    }
}

/// Returns the list row background fill matching `chrome.rowFill`.
pub const fn row_fill(dark: bool, selected: bool, hovered: bool, top_hit: bool) -> Color {
    let (ink, text, sel, sel_hov, hov) = if dark {
        (rgb(0xffffff), rgb(0xf5f5f7), 0.12, 0.16, 0.075)
    } else {
        (rgb(0x000000), rgb(0x1d1d1f), 0.08, 0.11, 0.055)
    };
    if selected {
        ink.alpha(if hovered { sel_hov } else { sel })
    } else if hovered {
        ink.alpha(hov)
    } else if top_hit {
        text.alpha(TOP_HIT_FILL_ALPHA)
    } else {
        Color::TRANSPARENT
    }
}

/// Formats a byte count using base-1000 units, matching `chrome.formatSize`.
pub fn format_size(bytes: u64) -> String {
    if bytes < 1000 {
        return format!("{bytes} bytes");
    }
    if bytes < 1_000_000 {
        return format!("{} KB", (bytes + 500) / 1000);
    }
    const UNITS: [&str; 3] = ["MB", "GB", "TB"];
    let mut scaled = bytes as f64 / 1_000_000.0;
    let mut unit = 0;
    while scaled >= 1000.0 && unit + 1 < UNITS.len() {
        scaled /= 1000.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{scaled:.1} {}", UNITS[unit])
    } else {
        format!("{scaled:.2} {}", UNITS[unit])
    }
}

/// Formats a count compactly, matching `chrome.compactCount`.
pub fn compact_count(n: usize) -> String {
    if n < 1000 {
        return n.to_string();
    }
    let tenths = n.saturating_add(50) / 100;
    if tenths.is_multiple_of(10) {
        format!("{}K", tenths / 10)
    } else {
        format!("{}.{}K", tenths / 10, tenths % 10)
    }
}

/// Formats an elapsed duration in seconds, matching `clipboard.age`.
pub fn format_age(secs: f64) -> String {
    let clamped = if secs.is_finite() {
        secs.clamp(0.0, 1e15)
    } else {
        0.0
    };
    let s = clamped as i64;
    if s < 60 {
        return "just now".to_owned();
    }
    if s < 3600 {
        return format!("{}m", s / 60);
    }
    if s < 86_400 {
        return format!("{}h", s / 3600);
    }
    let days = s / 86_400;
    if days < 30 {
        return format!("{days}d");
    }
    if days / 30 < 12 {
        return format!("{}mo", days / 30);
    }
    format!("{}y", days / 365)
}

/// Returns the current Unix timestamp in seconds.
pub fn epoch_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn approx(a: f32, b: f32) {
        assert!((a - b).abs() < 1e-6, "expected {a} ≈ {b}");
    }

    fn approx_color(actual: Color, expected: Color) {
        approx(actual.r, expected.r);
        approx(actual.g, expected.g);
        approx(actual.b, expected.b);
        approx(actual.a, expected.a);
    }

    #[test]
    fn metrics_invariants_match_chrome() {
        approx(
            EXPANDED_H,
            SEARCH_H
                + FILTER_BAR_H
                + ROW_PAD * 3.0
                + MAX_VISIBLE_ROWS as f32 * ROW_H
                + HAIRLINE
                + FOOTER_H,
        );
        approx(WELL_H, EXPANDED_H - SEARCH_H - WELL_INSET);
        approx(LIST_H, WELL_H - FILTER_BAR_H - HAIRLINE - FOOTER_H);
        approx(WELL_RADIUS, CORNER_RADIUS - WELL_INSET);
        approx(ICON_TILE_RADIUS, ROW_RADIUS - 3.0);
        approx(TOP_HIT_OUTSET, (TOP_HIT_ICON_SIZE - ICON_SIZE) / 2.0);
        approx(MAX_OVERSCROLL, ROW_H / 2.0);
        approx(
            BOARD_INSPECTOR_W,
            PANEL_W - BOARD_LIST_W - HAIRLINE - WELL_INSET * 2.0,
        );
        approx(BOARD_CONTENT_H, WELL_H - FILTER_BAR_H);
        approx(BOARD_BODY_LINE_H, BODY_SIZE * 1.2 + SPACE_TEXT);
        approx(
            SETTINGS_H,
            2.0 * SETTINGS_ROW_H + HAIRLINE + 2.0 * SPACE_BAR,
        );
    }

    #[test]
    fn palette_tokens_dark_and_light() {
        let dark = Palette::for_mode(true);
        assert!(dark.dark);
        approx_color(dark.background, rgb(0x1c1c1e));
        approx_color(dark.text, rgb(0xf5f5f7));
        approx_color(dark.muted, rgb(0xebebf5));
        approx_color(dark.border, rgba(0xffffff40));
        approx_color(dark.secondary, rgb(0xc2c2c7));
        approx_color(dark.tertiary, rgb(0x67676c));
        approx_color(dark.ink, rgb(0xffffff));
        approx_color(dark.blue, rgb(0x0a84ff));
        approx_color(dark.amber, rgb(0xffb020));
        approx_color(dark.cyan, rgb(0x32ade6));
        approx_color(dark.green, rgb(0x30d158));
        approx_color(dark.slab_fallback, rgba(0x1e1e21b8));
        approx_color(dark.outline, rgb(0xffffff).alpha(0.10));
        approx_color(dark.divider, rgba(0xffffff40).alpha(0.45));
        approx_color(dark.well_stroke, rgb(0xf5f5f7).alpha(0.12));
        approx_color(dark.inspector_fill, rgb(0xf5f5f7).alpha(0.03));
        approx_color(dark.footer_fill, rgb(0xebebf5).alpha(0.04));
        approx_color(dark.badge_fill, rgb(0xebebf5).alpha(0.07));
        approx_color(dark.code_fill, rgb(0xebebf5).alpha(0.08));
        approx_color(dark.key_fill, rgb(0xebebf5).alpha(0.10));
        approx_color(dark.card_fill, rgb(0xebebf5).alpha(0.12));
        approx_color(dark.key_glyph_fill, rgb(0xebebf5).alpha(0.25));
        approx_color(dark.top_hit_fill, rgb(0xf5f5f7).alpha(0.045));
        approx_color(dark.chip_selected_fill, rgb(0xf5f5f7).alpha(0.14));
        approx_color(dark.blue_tile, rgb(0x0a84ff).alpha(0.14));
        approx_color(dark.amber_tile, rgb(0xffb020).alpha(0.14));
        approx_color(dark.cyan_tile, rgb(0x32ade6).alpha(0.14));
        approx_color(dark.green_tile, rgb(0x30d158).alpha(0.14));
        approx_color(dark.muted_tile, rgb(0xebebf5).alpha(0.14));

        let light = Palette::for_mode(false);
        assert!(!light.dark);
        approx_color(light.background, rgb(0xf5f5f7));
        approx_color(light.text, rgb(0x1d1d1f));
        approx_color(light.muted, rgb(0x3c3c43));
        approx_color(light.border, rgba(0x0000002e));
        approx_color(light.secondary, rgb(0x55555a));
        approx_color(light.tertiary, rgb(0x8d8d92));
        approx_color(light.ink, rgb(0x000000));
        approx_color(light.blue, rgb(0x0071e3));
        approx_color(light.amber, rgb(0xb3660f));
        approx_color(light.cyan, rgb(0x0071a4));
        approx_color(light.green, rgb(0x248a3d));
        approx_color(light.slab_fallback, rgba(0xf5f5f7c8));
        approx_color(light.outline, rgb(0x000000).alpha(0.10));
        approx_color(light.divider, rgba(0x0000002e).alpha(0.45));
        approx_color(light.well_stroke, rgb(0x1d1d1f).alpha(0.12));
        approx_color(light.inspector_fill, rgb(0x1d1d1f).alpha(0.03));
        approx_color(light.footer_fill, rgb(0x3c3c43).alpha(0.04));
        approx_color(light.badge_fill, rgb(0x3c3c43).alpha(0.07));
        approx_color(light.code_fill, rgb(0x3c3c43).alpha(0.08));
        approx_color(light.key_fill, rgb(0x3c3c43).alpha(0.10));
        approx_color(light.card_fill, rgb(0x3c3c43).alpha(0.12));
        approx_color(light.key_glyph_fill, rgb(0x3c3c43).alpha(0.25));
        approx_color(light.top_hit_fill, rgb(0x1d1d1f).alpha(0.045));
        approx_color(light.chip_selected_fill, rgb(0x1d1d1f).alpha(0.14));
        approx_color(light.blue_tile, rgb(0x0071e3).alpha(0.14));
        approx_color(light.amber_tile, rgb(0xb3660f).alpha(0.14));
        approx_color(light.cyan_tile, rgb(0x0071a4).alpha(0.14));
        approx_color(light.green_tile, rgb(0x248a3d).alpha(0.14));
        approx_color(light.muted_tile, rgb(0x3c3c43).alpha(0.14));
    }

    #[test]
    fn row_fill_states() {
        approx_color(row_fill(true, true, true, false), rgb(0xffffff).alpha(0.16));
        approx_color(row_fill(true, true, true, true), rgb(0xffffff).alpha(0.16));
        approx_color(
            row_fill(true, true, false, false),
            rgb(0xffffff).alpha(0.12),
        );
        approx_color(
            row_fill(true, false, true, false),
            rgb(0xffffff).alpha(0.075),
        );
        approx_color(
            row_fill(true, false, false, true),
            rgb(0xf5f5f7).alpha(0.045),
        );
        approx_color(row_fill(true, false, false, false), Color::TRANSPARENT);

        approx_color(
            row_fill(false, true, true, false),
            rgb(0x000000).alpha(0.11),
        );
        approx_color(
            row_fill(false, true, false, true),
            rgb(0x000000).alpha(0.08),
        );
        approx_color(
            row_fill(false, false, true, false),
            rgb(0x000000).alpha(0.055),
        );
        approx_color(
            row_fill(false, false, false, true),
            rgb(0x1d1d1f).alpha(0.045),
        );
        approx_color(row_fill(false, false, false, false), Color::TRANSPARENT);
    }

    #[test]
    fn format_size_base_1000() {
        assert_eq!(format_size(0), "0 bytes");
        assert_eq!(format_size(999), "999 bytes");
        assert_eq!(format_size(1000), "1 KB");
        assert_eq!(format_size(1499), "1 KB");
        assert_eq!(format_size(1500), "2 KB");
        assert_eq!(format_size(999_999), "1000 KB");
        assert_eq!(format_size(1_000_000), "1.0 MB");
        assert_eq!(format_size(2_560_000), "2.6 MB");
        assert_eq!(format_size(1_000_000_000), "1.00 GB");
        assert_eq!(format_size(1_234_567_890), "1.23 GB");
        assert_eq!(format_size(1_000_000_000_000), "1.00 TB");
        assert_eq!(format_size(5_500_000_000_000_000), "5500.00 TB");
    }

    #[test]
    fn compact_count_rounding() {
        assert_eq!(compact_count(0), "0");
        assert_eq!(compact_count(999), "999");
        assert_eq!(compact_count(1000), "1K");
        assert_eq!(compact_count(1049), "1K");
        assert_eq!(compact_count(1050), "1.1K");
        assert_eq!(compact_count(1250), "1.3K");
        assert_eq!(compact_count(1950), "2K");
        assert_eq!(compact_count(12_345), "12.3K");
    }

    #[test]
    fn format_age_ranges_and_edge_cases() {
        assert_eq!(format_age(0.0), "just now");
        assert_eq!(format_age(30.0), "just now");
        assert_eq!(format_age(59.9), "just now");
        assert_eq!(format_age(60.0), "1m");
        assert_eq!(format_age(120.0), "2m");
        assert_eq!(format_age(3599.0), "59m");
        assert_eq!(format_age(3600.0), "1h");
        assert_eq!(format_age(7200.0), "2h");
        assert_eq!(format_age(86_399.0), "23h");
        assert_eq!(format_age(86_400.0), "1d");
        assert_eq!(format_age(3.0 * 86_400.0), "3d");
        assert_eq!(format_age(29.0 * 86_400.0), "29d");
        assert_eq!(format_age(30.0 * 86_400.0), "1mo");
        assert_eq!(format_age(65.0 * 86_400.0), "2mo");
        assert_eq!(format_age(359.0 * 86_400.0), "11mo");
        assert_eq!(format_age(400.0 * 86_400.0), "1y");
        assert_eq!(format_age(f64::NAN), "just now");
        assert_eq!(format_age(f64::INFINITY), "just now");
        assert_eq!(format_age(f64::NEG_INFINITY), "just now");
        assert_eq!(format_age(-50.0), "just now");
        assert_eq!(format_age(1e20), "31709791y");
    }

    #[test]
    fn epoch_secs_is_sane() {
        let now = epoch_secs();
        assert!(now.is_finite() && now > 1_700_000_000.0);
    }
}
