# Nanospot

Nanospot is a Zig 0.17 macOS launcher. `app/` is the nanoui panel; `core/` is the memory-mapped file index that `app/` imports as Zig source. `GLOSSARY.md` defines the domain terms and `docs/adr/` records the decisions. The pinned nanoui source is unpacked in `app/zig-pkg/<hash>/`, with the hash from `app/build.zig.zon`.

## Gates

`make check` must pass. `make lint` checks the repository rules in `scripts/lint_rules.zig`. `make bench-nanoui-memory` checks the memory budgets.

## Rules no check enforces

- **Comments say why.** `///` states the contract: invariants, preconditions, units, ownership, and thread rules. `//` states the reason: constraints, measurements, and subtle bugs avoided. Neither repeats the next line.
- **TigerStyle** (`~/.config/agent-guidance/languages/zig.md`) applies, with these overrides. Per-frame paths never allocate from `gpa`; use bounded session arenas and release idle memory per `docs/adr/0015-session-retention.md`. Coalesce worker wakes onto the main queue. AppKit frame, hot key, and drag callbacks never block on I/O or nest run loops. Every worker loop has an explicit stop condition so `deinit` and tests can join it. Put at least two assertions on state transitions, index math, queues, and C, SQLite, or disk boundaries.
- **Layout numbers live in token tables:** `app/src/chrome.zig` (`metrics`, `space`, `type_size`, `fill`) and `app/src/board.zig` (`board_metrics`).
- **Text hierarchy:** primary theme text for titles, `chrome.tone(theme).secondary` for supporting labels, and `.tertiary` only for placeholders, disabled text, and quiet symbols.
- **Issue gates:** set a gate that changes inside the issue can meet. When measurements blame a cause that another open issue owns, post the numbers there, report this gate as blocked, and stop.
