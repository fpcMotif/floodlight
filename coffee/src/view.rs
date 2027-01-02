use coffee::*;

use crate::panel::{Filter, Hit, LIST_H, Panel, ROW_H};

const SLAB: u32 = 0x1e1e21b8;
const SELECTED: u32 = 0xffffff24;
const TILE: u32 = 0x0a84ff2e;
const RULE: u32 = 0xffffff1f;
const BLUE: u32 = 0x0a84ffff;
const TEXT: u32 = 0xf5f5f7ff;
const MUTED: u32 = 0xebebf599;
const FAINT: u32 = 0xebebf54d;

impl View for Panel {
    fn render(&mut self, _: &mut Cx) -> Node {
        let typed = !self.query.trim().is_empty();
        col()
            .size_full()
            .bg(rgba(SLAB))
            .on_key("down", |p: &mut Panel, _, cx| p.step(true, cx))
            .on_key("up", |p: &mut Panel, _, cx| p.step(false, cx))
            .on_key("enter", |p: &mut Panel, _, cx| p.open(cx))
            .on_key("escape", |p: &mut Panel, _, _| p.find(""))
            .child(self.search_bar())
            .when(typed, |n| {
                n.child(self.filters())
                    .child(self.results())
                    .child(self.footer())
            })
    }
}

impl Panel {
    fn search_bar(&self) -> Node {
        row()
            .h(60)
            .shrink(0.0)
            .px(20)
            .gap(12)
            .items_center()
            .titlebar_drag()
            .child(symbol("magnifyingglass").size(22).color(rgba(MUTED)))
            .child(
                input(&self.query)
                    .key("search")
                    .label("Search")
                    .placeholder("Nanospot")
                    .grow()
                    .size(24)
                    .color(rgba(TEXT))
                    .caret_color(rgba(BLUE))
                    .on_change(|p: &mut Panel, e, _| p.find(e.text)),
            )
            .child(label("⌥ Space", 12.0, FAINT))
    }

    fn filters(&self) -> Node {
        let names = Filter::ALL.map(|(_, name)| name);
        let chosen = Filter::ALL.iter().position(|(f, _)| *f == self.filter);
        row()
            .h(40)
            .shrink(0.0)
            .px(14)
            .items_center()
            .border_t(1, rgba(RULE))
            .child(
                native::segmented(&names, chosen.unwrap_or_default())
                    .key("filter")
                    .label("Show")
                    .on_change(|p: &mut Panel, e, _| {
                        if let Some((filter, _)) = Filter::ALL.get(e.value as usize) {
                            p.show_only(*filter);
                        }
                    }),
            )
    }

    fn results(&self) -> Node {
        let count = self.hits().count();
        if count == 0 {
            return self.nothing();
        }
        list(count)
            .key("results")
            .h(LIST_H)
            .shrink(0.0)
            .px(7)
            .indicators()
            .item_height(ROW_H)
            .item(|p: &Panel, at| match p.hits().nth(at) {
                Some(hit) => result(hit, at, at == p.selected),
                None => row().h(ROW_H),
            })
    }

    fn nothing(&self) -> Node {
        let message = match (&self.error, self.has_index()) {
            (Some(error), _) => format!("Could not index your files: {error}"),
            (None, false) => "Indexing your files…".to_owned(),
            (None, true) => format!("No results match “{}”", self.query.trim()),
        };
        col()
            .key("nothing")
            .label(message.as_str())
            .h(LIST_H)
            .shrink(0.0)
            .items_center()
            .justify_center()
            .child(label(message, 13.0, MUTED))
    }

    fn footer(&self) -> Node {
        let count = self.hits().count();
        let noun = if count == 1 { "result" } else { "results" };
        row()
            .h(32)
            .shrink(0.0)
            .px(20)
            .items_center()
            .border_t(1, rgba(RULE))
            .child(label(format!("{count} {noun}"), 11.5, MUTED).key("count"))
            .child(spacer())
            .child(label("Open ↵", 11.5, MUTED))
    }
}

fn result(hit: &Hit, at: usize, selected: bool) -> Node {
    let folder = hit.path.parent().unwrap_or(&hit.path);
    row()
        .key(format!("hit-{at}"))
        .ax(Role::Row)
        .ax_selected(selected)
        .label(hit.title())
        .h(ROW_H)
        .w_full()
        .px(13)
        .gap(12)
        .items_center()
        .rounded(12)
        .when(selected, |n| n.bg(rgba(SELECTED)))
        .on_click(move |p: &mut Panel, e, cx| {
            p.selected = at;
            if e.clicks == 2 {
                p.open(cx);
            }
        })
        .child(
            row()
                .w(38)
                .h(38)
                .shrink(0.0)
                .items_center()
                .justify_center()
                .rounded(9)
                .bg(rgba(TILE))
                .child(symbol(hit.kind.symbol()).size(19).color(rgba(BLUE))),
        )
        .child(
            col()
                .grow()
                .min_w(0)
                .gap(2)
                .child(label(hit.title(), 14.0, TEXT).truncate())
                .child(
                    label(
                        format!("{} · {}", folder.display(), hit.kind.title()),
                        11.5,
                        MUTED,
                    )
                    .truncate(),
                ),
        )
}

fn label(value: impl std::fmt::Display, size: f32, color: u32) -> Node {
    text(value).size(size).color(rgba(color))
}
