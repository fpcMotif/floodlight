# Nanospot on Effect UI

This folder ports the Nanospot launcher (`app/`, Zig and nanoui) to a Swift host that renders an Effect UI component through SwiftUI. It uses `effect-swiftui` 0.3.0, vendored in `vendor/effect-swiftui/` (MIT, tanvesh01 and contributors), with local changes that add the controlled `field` element, native services and SwiftUI DevTools.

- `ui/` holds the TypeScript component. It owns all panel state: mode, query, filter, selection, completion and session retention.
- `Sources/Nanospot/` holds the Swift host: services for I/O and SwiftUI views registered by name.
- `Sources/NanospotCore/` links `core/` through `core/include/nanospot_core.h`.

The JSON types are in `Sources/Nanospot/Contract.swift` and `ui/src/contract.ts`. Change both together.

## Build and run

```sh
scripts/bundle.sh                       # release .app in .build/Nanospot.app
CONFIGURATION=debug scripts/bundle.sh   # keeps DevTools in the binary
```

## Inspect with DevTools and MCP

1. Start the server with dispatch enabled: `cd ui && bun run devtools --dispatch`.
2. Launch a debug build with `EFFECT_SWIFTUI_DEVTOOLS=dispatch .build/Nanospot.app/Contents/MacOS/nanospot`.
3. Open the timeline at `http://127.0.0.1:4774`. MCP clients connect over HTTP at `http://127.0.0.1:4774/mcp` and use `list_sessions`, `list_instances`, `get_state`, `get_message_schema` and `dispatch`.

## Services

Each service is a `NativeAppService`. Calls are synchronous JSON calls on the main actor. Streams are cold and cancelled when the surface closes.

| Service | Method | Kind | Input | Output |
|---|---|---|---|---|
| `search` | `search` | call | `SearchRequest` | `SearchReply` |
| `search` | `suggested` | call | `null` | `ResultRow[]`, at most 6 most-opened apps |
| `search` | `act` | call | `RowActionRequest` | `null`. Hides the panel first, records history and app opens |
| `search` | `completion` | call | `CompletionRequest` | `string \| null` from query history |
| `search` | `clearHistory`, `clearAppOpens` | call | `null` | `null` |
| `search` | `index` | stream | `null` | `IndexState` on every change |
| `web` | `suggest` | stream | `{ query }` | one `string[]` (at most 4), then end. Cached 5 minutes, 32 queries |
| `clipboard` | `list` | call | `BoardRequest` | `BoardReply` |
| `clipboard` | `act` | call | `EntryActionRequest` | `null` |
| `clipboard` | `changes` | stream | `null` | the newest entry id after each capture |
| `shell` | `presence` | stream | `null` | `PresenceEvent` |
| `shell` | `keys` | stream | `null` | `KeyEvent` |
| `shell` | `field` | call | `FieldState` | `null`. Tells the key monitor what to swallow |
| `shell` | `hide`, `settings` | call | `null` | `null` |
| `shell` | `expanded` | call | `boolean` | `null`. Resizes the panel to 560 or 60 pt, keeping its top edge |

The key monitor swallows and forwards: ↑, ↓, Return, Escape, Tab, every ⌘ digit, ⌘Return, ⌘C, ⌘R, ⌘O, ⌘K, ⌘D, ⌘Y, ⌘. (period), ⌘, (comma), ⌥Return, ⌘⇧⌫ and ⌘⌥⌫. It forwards → and ⌥→ only while `completing` is true, and ⌫ and Space only while the board's field is `empty`. Everything else reaches the field.

## Registered views

| Name | Kind | Props | Event |
|---|---|---|---|
| `Panel` | container | `{ mode, expanded }` | none |
| `SearchBar` | container (holds the field) | `{ mode, query, ghost, keyChip }` | `"clear"` |
| `FilterBar` | leaf | `{ title, chips: { id, label, count, loading }[], selected }` | chip id |
| `ResultList` | leaf | `{ rows: ResultRow[], selected, topHit, shortcuts }` | `{ select: n }` or `{ open: n }` |
| `EmptyState` | leaf | `{ title, detail }` | none |
| `Footer` | leaf | `{ summary, chips: { label, key, enabled }[] }` | chip index |
| `BoardList` | leaf | `{ entries: ClipEntry[], selected }` | `{ select: n }` or `{ open: n }` |
| `BoardInspector` | leaf | `{ id }` (null when empty) | none |
