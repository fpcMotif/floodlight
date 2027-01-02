pub mod index;
pub mod panel;
mod view;

use coffee::{Cx, Entity, Material, Window};

use crate::panel::Panel;

pub fn open(cx: &mut Cx, panel: Panel) -> Entity<Panel> {
    let root = cx.new(panel);
    cx.window(
        Window::new("Nanospot Coffee")
            .size(760, 540)
            .resizable(false)
            .panel()
            .floating()
            .transparent_titlebar()
            .vibrancy(Material::Hud),
        root,
    );
    cx.focus("search");
    root.update(cx, |panel, cx| panel.build_index(cx));
    root
}
