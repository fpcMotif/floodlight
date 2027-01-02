use std::path::{Path, PathBuf};

use coffee::{Cx, pt};

use crate::index::FileIndex;

pub const ROW_H: f32 = 58.0;
pub const LIST_H: f32 = ROW_H * 7.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    App,
    File,
    Folder,
}

impl Kind {
    pub fn title(self) -> &'static str {
        match self {
            Kind::App => "Application",
            Kind::File => "File",
            Kind::Folder => "Folder",
        }
    }

    pub fn symbol(self) -> &'static str {
        match self {
            Kind::App => "app.fill",
            Kind::File => "doc.fill",
            Kind::Folder => "folder.fill",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Filter {
    All,
    Only(Kind),
}

impl Filter {
    pub const ALL: [(Filter, &'static str); 4] = [
        (Filter::All, "All"),
        (Filter::Only(Kind::App), "Applications"),
        (Filter::Only(Kind::File), "Files"),
        (Filter::Only(Kind::Folder), "Folders"),
    ];
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Hit {
    pub kind: Kind,
    pub path: PathBuf,
}

impl Hit {
    pub fn title(&self) -> String {
        let name = match self.kind {
            Kind::App => self.path.file_stem(),
            Kind::File | Kind::Folder => self.path.file_name(),
        };
        name.unwrap_or_default().to_string_lossy().into_owned()
    }
}

pub struct Places {
    pub home: PathBuf,
    pub index: PathBuf,
    pub apps: Vec<PathBuf>,
}

pub struct Panel {
    pub query: String,
    pub filter: Filter,
    pub selected: usize,
    pub indexing: bool,
    pub error: Option<String>,
    found: Vec<Hit>,
    apps: Vec<Hit>,
    places: Places,
    index: Option<FileIndex>,
}

impl Panel {
    pub fn new(places: Places) -> Panel {
        Panel {
            query: String::new(),
            filter: Filter::All,
            selected: 0,
            indexing: false,
            error: None,
            found: Vec::new(),
            apps: installed(&places.apps),
            places,
            index: None,
        }
    }

    pub fn build_index(&mut self, cx: &mut Cx) {
        if std::mem::replace(&mut self.indexing, true) {
            return;
        }
        let (home, at) = (self.places.home.clone(), self.places.index.clone());
        cx.spawn(
            &cx.entity(),
            move || {
                if let Some(folder) = at.parent() {
                    std::fs::create_dir_all(folder)?;
                }
                FileIndex::build(&home, &at)
            },
            |panel: &mut Panel, built, _| {
                panel.indexing = false;
                match built {
                    Ok(index) => panel.index = Some(index),
                    Err(error) => panel.error = Some(error.to_string()),
                }
                panel.search();
            },
        );
    }

    pub fn has_index(&self) -> bool {
        self.index.is_some()
    }

    pub fn find(&mut self, query: &str) {
        self.query = query.to_owned();
        self.selected = 0;
        self.search();
    }

    fn search(&mut self) {
        self.found.clear();
        let query = self.query.trim();
        if query.is_empty() {
            return;
        }
        let lowered = query.to_lowercase();
        let mut apps: Vec<(usize, &Hit)> = self
            .apps
            .iter()
            .filter_map(|app| Some((app.title().to_lowercase().find(&lowered)?, app)))
            .collect();
        apps.sort_by_key(|(at, app)| (*at, app.title().len()));
        self.found
            .extend(apps.into_iter().map(|(_, app)| app.clone()));
        if let Some(index) = &self.index {
            self.found
                .extend(index.search(query).into_iter().map(|f| Hit {
                    kind: if f.folder { Kind::Folder } else { Kind::File },
                    path: f.path,
                }));
        }
    }

    pub fn hits(&self) -> impl Iterator<Item = &Hit> {
        self.found.iter().filter(|hit| match self.filter {
            Filter::All => true,
            Filter::Only(kind) => hit.kind == kind,
        })
    }

    pub fn show_only(&mut self, filter: Filter) {
        self.filter = filter;
        self.selected = 0;
    }

    pub fn step(&mut self, down: bool, cx: &mut Cx) {
        let last = self.hits().count().saturating_sub(1);
        self.selected = if down {
            (self.selected + 1).min(last)
        } else {
            self.selected.saturating_sub(1)
        };
        let top = self.selected as f32 * ROW_H;
        let at = cx.scroll_offset("results").y;
        let shown = at.clamp((top + ROW_H - LIST_H).max(0.0), top);
        if shown != at {
            cx.scroll_to("results", pt(0.0, shown), false);
        }
    }

    pub fn open(&self, cx: &mut Cx) {
        if let Some(hit) = self.hits().nth(self.selected) {
            cx.open_url(&file_url(&hit.path));
        }
    }
}

fn installed(folders: &[PathBuf]) -> Vec<Hit> {
    let mut found = Vec::new();
    for folder in folders {
        let Ok(entries) = std::fs::read_dir(folder) else {
            continue;
        };
        for path in entries.flatten().map(|entry| entry.path()) {
            if path.extension().is_some_and(|ext| ext == "app") {
                found.push(Hit {
                    kind: Kind::App,
                    path,
                });
            }
        }
    }
    found
}

pub fn file_url(path: &Path) -> String {
    use std::os::unix::ffi::OsStrExt;
    let mut url = "file://".to_owned();
    for &byte in path.as_os_str().as_bytes() {
        match byte {
            b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'/' | b'-' | b'_' | b'.' | b'~' => {
                url.push(byte as char);
            }
            _ => url.push_str(&format!("%{byte:02X}")),
        }
    }
    url
}
