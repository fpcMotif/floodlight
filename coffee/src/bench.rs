use std::io::Write;
use std::rc::Rc;
use std::time::{Duration, Instant};

use coffee::{Cx, Entity, WindowId};

use crate::panel::Panel;

pub const BENCH_QUERY: &str = "main";
const BETWEEN: Duration = Duration::from_millis(20);

#[derive(Clone)]
pub struct Bench {
    pub actions: usize,
    pub out: Rc<dyn Fn(String)>,
    pub done: Rc<dyn Fn()>,
}

pub fn print(line: String) {
    println!("{line}");
    let _ = std::io::stdout().flush();
}

pub fn ready(cx: &mut Cx, window: WindowId) -> String {
    cx.draw_now(window);
    let epoch = std::time::UNIX_EPOCH
        .elapsed()
        .map_or(0, |since| since.as_millis());
    format!("ready_at_ms={epoch}")
}

pub fn start(cx: &mut Cx, window: WindowId, panel: Entity<Panel>, bench: Bench) {
    cx.draw_now(window);
    let frame = if cx.is_headless() {
        "headless"
    } else {
        "committed"
    };
    (bench.out)(format!("frame={frame}"));
    next(cx, window, panel, bench, 0);
}

fn query_for_step(at: usize) -> &'static str {
    let pos = at % BENCH_QUERY.len();
    &BENCH_QUERY[..=pos]
}

fn next(cx: &mut Cx, window: WindowId, panel: Entity<Panel>, bench: Bench, at: usize) {
    if at == bench.actions {
        (bench.done)();
        return;
    }
    cx.spawn_app(
        || std::thread::sleep(BETWEEN),
        move |(), cx| {
            let pos = at % BENCH_QUERY.len();
            let next_q = query_for_step(at);
            if pos == 0 && panel.read(cx).query == BENCH_QUERY {
                panel.update(cx, |p, cx| p.find_sync("", cx));
                cx.draw_now(window);
            }
            let started = Instant::now();
            panel.update(cx, |p, cx| p.find_sync(next_q, cx));
            cx.draw_now(window);
            (bench.out)(format!(
                "action_ms={:.3}",
                started.elapsed().as_secs_f64() * 1e3
            ));
            next(cx, window, panel, bench, at + 1);
        },
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn query_cycles_through_bench_query_prefixes() {
        let got: Vec<&str> = (0..9).map(query_for_step).collect();
        assert_eq!(
            got,
            ["m", "ma", "mai", "main", "m", "ma", "mai", "main", "m"]
        );
    }
}
