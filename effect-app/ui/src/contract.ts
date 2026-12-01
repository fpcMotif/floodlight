import * as Schema from "effect/Schema"

// Mirrors Sources/Nanospot/Contract.swift. Change both files together.
// Swift's JSONEncoder omits nil, so every Swift optional is an optional key here.
const nullable = <S extends Schema.Top>(schema: S) => Schema.optional(Schema.NullOr(schema))

export const SearchFilter = Schema.Literals(["all", "apps", "files", "folders", "pdfs", "images", "documents"])
export type SearchFilter = typeof SearchFilter.Type

export const ResultRow = Schema.Struct({
  id: Schema.String,
  kind: Schema.Literals(["app", "file", "folder", "web"]),
  title: Schema.String,
  subtitle: Schema.String,
  detail: Schema.String,
  path: nullable(Schema.String),
  url: nullable(Schema.String),
  web: nullable(Schema.Literals(["link", "google", "suggestion", "engine"])),
  symbol: nullable(Schema.String),
  boldFrom: nullable(Schema.Number),
  filters: Schema.Array(SearchFilter)
})
export type ResultRow = typeof ResultRow.Type

export const FilterCounts = Schema.Struct({
  all: Schema.Number, apps: Schema.Number, files: Schema.Number, folders: Schema.Number,
  pdfs: Schema.Number, images: Schema.Number, documents: Schema.Number
})
export type FilterCounts = typeof FilterCounts.Type

export const IndexState = Schema.Literals(["ready", "indexing", "missing"])
export type IndexState = typeof IndexState.Type

export const SearchReply = Schema.Struct({
  rows: Schema.Array(ResultRow),
  counts: FilterCounts,
  index: IndexState,
  error: nullable(Schema.String)
})
export type SearchReply = typeof SearchReply.Type

export const RowAction = Schema.Literals(["open", "reveal", "copy"])
export type RowAction = typeof RowAction.Type

export const HistoryScope = Schema.Literals(["search", "clipboard"])
export type HistoryScope = typeof HistoryScope.Type

export const BoardKind = Schema.Literals(["all", "text", "files", "images"])
export type BoardKind = typeof BoardKind.Type

export const ClipEntry = Schema.Struct({
  id: Schema.Number,
  kind: Schema.Literals(["plain", "link", "path", "color", "code", "file", "image"]),
  title: Schema.String,
  subtitle: Schema.String,
  pinned: Schema.Boolean,
  sensitive: Schema.Boolean
})
export type ClipEntry = typeof ClipEntry.Type

export const BoardCounts = Schema.Struct({
  all: Schema.Number, text: Schema.Number, files: Schema.Number, images: Schema.Number
})
export type BoardCounts = typeof BoardCounts.Type

export const BoardReply = Schema.Struct({
  entries: Schema.Array(ClipEntry),
  counts: BoardCounts,
  pasteLabel: Schema.String
})
export type BoardReply = typeof BoardReply.Type

export const EntryAction = Schema.Literals(["paste", "copy", "open", "reveal", "pin", "delete", "preview", "actions"])
export type EntryAction = typeof EntryAction.Type

export const PanelMode = Schema.Literals(["search", "board"])
export type PanelMode = typeof PanelMode.Type

export const PresenceEvent = Schema.Struct({
  kind: Schema.Literals(["summon", "hidden"]),
  mode: nullable(PanelMode),
  retention: nullable(Schema.Number)
})
export type PresenceEvent = typeof PresenceEvent.Type

export const KeyEvent = Schema.Struct({
  key: Schema.String,
  command: Schema.Boolean,
  option: Schema.Boolean,
  shift: Schema.Boolean
})
export type KeyEvent = typeof KeyEvent.Type

export const FieldState = Schema.Struct({
  mode: PanelMode,
  empty: Schema.Boolean,
  completing: Schema.Boolean
})
export type FieldState = typeof FieldState.Type
