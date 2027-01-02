mod index;

use index::FileIndex;
use nsh_core::prelude::*;
use objc2::MainThreadMarker;
use objc2_app_kit::NSApplication;
use objc2_quartz_core::CATransaction;
use std::{
    io::Write,
    path::{Path, PathBuf},
    sync::{
        Mutex,
        atomic::{AtomicU32, Ordering},
    },
    time::{Instant, SystemTime, UNIX_EPOCH},
};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PropEnum)]
pub enum Filter {
    #[default]
    All,
    Apps,
    Files,
    Folders,
}

#[derive(Debug, Clone, Default, PartialEq, JsObject)]
pub struct Hit {
    pub path: String,
    pub name: String,
}

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    App,
    File,
    Folder,
}

impl Filter {
    fn admits(self, kind: Kind) -> bool {
        match self {
            Filter::All => true,
            Filter::Apps => kind == Kind::App,
            Filter::Files => kind == Kind::File,
            Filter::Folders => kind == Kind::Folder,
        }
    }
}

fn hit(path: &Path, kind: Kind) -> (Kind, Hit) {
    let name = match kind {
        Kind::App => path.file_stem(),
        Kind::File | Kind::Folder => path.file_name(),
    };
    let hit = Hit {
        path: path.to_string_lossy().into_owned(),
        name: name.unwrap_or_default().to_string_lossy().into_owned(),
    };
    (kind, hit)
}

fn installed(folders: &[PathBuf]) -> Vec<PathBuf> {
    folders
        .iter()
        .filter_map(|folder| std::fs::read_dir(folder).ok())
        .flat_map(|entries| entries.flatten().map(|entry| entry.path()))
        .filter(|path| path.extension().is_some_and(|ext| ext == "app"))
        .collect()
}

fn in_bundle(path: &Path) -> bool {
    path.ancestors()
        .any(|part| part.extension().is_some_and(|ext| ext == "app"))
}

#[class]
pub struct Finder {
    root: PathBuf,
    cache: PathBuf,
    apps: Vec<PathBuf>,
    index: Option<FileIndex>,
}

#[class]
impl Finder {
    pub fn new(folder: String) -> Result<Self, String> {
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let (root, apps) = if folder.is_empty() {
            let home = home.ok_or("HOME is not set")?;
            let apps = vec![
                PathBuf::from("/Applications"),
                PathBuf::from("/System/Applications"),
                home.join("Applications"),
            ];
            (home, apps)
        } else {
            let root = std::path::absolute(folder).map_err(|error| error.to_string())?;
            let apps = vec![root.clone(), root.join("Applications")];
            (root, apps)
        };
        let cache = std::env::temp_dir().join(format!("nanospot-nsh-{}", std::process::id()));
        Ok(Finder {
            root,
            cache,
            apps: installed(&apps),
            index: None,
        })
    }

    pub async fn index(this: Instance<Self>) -> Result<(), String> {
        let (root, cache) = this.with_mut(|finder| (finder.root.clone(), finder.cache.clone()));
        let built = blocking(move || {
            std::fs::create_dir_all(&cache)?;
            let built = FileIndex::build(&root, &cache.join("names.flix"));
            std::fs::remove_dir_all(&cache)?;
            built
        })
        .await
        .map_err(|error| error.to_string())?
        .map_err(|error| error.to_string())?;
        this.with_mut(|finder| finder.index = Some(built));
        Ok(())
    }

    pub fn search(&self, query: String, filter: Filter) -> Vec<Hit> {
        let query = query.trim();
        if query.is_empty() {
            return Vec::new();
        }
        let lowered = query.to_lowercase();
        let mut apps: Vec<(usize, (Kind, Hit))> = self
            .apps
            .iter()
            .filter_map(|path| {
                let app = hit(path, Kind::App);
                Some((app.1.name.to_lowercase().find(&lowered)?, app))
            })
            .collect();
        apps.sort_by_key(|(at, (_, app))| (*at, app.name.len()));
        let files = self.index.iter().flat_map(|index| index.search(query));
        let files = files.filter(|found| !in_bundle(&found.path)).map(|found| {
            let kind = if found.folder {
                Kind::Folder
            } else {
                Kind::File
            };
            hit(&found.path, kind)
        });
        apps.into_iter()
            .map(|(_, app)| app)
            .chain(files)
            .filter(|(kind, _)| filter.admits(*kind))
            .map(|(_, found)| found)
            .collect()
    }
}

fn argument(name: &str) -> Option<String> {
    let mut args = std::env::args().skip_while(|arg| arg != name);
    args.next()?;
    args.next()
}

#[module]
pub struct Launch;

#[module]
impl Launch {
    pub fn folder() -> String {
        argument("--folder").unwrap_or_default()
    }

    pub fn bench_ready() -> bool {
        std::env::args().any(|arg| arg == "--bench-ready")
    }

    pub fn bench_actions() -> Result<Option<u32>, String> {
        if !std::env::args().any(|arg| arg == "--bench") {
            return Ok(None);
        }
        match argument("--bench").and_then(|count| count.parse::<u32>().ok()) {
            Some(count) if count > 0 => Ok(Some(count)),
            _ => Err("--bench needs a positive count".to_owned()),
        }
    }

    pub async fn open(path: String) -> Result<(), String> {
        open_path(path).await
    }
}

static STARTED: Mutex<Option<Instant>> = Mutex::new(None);
static PRINTED: AtomicU32 = AtomicU32::new(0);

fn commit() -> bool {
    let Some(main) = MainThreadMarker::new() else {
        return false;
    };
    let windows = NSApplication::sharedApplication(main).windows();
    if windows.is_empty() {
        return false;
    }
    for window in windows {
        window.displayIfNeeded();
    }
    CATransaction::flush();
    true
}

fn say(line: String) {
    let mut out = std::io::stdout().lock();
    if writeln!(out, "{line}").and_then(|()| out.flush()).is_err() {
        std::process::exit(1);
    }
}

#[module]
pub struct Bench;

#[module]
impl Bench {
    pub async fn settle() -> Result<(), String> {
        run_on_main_thread(|| {
            commit();
        })
        .await
        .map_err(|error| error.to_string())
    }

    pub async fn ready() -> Result<(), String> {
        run_on_main_thread(|| {
            commit();
            let since = SystemTime::now().duration_since(UNIX_EPOCH);
            say(format!(
                "ready_at_ms={}",
                since.unwrap_or_default().as_millis()
            ));
        })
        .await
        .map_err(|error| error.to_string())
    }

    pub fn start() {
        if let Ok(mut started) = STARTED.lock() {
            *started = Some(Instant::now());
        }
    }

    pub async fn mark() -> Result<u32, String> {
        let started = STARTED
            .lock()
            .map_err(|error| error.to_string())?
            .take()
            .ok_or("Bench.mark needs Bench.start first")?;
        run_on_main_thread(move || {
            let committed = commit();
            let elapsed = started.elapsed();
            let printed = PRINTED.fetch_add(1, Ordering::Relaxed);
            if printed == 0 {
                say(format!(
                    "frame={}",
                    if committed { "committed" } else { "headless" }
                ));
            }
            say(format!("action_ms={:.3}", elapsed.as_secs_f64() * 1000.));
            printed + 1
        })
        .await
        .map_err(|error| error.to_string())
    }

    pub fn finish(_printed: u32) {
        std::process::exit(0);
    }
}

#[native_module("nanospot-native")]
fn native(registry: &mut Registry) {
    registry
        .class::<Finder>()
        .module::<Launch>()
        .module::<Bench>();
}
