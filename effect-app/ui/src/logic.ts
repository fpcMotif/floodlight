import type { BoardCounts, BoardKind, EntryAction, FilterCounts, KeyEvent, PanelMode, ResultRow, RowAction, SearchFilter } from "./contract"

export type Intent =
  | { readonly _tag: "None" }
  | { readonly _tag: "Hide" }
  | { readonly _tag: "Settings" }
  | { readonly _tag: "Move"; readonly delta: number }
  | { readonly _tag: "Act"; readonly action: RowAction }
  | { readonly _tag: "Board"; readonly action: EntryAction }
  | { readonly _tag: "AcceptGhost"; readonly word: boolean }
  | { readonly _tag: "PickFilter"; readonly index: number }
  | { readonly _tag: "PickKind"; readonly index: number }
  | { readonly _tag: "OpenSuggested"; readonly index: number }
  | { readonly _tag: "LeaveBoard" }
  | { readonly _tag: "ClearHistory" }
  | { readonly _tag: "ClearAppOpens" }

const none: Intent = { _tag: "None" }

export function keyIntent(mode: PanelMode, event: KeyEvent, query: string): Intent {
  const { key, command, option, shift } = event
  const plain = !command && !option && !shift
  if (key === "escape") return { _tag: "Hide" }
  if (key === "up" || key === "down") return plain ? { _tag: "Move", delta: key === "up" ? -1 : 1 } : none
  if (key === "return") {
    const action: RowAction = command ? "reveal" : option ? "copy" : "open"
    if (mode === "search") return { _tag: "Act", action }
    return { _tag: "Board", action: action === "open" ? "paste" : action }
  }
  if (key === "delete") {
    if (command && shift) return { _tag: "ClearHistory" }
    if (command && option) return { _tag: "ClearAppOpens" }
    return mode === "board" && plain && query === "" ? { _tag: "LeaveBoard" } : none
  }
  if (key === "tab" || key === "right") return { _tag: "AcceptGhost", word: key === "right" && option }
  if (key === "space") return mode === "board" && query === "" ? { _tag: "Board", action: "preview" } : none
  if (!command) return none
  const digit = /^[0-9]$/.test(key) ? Number(key) : undefined
  if (digit !== undefined) {
    if (mode === "board") return digit >= 1 && digit <= 4 ? { _tag: "PickKind", index: digit - 1 } : none
    if (query === "") return digit >= 2 && digit <= 6 ? { _tag: "OpenSuggested", index: digit - 1 } : none
    return digit >= 1 && digit <= 5 ? { _tag: "PickFilter", index: digit - 1 } : none
  }
  if (key === ",") return { _tag: "Settings" }
  if (key === "c") return mode === "search" ? { _tag: "Act", action: "copy" } : { _tag: "Board", action: "copy" }
  if (key === "r") return mode === "search" ? { _tag: "Act", action: "reveal" } : { _tag: "Board", action: "reveal" }
  if (mode === "search") return none
  const board: Record<string, EntryAction> = { o: "open", k: "actions", ".": "pin", d: "delete", y: "preview" }
  const action = board[key]
  return action ? { _tag: "Board", action } : none
}

export function moveSelection(selected: number, delta: number, count: number): number {
  if (count === 0) return 0
  return Math.min(count - 1, Math.max(0, selected + delta))
}

export function isPathLike(query: string): boolean {
  return query.startsWith("/") || query.startsWith("~") || query.startsWith(".")
}

const linkPattern = /^(https?:\/\/\S+|localhost(:\d+)?(\/\S*)?|\d{1,3}(\.\d{1,3}){3}(:\d+)?(\/\S*)?|(www\.)?[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}(:\d+)?(\/\S*)?)$/i

export function looksLikeLink(query: string): boolean {
  return !/\s/.test(query) && linkPattern.test(query)
}

export function wantsWebSuggestions(query: string): boolean {
  const bytes = new TextEncoder().encode(query).length
  return bytes >= 2 && bytes <= 256 && !isPathLike(query) && !looksLikeLink(query)
}

export interface CompletionSources {
  readonly history: string | null
  readonly topHit: ResultRow | undefined
  readonly webFirst: string | undefined
  readonly deleting: boolean
}

/** The ghost suffix after `query`: history first, then the Top Hit's title, then the first web suggestion. */
export function completionGhost(query: string, sources: CompletionSources): string {
  if (query === "" || sources.deleting || sources.topHit?.web === "link") return ""
  const topHit = sources.topHit && sources.topHit.kind !== "web" ? sources.topHit.title : undefined
  for (const candidate of [sources.history, topHit, sources.webFirst]) {
    if (candidate && candidate.length > query.length && candidate.toLowerCase().startsWith(query.toLowerCase())) {
      return candidate.slice(query.length)
    }
  }
  return ""
}

/** The ghost text up to the end of its next word, keeping any leading spaces. */
export function nextWord(ghost: string): string {
  return /^\s*\S+/.exec(ghost)?.[0] ?? ghost
}

export interface Chip {
  readonly id: string
  readonly label: string
  readonly count: number
  readonly loading: boolean
}

const filterLabels: Record<SearchFilter, string> = {
  all: "All", apps: "Apps", files: "Files", folders: "Folders", pdfs: "PDFs", images: "Images", documents: "Documents"
}
const alwaysShown: readonly SearchFilter[] = ["all", "apps", "files", "folders"]
const shownWhenMatched: readonly SearchFilter[] = ["pdfs", "images", "documents"]

export function filterChips(counts: FilterCounts, indexing: boolean): Chip[] {
  const shown = [...alwaysShown, ...shownWhenMatched.filter(filter => counts[filter] > 0)]
  return shown.map(filter => ({
    id: filter, label: filterLabels[filter], count: counts[filter],
    loading: indexing && filter !== "apps"
  }))
}

const kindLabels: Record<BoardKind, string> = { all: "All", text: "Text", files: "Files", images: "Images" }
export const boardKinds: readonly BoardKind[] = ["all", "text", "files", "images"]

export function kindChips(counts: BoardCounts): Chip[] {
  return boardKinds.map(kind => ({ id: kind, label: kindLabels[kind], count: counts[kind], loading: false }))
}

export function resultSummary(count: number): string {
  return `${count} result${count === 1 ? "" : "s"}`
}
