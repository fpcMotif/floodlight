use std::path::PathBuf;
use std::time::Instant;

use nanospot_coffee::{
    index::FileIndex,
    open,
    panel::{Panel, Places},
};

const HELP: &str = "Nanospot Coffee
  --bench-search DIR QUERY N   Index DIR, search it N times and print search_us= for each

↑ and ↓ choose · Return opens · Escape clears · Cmd-Q quits";

fn bench(args: &[String]) -> Result<(), String> {
    let [root, query, count] = args else {
        return Err("--bench-search needs DIR QUERY N".into());
    };
    let count: usize = count.parse().map_err(|_| "N must be a number")?;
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
    std::fs::remove_file(at).map_err(|e| e.to_string())
}

fn prepare() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let code = match args.first().map(String::as_str) {
        None => return,
        Some("--help" | "-h") => {
            println!("{HELP}");
            0
        }
        Some("--bench-search") => match bench(&args[1..]) {
            Ok(()) => 0,
            Err(error) => {
                eprintln!("{error}");
                1
            }
        },
        Some(other) => {
            eprintln!("Unknown option `{other}` (try --help)");
            2
        }
    };
    std::process::exit(code);
}

fn places() -> Places {
    let home = std::env::home_dir().unwrap_or_else(|| PathBuf::from("/"));
    Places {
        index: home.join("Library/Application Support/Nanospot Coffee/names.flix"),
        apps: vec![
            "/Applications".into(),
            "/System/Applications".into(),
            "/System/Applications/Utilities".into(),
            home.join("Applications"),
        ],
        home,
    }
}

coffee::app!(before: || prepare(), |cx| {
    open(cx, Panel::new(places()));
});
