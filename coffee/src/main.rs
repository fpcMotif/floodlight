use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::OnceLock;
use std::time::Instant;

use coffee::{Cx, Entity, WindowId};
use nanospot_coffee::{
    bench,
    index::FileIndex,
    panel::{Panel, Places},
};

#[derive(Debug)]
enum Mode {
    Browse,
    Ready,
    Actions(usize),
}

static ARGS: OnceLock<(Mode, Option<PathBuf>)> = OnceLock::new();

const HELP: &str = "Nanospot Coffee
  --folder DIR                 Index DIR instead of home
  --bench-ready                Print ready_at_ms= once the index is ready, then stay open
  --bench N                    Type \"main\" cyclically for N actions, print action_ms=, and exit
  --bench-search DIR QUERY N   Index DIR, search it N times and print search_us= for each

↑ and ↓ choose · Return opens · Escape clears · Cmd-Q quits";

fn bench_search(args: &[OsString]) -> Result<(), String> {
    let [root, query, count] = args else {
        return Err("--bench-search needs DIR QUERY N".into());
    };
    let query = query.to_str().ok_or("QUERY must be valid UTF-8")?;
    let count: usize = count
        .to_str()
        .ok_or("N must be a number")?
        .parse()
        .map_err(|_| "N must be a number")?;
    let at = std::env::temp_dir().join(format!("nanospot-coffee-{}.flix", std::process::id()));
    let started = Instant::now();
    let index = FileIndex::build(&PathBuf::from(root), &at).map_err(|e| e.to_string())?;
    println!("entries={}", index.count());
    println!("index_ms={:.1}", started.elapsed().as_secs_f64() * 1e3);
    for _ in 0..count {
        let started = Instant::now();
        let found = std::hint::black_box(index.search(query)).len();
        let us = started.elapsed().as_secs_f64() * 1e6;
        println!("search_us={us:.1} hits={found}");
    }
    drop(index);
    std::fs::remove_file(at).map_err(|e| e.to_string())
}

fn parse() -> Result<(Mode, Option<PathBuf>), String> {
    let mut args = std::env::args_os().skip(1);
    let (mut mode, mut folder) = (Mode::Browse, None);
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--help" | "-h") => {
                println!("{HELP}");
                std::process::exit(0);
            }
            Some("--bench-search") => {
                let rest: Vec<OsString> = args.collect();
                let code = match bench_search(&rest) {
                    Ok(()) => 0,
                    Err(error) => {
                        eprintln!("{error}");
                        1
                    }
                };
                std::process::exit(code);
            }
            Some("--folder") => {
                folder = Some(PathBuf::from(
                    args.next().ok_or("--folder needs a directory")?,
                ));
            }
            Some("--bench-ready") => mode = Mode::Ready,
            Some("--bench") => {
                let count = args
                    .next()
                    .and_then(|n| n.to_str()?.parse().ok())
                    .filter(|n| *n > 0);
                mode = Mode::Actions(count.ok_or("--bench needs a positive count")?);
            }
            _ => return Err(format!("Unknown option {arg:?} (try --help)")),
        }
    }
    Ok((mode, folder))
}

fn prepare() {
    match parse() {
        Ok(args) => {
            ARGS.get_or_init(|| args);
        }
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(2);
        }
    }
}

fn home() -> PathBuf {
    std::env::home_dir().unwrap_or_else(|| PathBuf::from("/"))
}

fn data_dir() -> PathBuf {
    home().join("Library/Application Support/Nanospot Coffee")
}

fn places() -> Places {
    let home = home();
    Places {
        index: data_dir().join("names.flix"),
        apps: vec![
            "/Applications".into(),
            "/System/Applications".into(),
            "/System/Applications/Utilities".into(),
            home.join("Applications"),
        ],
        home,
    }
}

fn bench_places(folder: &Path) -> Places {
    let index =
        std::env::temp_dir().join(format!("nanospot-coffee-bench-{}.flix", std::process::id()));
    Places {
        home: folder.to_path_buf(),
        index,
        apps: vec![
            "/Applications".into(),
            "/System/Applications".into(),
            "/System/Applications/Utilities".into(),
            folder.join("Applications"),
        ],
    }
}

fn when_ready(
    cx: &mut Cx,
    panel: Entity<Panel>,
    window: WindowId,
    run: impl FnOnce(&mut Cx, Entity<Panel>, WindowId) + 'static,
) {
    if panel.read(cx).has_index() {
        cx.spawn_app(|| (), move |(), cx| run(cx, panel, window));
        return;
    }
    panel.update(cx, |p, _| {
        p.set_on_indexed(move |cx| {
            // Leave Panel's entity borrow before draw_now/update run inside the bench harness.
            cx.spawn_app(|| (), move |(), cx| run(cx, panel, window));
        });
    });
}

fn start(cx: &mut Cx) {
    let Some((mode, folder)) = ARGS.get() else {
        return;
    };
    match *mode {
        Mode::Browse => {
            let (places, data) = match folder {
                Some(dir) => (
                    bench_places(dir),
                    std::env::temp_dir()
                        .join(format!("nanospot-coffee-data-{}", std::process::id())),
                ),
                None => (places(), data_dir()),
            };
            nanospot_coffee::open_app(cx, Panel::for_app(places, data));
        }
        Mode::Ready => {
            let target = folder.clone().unwrap_or_else(home);
            let (panel, window) = nanospot_coffee::open_bench(
                cx,
                Panel::new(bench_places(&target)).with_web_search(false),
            );
            when_ready(cx, panel, window, |cx, _, window| {
                bench::print(bench::ready(cx, window));
            });
        }
        Mode::Actions(actions) => {
            let target = folder.clone().unwrap_or_else(home);
            let places = bench_places(&target);
            let index_path = places.index.clone();
            let (panel, window) =
                nanospot_coffee::open_bench(cx, Panel::new(places).with_web_search(false));
            when_ready(cx, panel, window, move |cx, panel, window| {
                let run = bench::Bench {
                    actions,
                    out: Rc::new(bench::print),
                    done: Rc::new(move || {
                        let _ = std::fs::remove_file(&index_path);
                        std::process::exit(0);
                    }),
                };
                bench::start(cx, window, panel, run);
            });
        }
    }
}

coffee::app!(before: || prepare(), |cx| {
    start(cx);
});
