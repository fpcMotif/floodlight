use std::collections::BTreeSet;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use coffee::{Cx, Driver, Entity};
use nanospot_coffee::{
    open,
    panel::{Panel, Places, file_url},
};

const MANY: usize = 200;

type Case = fn(&mut Ui);

const CASES: [(&str, Case); 7] = [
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
];

const TODO: [&str; 22] = [
    "app-order",
    "app-icons",
    "row-details",
    "all-filters",
    "selection",
    "suggested-apps",
    "completion",
    "link-row",
    "web-rows",
    "query-history",
    "live-index",
    "async-search",
    "hotkeys",
    "presence",
    "panel-size",
    "glass",
    "clipboard-capture",
    "clipboard-board",
    "clipboard-paste",
    "quick-look",
    "disk-access",
    "settings",
];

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
