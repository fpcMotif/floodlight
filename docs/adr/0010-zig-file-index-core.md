---
status: accepted
date: 2026-11-02
---

# File search runs on a memory-mapped Zig index in `core/`

Nanospot runs file search on `nanospot-core`, a Zig engine in `core/` imported directly by `app/` and exposed to external embedders through `core/include/nanospot_core.h`.

## Why

Code-search engines for editor workspaces keep content caches, trigram heaps, LMDB stores, and thread pools in dirty memory that macOS cannot evict under pressure. At home-folder scale, a launcher needs one thing per keystroke: ranked file and folder names with near-zero dirty memory.

## Shape

- **Scan.** `getattrlistbulk(2)` on macOS and `getdents64(2)` on Linux read names and entry types in 64 KB batches without a `stat` per file. The depth-first walk opens each child via `openat` against its parent descriptor. It skips hidden entries and generated trees (`node_modules`, `DerivedData`, `.build`, `target`).
- **Index.** A struct-of-arrays table stores name mask, path mask, parent id, name offset and length, flags, and depth. The table stores each name once. Writes go through a temporary sibling file and an atomic rename, then map read-only with `mmap` so pages stay clean and evictable.
- **Search.** An 8-wide SIMD 32-bit character-mask compare rejects non-matching entries before fzf-v1 scoring. A bounded min-heap keeps the top `k` hits and prunes candidates whose upper bound cannot beat the floor. Name matches outrank folder-only matches. Tables over 200k entries split across up to eight threads, and queries allocate nothing.
- **Lifecycle.** `FileIndex` (`core/src/file_index.zig`) owns the File Index from open to atomic swap. `search.Catalog` (`app/src/search.zig`) owns `FileIndex`, the worker thread, and main-thread `poll` swap gating so callers never manage `View` lifetimes. One scan runs at a time, and concurrent rebuild requests coalesce into one follow-up scan. A failed scan keeps the last good mapping, and `open` removes stale temporary files.
- **Live updates.** `Catalog.watchFiles` starts an FSEvents stream on the Search Scope with a 0.2 s latency. Its serial queue is the one updater thread, and it calls `FileIndex.update` with each batch. `live.Delta` (`core/src/live.zig`) probes each path with `openat` instead of trusting the event verb. A new entry goes into a heap overlay table, and a deleted one gets a tombstone that hides its subtree. A new folder is listed whole, because a move raises one event. Search reads the mapped table and the overlay through `live.Layers`, still with no allocation per query. Past 4096 overlay entries plus tombstones, the updater compacts: it writes the merged table through the same temporary file and rename, and maps it.
- **Generations.** A scan takes its generation number before it walks, and a compaction before it folds. Each published generation carries its own mapping of its base file, so a dropped one never unmaps pages another holder reads. `adopt` drops a generation older than the one it holds. A finished scan also hands its file to the updater, which probes the paths its old delta changed again on the new base. Compaction waits while a scan runs. `specs/FileIndexGenerations.tla` checks that the query thread never goes back to an older generation. Dropped FSEvents events (`MustScanSubDirs`, `UserDropped`, `KernelDropped`, `RootChanged`) request a full scan.
- **Syscalls.** `core/src/sys.zig` calls Linux syscalls directly on Linux and libSystem on macOS. Only the `nscore` CLI uses `std.Io`.

## Measured

Release build (`nscore bench`) on a 4-vCPU Linux container:

| Corpus | Entries | Index file | RSS after bench | Name query p50 | Path query (`lib/x`) p50 |
|---|---|---|---|---|---|
| `/usr` (real scan, 49 ms warm) | 91k | 3.1 MB | 3.3 MB | 0.5–2.0 ms | 2.0 ms |
| Synthetic home folder | 1M | 37 MB | 36 MB | 2.5–4.5 ms | 70 ms |

## Known gaps

- **Path queries do not prune.** Terms containing `/` lack a tight score upper bound, so the matcher scores every mask survivor.
- **Compaction appends.** Compaction keeps base entries in order and appends overlay entries after them, so a folder's children are no longer contiguous after the first compaction. `PathCache` reuses fewer parent paths for those entries until the next full scan.
- **Coalesced events can hide a delete.** The updater replays onto a new scan base only paths whose probe changed the delta. A path that was deleted and recreated inside one FSEvents batch, while a scan passed its folder, stays missing until its next event or the next full scan.

## Gate

`make install-zig && make test-core` runs host unit tests and an `nscore` CLI smoke benchmark. It also cross-builds the other target OS so both `getattrlistbulk` and `getdents64` scanners compile on every run.
