use coffee::*;

use crate::board::{
    self, BoardFilter, MAX_CODE_LINES, MAX_LINK_LINES, MAX_PLAIN_LINES, is_image_extension,
    is_video_extension,
};
use crate::mac;
use crate::panel::{Filter, Hit, Kind, Panel};
use crate::store::{ContentKind, Entry, EntryKind, file_type_label, parse_color_rgba, shown_head};
use crate::theme::{
    BOARD_INFO_LABEL_W, BOARD_INSPECTOR_W, BOARD_LIST_W, BOARD_MEDIA_H, BOARD_PIN_SIZE,
    BOARD_SWATCH_H, BOARD_TILE_SYMBOL_SCALE, BODY_SIZE, CAPTION_SIZE, CHIP_H, CHIP_SIZE,
    CLEAR_BUTTON_SIZE, CLEAR_HIT_SIZE, CORNER_RADIUS, EMPTY_ICON_SIZE, EMPTY_STATE_SIZE,
    FILTER_BAR_H, FOOTER_H, HAIRLINE, ICON_SIZE, ICON_TILE_RADIUS, INPUT_SIZE, INSPECTOR_ROW_SIZE,
    KEY_CHIP_RADIUS, KEY_CHIP_SIZE_TEXT, KEY_GLYPH_RADIUS, LIST_H, MEDIA_RADIUS, MICRO_SIZE,
    Palette, ROW_H, ROW_KEY_W, ROW_PAD, ROW_RADIUS, ROW_TITLE_SIZE, SEARCH_H, SEARCH_ICON_SIZE,
    SPACE_BAR, SPACE_EDGE, SPACE_GAP, SPACE_HAIR, SPACE_PAD, SPACE_SNUG, SPACE_TEXT, SPACE_TIGHT,
    TILE_SYMBOL_SCALE, TOP_HIT_ICON_SIZE, TOP_HIT_OUTSET, TOP_HIT_TITLE_SIZE, VALUE_SIZE, WELL_H,
    WELL_INSET, WELL_RADIUS, compact_count, format_age, format_size, row_fill,
};

const SEARCH_SUMMON_LABEL: &str = "⌥ Space";
const BOARD_SUMMON_LABEL: &str = "⌥⇧ C";
const FOOTER_DISABLED_OPACITY: f32 = 0.35;

impl View for Panel {
    fn render(&mut self, cx: &mut Cx) -> Node {
        let dark = self.dark_override().unwrap_or_else(|| cx.is_dark());
        let palette = Palette::for_mode(dark);

        if !self.presence.is_hidden() {
            if self.is_board() {
                self.prepare_visible_board_rows(cx);
            } else {
                self.prepare_visible_search_rows(cx);
            }
        }

        let use_fallback = cx.is_headless() || mac::reduce_transparency();
        let show_well = !self.presence.is_hidden()
            && (self.is_board() || !self.query.trim().is_empty() || self.showing_suggestions());

        let content = col()
            .size_full()
            .on_key("down", |p: &mut Panel, _, cx| p.step(true, cx))
            .on_key("up", |p: &mut Panel, _, cx| p.step(false, cx))
            .on_key("enter", |p: &mut Panel, _, cx| p.open(cx))
            .on_key("escape", |p: &mut Panel, _, cx| p.hide_panel(cx))
            .on_key("cmd-enter", |p: &mut Panel, _, cx| p.reveal_selected(cx))
            .on_key("cmd-r", |p: &mut Panel, _, cx| p.reveal_selected(cx))
            .on_key("cmd-c", |p: &mut Panel, _, cx| {
                if !p.copy_selected(cx) {
                    cx.propagate();
                }
            })
            .on_key("alt-enter", |p: &mut Panel, _, cx| {
                let _ = p.copy_selected(cx);
            })
            .on_key("cmd-,", |p: &mut Panel, _, cx| p.open_settings(cx))
            .on_key("shift-cmd-backspace", |p: &mut Panel, _, _| {
                p.clear_query_history();
            })
            .on_key("alt-cmd-backspace", |p: &mut Panel, _, cx| {
                if !p.is_board() {
                    p.clear_app_opens(cx);
                } else {
                    cx.propagate();
                }
            })
            .on_key("right", |p: &mut Panel, _, cx| {
                if !p.accept_completion(false, cx) {
                    p.set_caret_at_end(true);
                    cx.propagate();
                }
            })
            .on_key("tab", |p: &mut Panel, _, cx| {
                if !p.accept_completion(false, cx) {
                    cx.propagate();
                }
            })
            .on_key("alt-right", |p: &mut Panel, _, cx| {
                if !p.accept_completion(true, cx) {
                    p.set_caret_at_end(true);
                    cx.propagate();
                }
            })
            .on_key("left", |p: &mut Panel, _, cx| {
                p.set_caret_at_end(false);
                cx.propagate();
            })
            .on_key("alt-left", |p: &mut Panel, _, cx| {
                p.set_caret_at_end(false);
                cx.propagate();
            })
            .on_key("cmd-left", |p: &mut Panel, _, cx| {
                p.set_caret_at_end(false);
                cx.propagate();
            })
            .on_key("home", |p: &mut Panel, _, cx| {
                p.set_caret_at_end(false);
                cx.propagate();
            })
            .on_key("cmd-right", |p: &mut Panel, _, cx| {
                p.set_caret_at_end(true);
                cx.propagate();
            })
            .on_key("end", |p: &mut Panel, _, cx| {
                p.set_caret_at_end(true);
                cx.propagate();
            })
            .on_key("cmd-1", |p: &mut Panel, _, cx| p.handle_cmd_digit(1, cx))
            .on_key("cmd-2", |p: &mut Panel, _, cx| p.handle_cmd_digit(2, cx))
            .on_key("cmd-3", |p: &mut Panel, _, cx| p.handle_cmd_digit(3, cx))
            .on_key("cmd-4", |p: &mut Panel, _, cx| p.handle_cmd_digit(4, cx))
            .on_key("cmd-5", |p: &mut Panel, _, cx| p.handle_cmd_digit(5, cx))
            .on_key("cmd-6", |p: &mut Panel, _, cx| p.handle_cmd_digit(6, cx))
            .on_key("cmd-.", |p: &mut Panel, _, cx| {
                if p.is_board() {
                    p.toggle_pin_selected();
                } else {
                    cx.propagate();
                }
            })
            .on_key("cmd-d", |p: &mut Panel, _, cx| {
                if p.is_board() {
                    p.delete_board_selected(cx);
                } else {
                    cx.propagate();
                }
            })
            .on_key("cmd-o", |p: &mut Panel, _, cx| {
                if p.is_board() {
                    p.open_board_selected(cx);
                } else {
                    cx.propagate();
                }
            })
            .on_key("cmd-y", |p: &mut Panel, _, cx| {
                if p.is_board() {
                    let _ = p.preview_board_selected();
                } else {
                    cx.propagate();
                }
            })
            .on_key("cmd-k", |p: &mut Panel, _, cx| {
                if p.is_board() {
                    p.open_board_actions_menu(cx);
                } else {
                    cx.propagate();
                }
            })
            .on_key("space", |p: &mut Panel, _, cx| {
                if p.is_board() && p.query.is_empty() {
                    let _ = p.preview_board_selected();
                } else {
                    cx.propagate();
                }
            })
            .on_key("backspace", |p: &mut Panel, _, cx| {
                if p.is_board() && p.query.is_empty() {
                    p.switch_to_search(cx);
                } else {
                    cx.propagate();
                }
            })
            .child(self.search_bar(palette))
            .when(show_well, |n| {
                n.child(if self.is_board() {
                    self.board_well(palette)
                } else {
                    self.search_well(palette)
                })
            });

        stack()
            .size_full()
            .rounded(CORNER_RADIUS)
            .clip()
            .when(use_fallback, |n| n.bg(palette.slab_fallback))
            .child(native::glass(CORNER_RADIUS).below().size_full())
            .child(content)
    }
}

impl Panel {
    fn search_bar(&self, palette: Palette) -> Node {
        let board = self.is_board();
        let placeholder = if board {
            "Filter clipboard"
        } else {
            "Nanospot"
        };
        let field_label = if board { "Filter clipboard" } else { "Search" };

        let field = input(&self.query)
            .key("search")
            .label(field_label)
            .placeholder(placeholder)
            .w_full()
            .size(INPUT_SIZE)
            .color(palette.text)
            .caret_color(palette.blue)
            .pass_vertical_arrows()
            .pass_backspace_at_start()
            .on_change(|p: &mut Panel, e, cx| {
                if p.is_board() && e.text == " " {
                    let _ = p.preview_board_selected();
                    return;
                }
                p.find(e.text, cx);
            });

        let field_slot = if let Some(suffix) = self.completion_suffix() {
            let prefix_w = text_width(&self.query, INPUT_SIZE, 400, Font::SYSTEM);
            stack().grow().min_w(0).items_center().child(field).child(
                row()
                    .absolute()
                    .inset(0)
                    .items_center()
                    .passthrough()
                    .pl(prefix_w)
                    .child(
                        text(suffix)
                            .key("completion")
                            .size(INPUT_SIZE)
                            .color(palette.tertiary)
                            .truncate(),
                    ),
            )
        } else {
            row().grow().min_w(0).items_center().child(field)
        };

        let trailing = if !self.query.is_empty() {
            row()
                .key("clear-query")
                .w(CLEAR_HIT_SIZE)
                .h(CLEAR_HIT_SIZE)
                .shrink(0.0)
                .items_center()
                .justify_center()
                .cursor(Cursor::Pointer)
                .on_click(|p: &mut Panel, _, cx| p.clear_field(cx))
                .child(
                    symbol("xmark.circle.fill")
                        .size(CLEAR_BUTTON_SIZE)
                        .color(palette.secondary),
                )
        } else {
            key_chip(
                if board {
                    BOARD_SUMMON_LABEL
                } else {
                    SEARCH_SUMMON_LABEL
                },
                palette,
            )
        };

        row()
            .h(SEARCH_H)
            .shrink(0.0)
            .px(SPACE_BAR)
            .gap(SPACE_GAP)
            .items_center()
            .titlebar_drag()
            .child(
                symbol("magnifyingglass")
                    .size(SEARCH_ICON_SIZE)
                    .color(palette.secondary),
            )
            .child(field_slot)
            .child(trailing)
    }

    fn search_well(&self, palette: Palette) -> Node {
        let header = if self.showing_suggestions() {
            self.suggestions_header(palette)
        } else {
            self.filters(palette)
        };
        row().w_full().px(WELL_INSET).pb(WELL_INSET).child(
            col()
                .w_full()
                .h(WELL_H)
                .bg(palette.background)
                .rounded(WELL_RADIUS)
                .border(HAIRLINE, palette.well_stroke)
                .clip()
                .child(header)
                .child(divider_across(palette))
                .child(self.results(palette))
                .child(divider_across(palette))
                .child(self.footer(palette)),
        )
    }

    fn suggestions_header(&self, palette: Palette) -> Node {
        row()
            .key("suggestions-header")
            .h(FILTER_BAR_H)
            .shrink(0.0)
            .px(SPACE_EDGE)
            .items_center()
            .child(
                text("Suggestions")
                    .size(CHIP_SIZE)
                    .weight(600)
                    .color(palette.secondary),
            )
    }

    fn filters(&self, _palette: Palette) -> Node {
        let options = self.filter_options();
        let labels: Vec<String> = options
            .iter()
            .map(|&f| {
                let slot = if self.indexing && f != Filter::Apps {
                    "…".to_owned()
                } else {
                    compact_count(self.filter_count(f))
                };
                format!("{} {slot}", f.label())
            })
            .collect();
        let label_refs: Vec<&str> = labels.iter().map(String::as_str).collect();
        let chosen = options
            .iter()
            .position(|&f| f == self.filter)
            .unwrap_or_default();

        row()
            .h(FILTER_BAR_H)
            .shrink(0.0)
            .px(SPACE_EDGE)
            .items_center()
            .child(
                native::segmented(&label_refs, chosen)
                    .key("filter")
                    .label("Show")
                    .on_change(|p: &mut Panel, e, _| {
                        p.select_filter_index(e.value as usize);
                    }),
            )
    }

    fn results(&self, palette: Palette) -> Node {
        let count = self.display_count();
        if count == 0 {
            return self.nothing(palette);
        }
        list(count)
            .key("results")
            .h(LIST_H)
            .shrink(0.0)
            .px(ROW_PAD)
            .py(ROW_PAD)
            .indicators()
            .item_height(ROW_H)
            .item(move |p: &Panel, at| match p.display_hit(at) {
                Some(hit) => search_row(p, hit, at, palette),
                None => row().h(ROW_H),
            })
    }

    fn nothing(&self, palette: Palette) -> Node {
        let query = self.query.trim();
        let (sym, title, hint) = if let Some(error) = &self.error {
            (
                "exclamationmark.triangle",
                format!("Could not index your files: {error}"),
                None,
            )
        } else if self.filter != Filter::All && self.filter != Filter::Apps && !self.has_index() {
            if self.indexing {
                (
                    self.filter.symbol(),
                    "Indexing your files…".to_owned(),
                    Some("Press ⌘1 to search everything."),
                )
            } else {
                (
                    "folder.badge.questionmark",
                    "No File Index yet".to_owned(),
                    Some("Grant Full Disk Access so Nanospot can index your files."),
                )
            }
        } else if !self.has_index() && self.indexing {
            ("magnifyingglass", "Indexing your files…".to_owned(), None)
        } else {
            let noun = if self.filter == Filter::All {
                "results"
            } else {
                self.filter.sentence_noun()
            };
            (
                self.filter.symbol(),
                format!("No {noun} match “{query}”"),
                (self.filter != Filter::All).then_some("Press ⌘1 to search everything."),
            )
        };

        let node = col()
            .key("nothing")
            .label(title.as_str())
            .h(LIST_H)
            .shrink(0.0)
            .px(40)
            .gap(SPACE_SNUG)
            .items_center()
            .justify_center()
            .child(symbol(sym).size(EMPTY_ICON_SIZE).color(palette.tertiary))
            .child(
                text(title)
                    .size(EMPTY_STATE_SIZE)
                    .weight(500)
                    .color(palette.text)
                    .truncate(),
            );
        if let Some(h) = hint {
            node.child(text(h).size(INSPECTOR_ROW_SIZE).color(palette.secondary))
        } else {
            node
        }
    }

    fn footer(&self, palette: Palette) -> Node {
        let count = self.display_count();
        let noun = if count == 1 { "result" } else { "results" };
        let selected = self.display_hit(self.selected);
        let has_sel = selected.is_some();
        let revealable = selected.is_some_and(|h| h.kind != Kind::Web);

        row()
            .h(FOOTER_H)
            .shrink(0.0)
            .px(SPACE_EDGE)
            .gap(SPACE_GAP)
            .items_center()
            .bg(palette.footer_fill)
            .child(
                text(format!("{count} {noun}"))
                    .key("count")
                    .size(KEY_CHIP_SIZE_TEXT)
                    .weight(500)
                    .color(palette.secondary),
            )
            .child(spacer())
            .child(
                footer_chip("Open", "↵", has_sel, palette)
                    .key("footer-open")
                    .when(has_sel, |n| n.on_click(|p: &mut Panel, _, cx| p.open(cx))),
            )
            .child(
                footer_chip("Show in Finder", "⌘↵", revealable, palette)
                    .key("footer-reveal")
                    .when(revealable, |n| {
                        n.on_click(|p: &mut Panel, _, cx| p.reveal_selected(cx))
                    }),
            )
            .child(
                footer_chip("Copy", "⌘C", has_sel, palette)
                    .key("footer-copy")
                    .when(has_sel, |n| {
                        n.on_click(|p: &mut Panel, _, cx| {
                            let _ = p.copy_selected(cx);
                        })
                    }),
            )
    }

    // --- Clipboard board view ---

    fn board_well(&self, palette: Palette) -> Node {
        row().w_full().px(WELL_INSET).pb(WELL_INSET).child(
            col()
                .w_full()
                .h(WELL_H)
                .bg(palette.background)
                .rounded(WELL_RADIUS)
                .border(HAIRLINE, palette.well_stroke)
                .clip()
                .child(self.board_filter_bar(palette))
                .child(divider_across(palette))
                .child(
                    row()
                        .w_full()
                        .h(LIST_H)
                        .child(self.board_list(palette))
                        .child(divider_down(palette))
                        .child(self.board_inspector(palette)),
                )
                .child(divider_across(palette))
                .child(self.board_footer(palette)),
        )
    }

    fn board_filter_bar(&self, palette: Palette) -> Node {
        let mut bar = row()
            .h(FILTER_BAR_H)
            .shrink(0.0)
            .px(SPACE_EDGE)
            .gap(SPACE_PAD)
            .items_center();
        for (idx, filter) in BoardFilter::ALL.into_iter().enumerate() {
            let active = self.board.filter == filter;
            let count = self.board.count_for(filter);
            let chip = row()
                .key(format!("board-filter-{idx}"))
                .h(CHIP_H)
                .px(SPACE_PAD)
                .gap(SPACE_SNUG)
                .items_center()
                .rounded_full()
                .cursor(Cursor::Pointer)
                .bg(if active {
                    palette.chip_selected_fill
                } else {
                    Color::TRANSPARENT
                })
                .on_click(move |p: &mut Panel, _, _| {
                    p.board.set_filter(filter);
                })
                .child(
                    text(filter.label())
                        .size(CHIP_SIZE)
                        .weight(if active { 600 } else { 500 })
                        .color(if active {
                            palette.text
                        } else {
                            palette.secondary
                        }),
                )
                .child(
                    text(compact_count(count))
                        .size(CAPTION_SIZE)
                        .weight(500)
                        .color(palette.tertiary),
                );
            bar = bar.child(chip);
        }
        bar
    }

    fn board_list(&self, palette: Palette) -> Node {
        let count = self.board.entries.len();
        if count == 0 {
            return self.board_empty(palette);
        }
        list(count)
            .key("board-list")
            .w(BOARD_LIST_W)
            .h(LIST_H)
            .shrink(0.0)
            .px(ROW_PAD)
            .py(ROW_PAD)
            .indicators()
            .item_height(ROW_H)
            .item(move |p: &Panel, at| match p.board.entries.get(at) {
                Some(entry) => board_row(p, entry, at, palette),
                None => row().h(ROW_H),
            })
    }

    fn board_empty(&self, palette: Palette) -> Node {
        let q = self.board.query.trim();
        let (sym, title, hint) = if self.board.failed {
            (
                "exclamationmark.triangle",
                "Clipboard history could not be read".to_owned(),
                None,
            )
        } else {
            let f = self.board.filter;
            let noun = f.sentence_noun();
            if !q.is_empty() {
                (f.symbol(), format!("No {noun} match “{q}”"), None)
            } else if f != BoardFilter::All {
                (f.symbol(), format!("No {noun} copied yet"), None)
            } else {
                (
                    "clipboard",
                    "Nothing copied yet".to_owned(),
                    Some("Text, files and images you copy appear here."),
                )
            }
        };
        let node = col()
            .key("board-empty")
            .w(BOARD_LIST_W)
            .h(LIST_H)
            .shrink(0.0)
            .px(SPACE_BAR)
            .gap(SPACE_SNUG)
            .items_center()
            .justify_center()
            .child(symbol(sym).size(EMPTY_ICON_SIZE).color(palette.tertiary))
            .child(
                text(title)
                    .size(EMPTY_STATE_SIZE)
                    .weight(500)
                    .color(palette.text)
                    .truncate(),
            );
        if let Some(h) = hint {
            node.child(text(h).size(INSPECTOR_ROW_SIZE).color(palette.secondary))
        } else {
            node
        }
    }

    fn board_inspector(&self, palette: Palette) -> Node {
        let pane = col()
            .key("board-inspector")
            .w(BOARD_INSPECTOR_W)
            .grow()
            .h_full()
            .bg(palette.inspector_fill)
            .scroll_y()
            .p(SPACE_EDGE)
            .gap(SPACE_EDGE);
        let Some(entry) = self.board.selected_entry() else {
            return pane.child(
                text("Select an entry")
                    .size(EMPTY_STATE_SIZE)
                    .weight(500)
                    .color(palette.tertiary),
            );
        };
        pane.child(self.board_preview(entry, palette))
            .child(divider_across(palette))
            .child(self.board_information(entry, palette))
    }

    fn board_preview(&self, entry: &Entry, palette: Palette) -> Node {
        let box_col = col().w_full().gap(SPACE_PAD);
        if entry.kind == EntryKind::Image {
            let px = self
                .cached_preview_pixels(entry.id)
                .or_else(|| self.cached_thumb(entry.id));
            return box_col.child(media_box(px, palette)).child(
                text(entry.title())
                    .size(ROW_TITLE_SIZE)
                    .weight(600)
                    .color(palette.text)
                    .lines(2),
            );
        }
        if entry.file_path().is_some() {
            let mut out = box_col;
            if let Some(px) = self.cached_preview_pixels(entry.id) {
                out = out.child(media_box(Some(px), palette));
            } else if let Some(facts) = self
                .board
                .facts
                .as_ref()
                .filter(|_| self.board.facts_id == Some(entry.id))
                && let Some(preview_text) = &facts.text_preview
            {
                out = out.child(code_block(preview_text, palette));
            }
            return out.child(
                text(entry.title())
                    .size(ROW_TITLE_SIZE)
                    .weight(600)
                    .color(palette.text)
                    .lines(2),
            );
        }
        match entry.content_kind {
            ContentKind::Link => {
                let (head, _) = shown_head(&entry.text, MAX_LINK_LINES);
                box_col
                    .child(
                        row()
                            .gap(SPACE_SNUG)
                            .items_center()
                            .child(symbol("link").size(INSPECTOR_ROW_SIZE).color(palette.blue))
                            .child(
                                text(&entry.content_detail)
                                    .size(INSPECTOR_ROW_SIZE)
                                    .weight(600)
                                    .color(palette.text),
                            ),
                    )
                    .child(
                        col()
                            .w_full()
                            .p(SPACE_PAD)
                            .rounded(MEDIA_RADIUS)
                            .bg(palette.code_fill)
                            .child(
                                text(head)
                                    .size(INSPECTOR_ROW_SIZE)
                                    .mono()
                                    .color(palette.secondary)
                                    .lines(MAX_LINK_LINES as u16),
                            ),
                    )
            }
            ContentKind::Color => {
                let swatch =
                    parse_color_rgba(&entry.text).map_or(palette.muted_tile, |(r, g, b, a)| {
                        Color {
                            r: f32::from(r) / 255.0,
                            g: f32::from(g) / 255.0,
                            b: f32::from(b) / 255.0,
                            a,
                        }
                    });
                let desc =
                    parse_color_rgba(&entry.text).map_or_else(String::new, |(r, g, b, a)| {
                        if a < 0.999 {
                            format!("rgba({r}, {g}, {b}, {a:.2})")
                        } else {
                            format!("rgb({r}, {g}, {b})")
                        }
                    });
                box_col
                    .child(
                        row()
                            .w_full()
                            .h(BOARD_SWATCH_H)
                            .rounded(ROW_RADIUS)
                            .bg(swatch)
                            .border(HAIRLINE, palette.outline),
                    )
                    .child(
                        row()
                            .gap(SPACE_GAP)
                            .items_center()
                            .child(
                                text(entry.text.trim())
                                    .size(VALUE_SIZE)
                                    .weight(500)
                                    .mono()
                                    .color(palette.text),
                            )
                            .child(
                                text(desc)
                                    .size(INSPECTOR_ROW_SIZE)
                                    .mono()
                                    .color(palette.secondary),
                            ),
                    )
            }
            ContentKind::Code => {
                let lang = if entry.content_detail.is_empty() {
                    "Code"
                } else {
                    entry.content_detail.as_str()
                };
                box_col
                    .child(
                        row()
                            .px(SPACE_SNUG)
                            .py(SPACE_TIGHT)
                            .rounded_full()
                            .bg(palette.card_fill)
                            .child(
                                text(lang)
                                    .size(MICRO_SIZE)
                                    .weight(700)
                                    .color(palette.secondary),
                            ),
                    )
                    .child(code_block(&entry.text, palette))
            }
            ContentKind::Plain | ContentKind::Path => {
                let (head, _) = shown_head(&entry.text, MAX_PLAIN_LINES);
                box_col.child(
                    text(head)
                        .size(BODY_SIZE)
                        .line_height(1.44)
                        .color(palette.text)
                        .lines(MAX_PLAIN_LINES as u16),
                )
            }
        }
    }

    fn board_information(&self, entry: &Entry, palette: Palette) -> Node {
        let mut info = col().w_full().gap(SPACE_PAD).child(
            row().pb(SPACE_TIGHT).child(
                text("Information")
                    .size(CHIP_SIZE)
                    .weight(600)
                    .color(palette.secondary),
            ),
        );
        info = info.child(info_row("Source", &entry.source_name, palette));
        if entry.kind == EntryKind::Image {
            info = info
                .child(info_row("Type", "Image", palette))
                .child(info_row(
                    "Dimensions",
                    &format!("{} × {}", entry.width, entry.height),
                    palette,
                ))
                .child(info_row("Size", &format_size(entry.byte_count), palette))
                .child(info_row(
                    "Format",
                    if entry.image_format == "avif" {
                        "AVIF Image"
                    } else {
                        "PNG Image"
                    },
                    palette,
                ));
        } else if let Some(path_str) = entry.file_path() {
            let facts = self
                .board
                .facts
                .as_ref()
                .filter(|_| self.board.facts_id == Some(entry.id));
            let type_label = facts
                .map(|f| f.type_label.clone())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| file_type_label(std::path::Path::new(path_str), false));
            info = info.child(info_row("Type", &type_label, palette));
            if let Some(size) = facts.and_then(|f| f.size) {
                info = info.child(info_row("Size", &format_size(size), palette));
            }
        } else {
            let ty = match entry.content_kind {
                ContentKind::Link => "Link",
                ContentKind::Code => "Code",
                ContentKind::Color => "Color",
                ContentKind::Plain | ContentKind::Path => "Text",
            };
            info = info.child(info_row("Type", ty, palette));
            if entry.content_kind == ContentKind::Link {
                info = info.child(info_row("Domain", &entry.content_detail, palette));
            } else if entry.content_kind == ContentKind::Color
                && let Some((r, g, b, a)) = parse_color_rgba(&entry.text)
            {
                let rgb = if a < 0.999 {
                    format!("rgba({r}, {g}, {b}, {a:.2})")
                } else {
                    format!("rgb({r}, {g}, {b})")
                };
                info = info.child(info_row("RGB", &rgb, palette));
            }
            let chars = entry.text.chars().count();
            let words = entry.text.split_whitespace().count();
            let lines = entry.text.lines().count().max(1);
            info = info
                .child(info_row("Characters", &chars.to_string(), palette))
                .child(info_row("Words", &words.to_string(), palette));
            if lines > 1 {
                info = info.child(info_row("Lines", &lines.to_string(), palette));
            }
        }
        info = info.child(info_row(
            "Copied",
            &mac::detailed_date(entry.created_at),
            palette,
        ));
        if let Some(pinned_at) = entry.pinned_at {
            info = info.child(info_row("Pinned", &mac::detailed_date(pinned_at), palette));
        }
        if let Some(path) = entry.file_path() {
            info = info.child(info_row("Path", path, palette));
        }
        info
    }

    fn board_footer(&self, palette: Palette) -> Node {
        let count = self.board.entries.len();
        let noun = if count == 1 { "entry" } else { "entries" };
        let sel = self.board.selected_entry();
        let has_sel = sel.is_some();
        let can_preview = sel.is_some_and(Entry::previewable);
        let paste_text = self.current_paste_label();

        row()
            .h(FOOTER_H)
            .shrink(0.0)
            .px(SPACE_EDGE)
            .gap(SPACE_GAP)
            .items_center()
            .bg(palette.footer_fill)
            .child(
                text(format!("{count} {noun}"))
                    .key("board-count")
                    .size(KEY_CHIP_SIZE_TEXT)
                    .weight(500)
                    .color(palette.secondary),
            )
            .child(spacer())
            .child(
                footer_chip(&paste_text, "↵", has_sel, palette)
                    .key("board-paste")
                    .when(has_sel, |n| {
                        n.on_click(|p: &mut Panel, _, cx| p.paste_selected(cx))
                    }),
            )
            .child(
                footer_chip("Preview", "Space", can_preview, palette)
                    .key("board-preview")
                    .when(can_preview, |n| {
                        n.on_click(|p: &mut Panel, _, _| {
                            let _ = p.preview_board_selected();
                        })
                    }),
            )
            .child(
                footer_chip("Actions", "⌘K", has_sel, palette)
                    .key("board-actions")
                    .when(has_sel, |n| {
                        n.on_click(|p: &mut Panel, _, cx| p.open_board_actions_menu(cx))
                    }),
            )
    }
}

fn search_row(panel: &Panel, hit: &Hit, at: usize, palette: Palette) -> Node {
    let selected = at == panel.selected;
    let hovered = panel.hovered_row() == Some(at);
    let top_hit = panel.is_top_hit(at);
    let lead_gap = if top_hit {
        SPACE_GAP - TOP_HIT_OUTSET
    } else {
        SPACE_GAP
    };
    let icon_size = if top_hit {
        TOP_HIT_ICON_SIZE
    } else {
        ICON_SIZE
    };
    let title_node = if top_hit {
        text(&hit.title)
            .size(TOP_HIT_TITLE_SIZE)
            .weight(600)
            .color(palette.text)
            .truncate()
    } else if hit.is_suggestion {
        suggestion_title(&panel.query, &hit.title, palette)
    } else {
        text(&hit.title)
            .size(ROW_TITLE_SIZE)
            .weight(500)
            .color(palette.text)
            .truncate()
    };

    let trailing = if selected {
        row()
            .w(ROW_KEY_W)
            .shrink(0.0)
            .justify_end()
            .child(key_glyph("↵", palette))
    } else if panel.showing_suggestions() && at > 0 && at < 6 {
        row().w(ROW_KEY_W).shrink(0.0).justify_end().child(
            text(format!("⌘{}", at + 1))
                .size(KEY_CHIP_SIZE_TEXT)
                .weight(500)
                .color(palette.tertiary),
        )
    } else {
        row().w(0)
    };

    let icon_node = if hit.kind != Kind::Web
        && let Some(px) = panel.cached_icon(&hit.key())
    {
        image(px).w(icon_size).h(icon_size).contain().shrink(0.0)
    } else {
        row()
            .w(icon_size)
            .h(icon_size)
            .shrink(0.0)
            .items_center()
            .justify_center()
            .rounded(ICON_TILE_RADIUS)
            .bg(palette.blue_tile)
            .child(
                symbol(hit.kind.symbol())
                    .size(icon_size * TILE_SYMBOL_SCALE)
                    .color(palette.blue),
            )
    };

    row()
        .key(format!("hit-{at}"))
        .ax(Role::Row)
        .ax_selected(selected)
        .label(&hit.title)
        .h(ROW_H)
        .w_full()
        .pl(lead_gap)
        .pr(SPACE_GAP)
        .gap(lead_gap)
        .items_center()
        .rounded(ROW_RADIUS)
        .bg(row_fill(palette.dark, selected, hovered, top_hit))
        .on_hover(move |p: &mut Panel, e, _| {
            if e.value != 0.0 {
                p.set_hovered_row(Some(at));
            } else if p.hovered_row() == Some(at) {
                p.set_hovered_row(None);
            }
        })
        .on_click(move |p: &mut Panel, e, cx| {
            p.selected = at;
            if e.clicks == 2 {
                p.open(cx);
            }
        })
        .child(icon_node)
        .child(
            col()
                .grow()
                .min_w(0)
                .gap(SPACE_TEXT)
                .child(title_node)
                .child(subtitle_line(hit, top_hit, palette)),
        )
        .child(trailing)
}

fn suggestion_title(query: &str, title: &str, palette: Palette) -> Node {
    let trimmed = query.trim_matches(' ');
    let prefix_len = if !query.is_empty()
        && title.len() >= query.len()
        && title.is_char_boundary(query.len())
        && title.as_bytes()[..query.len()].eq_ignore_ascii_case(query.as_bytes())
    {
        query.len()
    } else if !trimmed.is_empty()
        && title.len() >= trimmed.len()
        && title.is_char_boundary(trimmed.len())
        && title.as_bytes()[..trimmed.len()].eq_ignore_ascii_case(trimmed.as_bytes())
    {
        trimmed.len()
    } else {
        0
    };
    if prefix_len >= title.len() {
        return text(title)
            .size(ROW_TITLE_SIZE)
            .weight(400)
            .color(palette.text)
            .truncate();
    }
    rich([
        span(&title[..prefix_len])
            .size(ROW_TITLE_SIZE)
            .weight(400)
            .color(palette.text),
        span(&title[prefix_len..])
            .size(ROW_TITLE_SIZE)
            .weight(700)
            .color(palette.text),
    ])
    .truncate()
}

fn subtitle_line(hit: &Hit, top_hit: bool, palette: Palette) -> Node {
    let mut line = row().gap(SPACE_SNUG).items_center().child(
        text(&hit.subtitle)
            .size(CHIP_SIZE)
            .weight(500)
            .color(palette.secondary)
            .truncate(),
    );
    if let Some(size) = hit.size
        && size > 0
    {
        line = line
            .child(dot_sep(palette))
            .child(meta_text(format_size(size), palette));
    }
    if let Some(mod_label) = &hit.modified_label
        && !mod_label.is_empty()
    {
        line = line
            .child(dot_sep(palette))
            .child(meta_text(mod_label.as_str(), palette));
    }
    let suffix = if top_hit { "Top Hit" } else { hit.kind.title() };
    line.child(dot_sep(palette))
        .child(meta_text(suffix, palette))
}

fn board_row(panel: &Panel, entry: &Entry, at: usize, palette: Palette) -> Node {
    let selected = at == panel.board.selected;
    let hovered = panel.hovered_row() == Some(at);
    let age = format_age(panel.now() - entry.created_at);
    let subtitle = if entry.kind == EntryKind::Image {
        format!("{} × {} · {age}", entry.width, entry.height)
    } else if !entry.source_name.is_empty() {
        format!("{} · {age}", entry.source_name)
    } else {
        age
    };

    row()
        .key(format!("board-row-{at}"))
        .ax(Role::Row)
        .ax_selected(selected)
        .label(entry.title())
        .h(ROW_H)
        .w_full()
        .px(SPACE_GAP)
        .gap(SPACE_GAP)
        .items_center()
        .rounded(ROW_RADIUS)
        .bg(row_fill(palette.dark, selected, hovered, false))
        .on_hover(move |p: &mut Panel, e, _| {
            if e.value != 0.0 {
                p.set_hovered_row(Some(at));
            } else if p.hovered_row() == Some(at) {
                p.set_hovered_row(None);
            }
        })
        .on_click(move |p: &mut Panel, e, cx| {
            p.board.select_index(at, p.now());
            if e.clicks == 2 {
                p.paste_selected(cx);
            }
        })
        .child(board_icon(panel, entry, palette))
        .child(
            col()
                .grow()
                .min_w(0)
                .gap(SPACE_TEXT)
                .child(
                    text(entry.title())
                        .size(ROW_TITLE_SIZE)
                        .weight(500)
                        .color(palette.text)
                        .truncate(),
                )
                .child(
                    row()
                        .gap(SPACE_SNUG)
                        .items_center()
                        .when(entry.pinned_at.is_some(), |n| {
                            n.child(
                                symbol("pin.fill")
                                    .size(BOARD_PIN_SIZE)
                                    .color(palette.secondary),
                            )
                        })
                        .child(
                            text(subtitle)
                                .size(CHIP_SIZE)
                                .weight(500)
                                .color(palette.secondary)
                                .truncate(),
                        ),
                ),
        )
        .when(selected, |n| {
            n.child(
                row()
                    .w(ROW_KEY_W)
                    .shrink(0.0)
                    .justify_end()
                    .child(key_glyph("↵", palette)),
            )
        })
}

fn board_icon(panel: &Panel, entry: &Entry, palette: Palette) -> Node {
    if entry.kind == EntryKind::Image {
        if let Some(px) = panel.cached_thumb(entry.id) {
            return row()
                .w(ICON_SIZE)
                .h(ICON_SIZE)
                .shrink(0.0)
                .items_center()
                .justify_center()
                .rounded(MEDIA_RADIUS)
                .clip()
                .child(image(px).w(ICON_SIZE).h(ICON_SIZE).contain());
        }
        return tile("photo", palette.secondary, palette.muted_tile);
    }
    if entry.kind == EntryKind::Text {
        match entry.content_kind {
            ContentKind::Link => return tile("link", palette.blue, palette.blue_tile),
            ContentKind::Color => {
                let swatch =
                    parse_color_rgba(&entry.text).map_or(palette.muted_tile, |(r, g, b, a)| {
                        Color {
                            r: f32::from(r) / 255.0,
                            g: f32::from(g) / 255.0,
                            b: f32::from(b) / 255.0,
                            a,
                        }
                    });
                return row()
                    .w(ICON_SIZE)
                    .h(ICON_SIZE)
                    .shrink(0.0)
                    .rounded(ICON_TILE_RADIUS)
                    .bg(swatch)
                    .border(HAIRLINE, palette.outline);
            }
            ContentKind::Code => return tile("curlybraces", palette.cyan, palette.cyan_tile),
            ContentKind::Plain => return tile("doc.text", palette.secondary, palette.muted_tile),
            ContentKind::Path => {}
        }
    }
    if let Some(path_str) = entry.file_path() {
        let path = std::path::Path::new(path_str);
        if entry.kind == EntryKind::Text && is_image_extension(path) {
            return tile("photo", palette.cyan, palette.cyan_tile);
        }
        if entry.kind == EntryKind::Text && is_video_extension(path) {
            return tile("video.fill", palette.amber, palette.amber_tile);
        }
        if let Some(px) = panel.cached_icon(path_str) {
            return image(px).w(ICON_SIZE).h(ICON_SIZE).contain().shrink(0.0);
        }
    }
    tile("doc", palette.secondary, palette.muted_tile)
}

fn tile(sym: &str, color: Color, bg_color: Color) -> Node {
    row()
        .w(ICON_SIZE)
        .h(ICON_SIZE)
        .shrink(0.0)
        .items_center()
        .justify_center()
        .rounded(ICON_TILE_RADIUS)
        .bg(bg_color)
        .child(
            symbol(sym)
                .size(ICON_SIZE * BOARD_TILE_SYMBOL_SCALE)
                .color(color),
        )
}

fn media_box(px: Option<&Pixels>, palette: Palette) -> Node {
    let box_node = row()
        .w_full()
        .h(BOARD_MEDIA_H)
        .items_center()
        .justify_center()
        .rounded(ROW_RADIUS)
        .bg(palette.badge_fill)
        .border(HAIRLINE, palette.outline)
        .clip();
    if let Some(pixels) = px {
        box_node.child(image(pixels).w_full().h(BOARD_MEDIA_H).contain())
    } else {
        box_node.child(symbol("photo").size(32).color(palette.tertiary))
    }
}

fn code_block(raw: &str, palette: Palette) -> Node {
    let (lines, truncated) = board::BoardState::code_lines(raw, MAX_CODE_LINES);
    let gutter_w = if lines.len() >= 100 {
        26.0
    } else if lines.len() >= 10 {
        18.0
    } else {
        10.0
    };
    let mut block = col()
        .w_full()
        .p(SPACE_PAD)
        .gap(SPACE_TEXT)
        .rounded(MEDIA_RADIUS)
        .bg(palette.code_fill);
    for (idx, line) in lines.iter().enumerate() {
        block = block.child(
            row()
                .gap(SPACE_PAD)
                .items_start()
                .child(
                    row().w(gutter_w).shrink(0.0).justify_end().child(
                        text(idx + 1)
                            .size(CAPTION_SIZE)
                            .mono()
                            .color(palette.secondary),
                    ),
                )
                .child(
                    text(if line.is_empty() { " " } else { line.as_str() })
                        .size(CHIP_SIZE)
                        .mono()
                        .color(palette.text)
                        .truncate(),
                ),
        );
    }
    if truncated {
        block = block.child(
            text("Preview truncated")
                .size(CAPTION_SIZE)
                .weight(500)
                .color(palette.secondary),
        );
    }
    block
}

fn info_row(label: &str, value: &str, palette: Palette) -> Node {
    row()
        .w_full()
        .gap(SPACE_GAP)
        .items_start()
        .child(
            row().w(BOARD_INFO_LABEL_W).shrink(0.0).justify_end().child(
                text(label)
                    .size(INSPECTOR_ROW_SIZE)
                    .color(palette.secondary),
            ),
        )
        .child(
            text(value)
                .grow()
                .min_w(0)
                .size(INSPECTOR_ROW_SIZE)
                .color(palette.text)
                .wrap(),
        )
}

fn footer_chip(title: &str, key: &str, enabled: bool, palette: Palette) -> Node {
    row()
        .gap(SPACE_SNUG)
        .px(SPACE_PAD)
        .py(SPACE_TEXT)
        .items_center()
        .rounded_full()
        .opacity(if enabled {
            1.0
        } else {
            FOOTER_DISABLED_OPACITY
        })
        .when(enabled, |n| n.cursor(Cursor::Pointer))
        .child(text(title).size(CHIP_SIZE).weight(500).color(palette.text))
        .child(key_glyph(key, palette))
}

fn key_chip(label_text: &str, palette: Palette) -> Node {
    row()
        .px(SPACE_PAD)
        .py(SPACE_TIGHT)
        .rounded(KEY_CHIP_RADIUS)
        .bg(palette.key_fill)
        .shrink(0.0)
        .child(
            text(label_text)
                .size(KEY_CHIP_SIZE_TEXT)
                .weight(500)
                .color(palette.secondary),
        )
}

fn key_glyph(label_text: &str, palette: Palette) -> Node {
    row()
        .px(SPACE_SNUG)
        .py(SPACE_HAIR)
        .rounded(KEY_GLYPH_RADIUS)
        .bg(palette.key_glyph_fill)
        .shrink(0.0)
        .child(
            text(label_text)
                .size(MICRO_SIZE)
                .weight(600)
                .color(palette.text),
        )
}

fn divider_across(palette: Palette) -> Node {
    row().w_full().h(HAIRLINE).shrink(0.0).bg(palette.divider)
}

fn divider_down(palette: Palette) -> Node {
    col().w(HAIRLINE).h_full().shrink(0.0).bg(palette.divider)
}

fn dot_sep(palette: Palette) -> Node {
    meta_text("·", palette)
}

fn meta_text(value: impl std::fmt::Display, palette: Palette) -> Node {
    text(value)
        .size(CHIP_SIZE)
        .weight(500)
        .color(palette.secondary)
}
