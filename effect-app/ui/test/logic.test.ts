import { describe, expect, test } from "bun:test"
import type { KeyEvent, ResultRow } from "../src/contract"
import { completionGhost, filterChips, keyIntent, looksLikeLink, moveSelection, nextWord, wantsWebSuggestions } from "../src/logic"

const key = (name: string, mods: Partial<Omit<KeyEvent, "key">> = {}): KeyEvent =>
  ({ key: name, command: false, option: false, shift: false, ...mods })
const row = (title: string, kind: ResultRow["kind"] = "app", web?: ResultRow["web"]): ResultRow =>
  ({ id: title, kind, title, subtitle: "", detail: "", filters: ["all"], ...(web ? { web } : {}) })

describe("keyIntent", () => {
  test("search mode keys follow the panel's bindings", () => {
    expect(keyIntent("search", key("escape"), "a")).toEqual({ _tag: "Hide" })
    expect(keyIntent("search", key("down"), "a")).toEqual({ _tag: "Move", delta: 1 })
    expect(keyIntent("search", key("return"), "a")).toEqual({ _tag: "Act", action: "open" })
    expect(keyIntent("search", key("return", { command: true }), "a")).toEqual({ _tag: "Act", action: "reveal" })
    expect(keyIntent("search", key("r", { command: true }), "a")).toEqual({ _tag: "Act", action: "reveal" })
    expect(keyIntent("search", key("return", { option: true }), "a")).toEqual({ _tag: "Act", action: "copy" })
    expect(keyIntent("search", key("c", { command: true }), "a")).toEqual({ _tag: "Act", action: "copy" })
    expect(keyIntent("search", key(",", { command: true }), "a")).toEqual({ _tag: "Settings" })
    expect(keyIntent("search", key("delete", { command: true, shift: true }), "a")).toEqual({ _tag: "ClearHistory" })
    expect(keyIntent("search", key("delete", { command: true, option: true }), "")).toEqual({ _tag: "ClearAppOpens" })
  })

  test("⌘ digits pick filters with a query and open suggestions without one", () => {
    expect(keyIntent("search", key("1", { command: true }), "a")).toEqual({ _tag: "PickFilter", index: 0 })
    expect(keyIntent("search", key("5", { command: true }), "a")).toEqual({ _tag: "PickFilter", index: 4 })
    expect(keyIntent("search", key("6", { command: true }), "a")).toEqual({ _tag: "None" })
    expect(keyIntent("search", key("1", { command: true }), "")).toEqual({ _tag: "None" })
    expect(keyIntent("search", key("2", { command: true }), "")).toEqual({ _tag: "OpenSuggested", index: 1 })
    expect(keyIntent("search", key("6", { command: true }), "")).toEqual({ _tag: "OpenSuggested", index: 5 })
  })

  test("board mode keys", () => {
    expect(keyIntent("board", key("return"), "")).toEqual({ _tag: "Board", action: "paste" })
    expect(keyIntent("board", key("4", { command: true }), "")).toEqual({ _tag: "PickKind", index: 3 })
    expect(keyIntent("board", key("5", { command: true }), "")).toEqual({ _tag: "None" })
    expect(keyIntent("board", key(".", { command: true }), "")).toEqual({ _tag: "Board", action: "pin" })
    expect(keyIntent("board", key("d", { command: true }), "")).toEqual({ _tag: "Board", action: "delete" })
    expect(keyIntent("board", key("k", { command: true }), "")).toEqual({ _tag: "Board", action: "actions" })
    expect(keyIntent("board", key("o", { command: true }), "")).toEqual({ _tag: "Board", action: "open" })
    expect(keyIntent("board", key("y", { command: true }), "x")).toEqual({ _tag: "Board", action: "preview" })
    expect(keyIntent("board", key("space"), "")).toEqual({ _tag: "Board", action: "preview" })
    expect(keyIntent("board", key("space"), "x")).toEqual({ _tag: "None" })
    expect(keyIntent("board", key("delete"), "")).toEqual({ _tag: "LeaveBoard" })
    expect(keyIntent("board", key("delete"), "x")).toEqual({ _tag: "None" })
    expect(keyIntent("search", key("delete"), "")).toEqual({ _tag: "None" })
  })

  test("→ and Tab accept the ghost, ⌥→ one word", () => {
    expect(keyIntent("search", key("right"), "a")).toEqual({ _tag: "AcceptGhost", word: false })
    expect(keyIntent("search", key("tab"), "a")).toEqual({ _tag: "AcceptGhost", word: false })
    expect(keyIntent("search", key("right", { option: true }), "a")).toEqual({ _tag: "AcceptGhost", word: true })
  })
})

test("selection is clamped without wrapping", () => {
  expect(moveSelection(0, -1, 3)).toBe(0)
  expect(moveSelection(2, 1, 3)).toBe(2)
  expect(moveSelection(1, 1, 3)).toBe(2)
  expect(moveSelection(4, 1, 0)).toBe(0)
})

describe("completion", () => {
  const base = { history: null, topHit: undefined, webFirst: undefined, deleting: false }

  test("history beats the Top Hit, which beats web suggestions", () => {
    expect(completionGhost("sa", { ...base, history: "safari tabs", topHit: row("Safari"), webFirst: "sales" })).toBe("fari tabs")
    expect(completionGhost("sa", { ...base, topHit: row("Safari"), webFirst: "sales" })).toBe("fari")
    expect(completionGhost("sa", { ...base, topHit: row("Google", "web", "google"), webFirst: "sales" })).toBe("les")
  })

  test("keeps the typed case and ignores candidates that do not extend the query", () => {
    expect(completionGhost("SA", { ...base, topHit: row("Safari") })).toBe("fari")
    expect(completionGhost("safari", { ...base, topHit: row("Safari") })).toBe("")
    expect(completionGhost("xy", { ...base, topHit: row("Safari") })).toBe("")
  })

  test("is suppressed after a deletion, on an empty field and over a Link Row", () => {
    expect(completionGhost("sa", { ...base, topHit: row("Safari"), deleting: true })).toBe("")
    expect(completionGhost("", { ...base, history: "safari" })).toBe("")
    expect(completionGhost("ex", { ...base, history: "example.com", topHit: row("Open example.com", "web", "link") })).toBe("")
  })

  test("⌥→ takes the next word", () => {
    expect(nextWord(" tabs open")).toBe(" tabs")
    expect(nextWord("fari")).toBe("fari")
  })
})

test("links and paths do not ask for web suggestions", () => {
  for (const link of ["example.com", "https://a.b/c", "localhost:3000", "192.168.0.1", "www.apple.com/mac"]) {
    expect(looksLikeLink(link)).toBe(true)
    expect(wantsWebSuggestions(link)).toBe(false)
  }
  expect(looksLikeLink("a b.com")).toBe(false)
  expect(wantsWebSuggestions("a")).toBe(false)
  expect(wantsWebSuggestions("~/Docs")).toBe(false)
  expect(wantsWebSuggestions("effect ui")).toBe(true)
})

test("PDF, Images and Documents chips appear only with matches", () => {
  const counts = { all: 9, apps: 2, files: 5, folders: 2, pdfs: 0, images: 3, documents: 0 }
  expect(filterChips(counts, false).map(chip => chip.id)).toEqual(["all", "apps", "files", "folders", "images"])
  expect(filterChips(counts, true).find(chip => chip.id === "apps")?.loading).toBe(false)
  expect(filterChips(counts, true).find(chip => chip.id === "files")?.loading).toBe(true)
})
