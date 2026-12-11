# CLAUDE.md — Floodlight

- Edit files with editor tools or `sed`, search with `rg`/`ast-grep`, and munge JSON with `jq`. Use Python only when clearly best (e.g. image/contrast math), always via `uv run` (inline `# /// script` header) or `uvx`.
- Format with `make format` (never hand-format); leave `make check` and `make test` green.
- Comments state **why** (`//`) or non-obvious **contract/actor/units** (`///`), never what the code or signature already says.
- New per-keystroke hot paths require a budgeted test in `*PerformanceTests` (copy `SearchItemRankingPerformanceTests`) and `make test-performance`.
- Figma: `k8C7ZtvsLyPaOlSCo3Zn45` (canvas uses Inter as a stand-in for SF Pro — use `.system` fonts in SwiftUI).
