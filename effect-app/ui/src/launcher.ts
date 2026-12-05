import * as Command from "@effect/ui/Command"
import * as Component from "@effect/ui/Component"
import * as Subscription from "@effect/ui/Subscription"
import * as UiSchema from "@effect/ui/UiSchema"
import { component } from "effect-swiftui"
import * as Effect from "effect/Effect"
import * as Layer from "effect/Layer"
import * as Schema from "effect/Schema"
import * as Stream from "effect/Stream"
import {
  BoardKind, BoardReply, ClipEntry, EntryAction, HistoryScope, IndexState, KeyEvent, PanelMode, PresenceEvent,
  ResultRow, RowAction, SearchFilter, SearchReply
} from "./contract"
import {
  boardKinds, completionGhost, filterChips, keyIntent, kindChips, moveSelection, nextWord, resultSummary,
  wantsWebSuggestions
} from "./logic"
import { call, listen, tell } from "./native"
import { BoardInspector, BoardList, EmptyState, FilterBar, Footer, Panel, ResultList, SearchBar } from "./views"

const SearchSession = Schema.Struct({
  query: Schema.String,
  filter: SearchFilter,
  selected: Schema.Number,
  reply: Schema.NullOr(SearchReply),
  web: Schema.Struct({ query: Schema.String, items: Schema.Array(Schema.String) }),
  history: Schema.NullOr(Schema.String),
  deleting: Schema.Boolean
})
type SearchSession = typeof SearchSession.Type

const BoardSession = Schema.Struct({
  query: Schema.String,
  kind: BoardKind,
  selected: Schema.Number,
  reply: Schema.NullOr(BoardReply),
  /** The newest clipboard id when the panel hid; a newer copy is selected on return. */
  newestAtHide: Schema.NullOr(Schema.Number)
})
type BoardSession = typeof BoardSession.Type

export const Model = Schema.Struct({
  mode: PanelMode,
  visible: Schema.Boolean,
  focused: Schema.Boolean,
  retention: Schema.Number,
  hiddenToken: Schema.Number,
  index: IndexState,
  newestClip: Schema.NullOr(Schema.Number),
  suggested: Schema.Array(ResultRow),
  search: SearchSession,
  board: BoardSession
})
export type Model = typeof Model.Type

export const Message = UiSchema.TaggedEnum({
  Typed: { query: Schema.String },
  Searched: { query: Schema.String, filter: SearchFilter, reply: SearchReply },
  SuggestedLoaded: { rows: Schema.Array(ResultRow) },
  WebSuggested: { query: Schema.String, items: Schema.Array(Schema.String) },
  Completed: { prefix: Schema.String, text: Schema.NullOr(Schema.String) },
  BoardLoaded: { query: Schema.String, kind: BoardKind, reply: BoardReply },
  BoardActed: { action: EntryAction },
  Pressed: { event: KeyEvent },
  Presence: { event: PresenceEvent },
  IndexChanged: { state: IndexState },
  ClipboardChanged: { id: Schema.Number },
  Expired: { token: Schema.Number },
  Selected: { index: Schema.Number },
  Opened: { index: Schema.Number },
  PickedChip: { id: Schema.String },
  FooterPressed: { index: Schema.Number },
  Failed: { reason: Schema.String },
  Done: {}
})
export type Message = typeof Message.Type

const failed = (reason: string) => Effect.succeed(Message.Failed({ reason }))
const done = Effect.as(Message.Done())

class Search extends Command.Service<Search>()("nanospot/Search", {
  args: { query: Schema.String, filter: SearchFilter, suggestions: Schema.Array(Schema.String) },
  success: Message
}) {}
class Suggested extends Command.Service<Suggested>()("nanospot/Suggested", { success: Message }) {}
class Complete extends Command.Service<Complete>()("nanospot/Complete", {
  args: { scope: HistoryScope, prefix: Schema.String },
  success: Message
}) {}
class Act extends Command.Service<Act>()("nanospot/Act", {
  args: { action: RowAction, row: ResultRow, query: Schema.String },
  success: Message
}) {}
class ClearHistory extends Command.Service<ClearHistory>()("nanospot/ClearHistory", { success: Message }) {}
class ClearAppOpens extends Command.Service<ClearAppOpens>()("nanospot/ClearAppOpens", { success: Message }) {}
class ListBoard extends Command.Service<ListBoard>()("nanospot/ListBoard", {
  args: { query: Schema.String, kind: BoardKind },
  success: Message
}) {}
class ActOnEntry extends Command.Service<ActOnEntry>()("nanospot/ActOnEntry", {
  args: { action: EntryAction, id: Schema.Number, query: Schema.String },
  success: Message
}) {}
class Shell extends Command.Service<Shell>()("nanospot/Shell", {
  args: { method: Schema.Literals(["hide", "settings", "field", "expanded"]), input: Schema.Unknown },
  success: Message
}) {}

const native = Layer.mergeAll(
  Search.toLayer(request => call("search", "search", request, SearchReply).pipe(
    Effect.map(reply => Message.Searched({ query: request.query, filter: request.filter, reply })),
    Effect.catch(failed))),
  Suggested.toLayer(() => call("search", "suggested", null, Schema.Array(ResultRow)).pipe(
    Effect.map(rows => Message.SuggestedLoaded({ rows })), Effect.catch(failed))),
  Complete.toLayer(request => call("search", "completion", request, Schema.NullOr(Schema.String)).pipe(
    Effect.map(text => Message.Completed({ prefix: request.prefix, text })), Effect.catch(failed))),
  Act.toLayer(request => tell("search", "act", request).pipe(done, Effect.catch(failed))),
  ClearHistory.toLayer(() => tell("search", "clearHistory").pipe(done, Effect.catch(failed))),
  ClearAppOpens.toLayer(() => tell("search", "clearAppOpens").pipe(
    Effect.andThen(call("search", "suggested", null, Schema.Array(ResultRow))),
    Effect.map(rows => Message.SuggestedLoaded({ rows })), Effect.catch(failed))),
  ListBoard.toLayer(request => call("clipboard", "list", request, BoardReply).pipe(
    Effect.map(reply => Message.BoardLoaded({ ...request, reply })), Effect.catch(failed))),
  ActOnEntry.toLayer(request => tell("clipboard", "act", request).pipe(
    Effect.as(Message.BoardActed({ action: request.action })), Effect.catch(failed))),
  Shell.toLayer(({ method, input }) => tell("shell", method, input).pipe(done, Effect.catch(failed)))
)

const freshSearch: SearchSession = {
  query: "", filter: "all", selected: 0, reply: null, web: { query: "", items: [] }, history: null, deleting: false
}
const freshBoard: BoardSession = { query: "", kind: "all", selected: 0, reply: null, newestAtHide: null }

export const initialModel: Model = {
  mode: "search", visible: false, focused: false, retention: 300, hiddenToken: 0, index: "ready",
  newestClip: null, suggested: [], search: freshSearch, board: freshBoard
}

export function rows(model: Model): readonly ResultRow[] {
  return model.search.query === "" ? model.suggested : model.search.reply?.rows ?? []
}

function entries(model: Model): readonly ClipEntry[] {
  return model.board.reply?.entries ?? []
}

export function expanded(model: Model): boolean {
  return model.mode === "board" || model.search.query !== "" || model.suggested.length > 0
}

export function ghost(model: Model): string {
  if (model.mode === "board") {
    const { query } = model.board
    return completionGhost(query, { history: model.search.history, topHit: undefined, webFirst: undefined, deleting: false })
  }
  const { query, history, web, deleting } = model.search
  return completionGhost(query, {
    history, topHit: rows(model)[0], webFirst: web.query === query ? web.items[0] : undefined, deleting
  })
}

function fieldState(model: Model) {
  const query = model.mode === "board" ? model.board.query : model.search.query
  return { mode: model.mode, empty: query === "", completing: ghost(model) !== "" }
}

function searchFor(session: SearchSession) {
  return Search.make({
    query: session.query, filter: session.filter,
    suggestions: session.web.query === session.query ? session.web.items : []
  })
}

function refreshFor(model: Model) {
  if (model.mode === "board") return [ListBoard.make({ query: model.board.query, kind: model.board.kind })]
  return model.search.query === "" ? [Suggested.make()] : [searchFor(model.search)]
}

/** Commands that keep the Swift panel's size and key monitor in step with the model. */
function shellSync(previous: Model, next: Model) {
  const commands = []
  if (expanded(previous) !== expanded(next) || previous.mode !== next.mode) {
    commands.push(Shell.make({ method: "expanded", input: expanded(next) }))
  }
  const [before, after] = [fieldState(previous), fieldState(next)]
  if (before.mode !== after.mode || before.empty !== after.empty || before.completing !== after.completing) {
    commands.push(Shell.make({ method: "field", input: after }))
  }
  return commands
}

function typed(model: Model, query: string) {
  if (model.mode === "board") {
    const next = { ...model, board: { ...model.board, query, selected: 0 } }
    return { next, commands: refreshFor(next) }
  }
  const previous = model.search.query
  const deleting = query.length < previous.length && previous.startsWith(query)
  const next = { ...model, search: { ...model.search, query, selected: 0, history: null, deleting } }
  const commands = query === "" ? refreshFor(next) : [searchFor(next.search), Complete.make({ scope: "search", prefix: query })]
  return { next, commands }
}

function resetSessions(model: Model): Model {
  return { ...model, mode: "search", search: freshSearch, board: { ...freshBoard, newestAtHide: model.newestClip } }
}

export const Launcher = component({ name: "Launcher", model: Model, message: Message }).make({
  init: () => initialModel,
  update: {
    Typed: ($, { query }) => {
      const { next, commands } = typed($.model, query)
      return $.set(next).run(...commands, ...shellSync($.model, next))
    },
    Searched: ($, { query, filter, reply }) => {
      const { search } = $.model
      if (query !== search.query || filter !== search.filter) return $.set($.model)
      const fellBack = filter !== "all" && reply.counts[filter] === 0
      const next = { ...$.model, search: { ...search, reply, filter: fellBack ? "all" : filter,
        selected: moveSelection(search.selected, 0, reply.rows.length) } } satisfies Model
      return $.set(next).run(...(fellBack ? [searchFor(next.search)] : []), ...shellSync($.model, next))
    },
    SuggestedLoaded: ($, { rows: suggested }) => {
      const next = { ...$.model, suggested }
      return $.set(next).run(...shellSync($.model, next))
    },
    WebSuggested: ($, { query, items }) => {
      if (query !== $.model.search.query) return $.set($.model)
      const next = { ...$.model, search: { ...$.model.search, web: { query, items } } }
      return $.set(next).run(searchFor(next.search), ...shellSync($.model, next))
    },
    Completed: ($, { prefix, text }) => {
      if (prefix !== $.model.search.query) return $.set($.model)
      const next = { ...$.model, search: { ...$.model.search, history: text } }
      return $.set(next).run(...shellSync($.model, next))
    },
    BoardLoaded: ($, { query, kind, reply }) => {
      const { board, newestClip } = $.model
      if (query !== board.query || kind !== board.kind) return $.set($.model)
      const newer = newestClip !== null && board.newestAtHide !== null && newestClip > board.newestAtHide
      const index = newer ? reply.entries.findIndex(entry => entry.id === newestClip) : -1
      const selected = index >= 0 ? index : moveSelection(board.selected, 0, reply.entries.length)
      const next = { ...$.model, board: { ...board, reply, selected, newestAtHide: index >= 0 ? null : board.newestAtHide } }
      return $.set(next)
    },
    BoardActed: ($, { action }) =>
      action === "pin" || action === "delete"
        ? $.set($.model).run(ListBoard.make({ query: $.model.board.query, kind: $.model.board.kind }))
        : $.set($.model),
    Pressed: ($, { event }) => {
      const model = $.model
      const query = model.mode === "board" ? model.board.query : model.search.query
      const intent = keyIntent(model.mode, event, query)
      switch (intent._tag) {
        case "None": return $.set(model)
        case "Hide": return $.set(model).run(Shell.make({ method: "hide", input: null }))
        case "Settings": return $.set(model).run(Shell.make({ method: "settings", input: null }))
        case "ClearHistory": {
          const next = { ...model, search: { ...model.search, history: null } }
          return $.set(next).run(ClearHistory.make(), ...shellSync(model, next))
        }
        case "ClearAppOpens": return $.set(model).run(ClearAppOpens.make())
        case "Move": {
          if (model.mode === "board") {
            const selected = moveSelection(model.board.selected, intent.delta, entries(model).length)
            return $.set({ ...model, board: { ...model.board, selected } })
          }
          const selected = moveSelection(model.search.selected, intent.delta, rows(model).length)
          return $.set({ ...model, search: { ...model.search, selected } })
        }
        case "Act": {
          const row = rows(model)[model.search.selected]
          if (!row || (intent.action === "reveal" && row.kind === "web")) return $.set(model)
          return $.set(model).run(Act.make({ action: intent.action, row, query: model.search.query }))
        }
        case "OpenSuggested": {
          const row = model.suggested[intent.index]
          return row ? $.set(model).run(Act.make({ action: "open", row, query: "" })) : $.set(model)
        }
        case "Board": {
          const entry = entries(model)[model.board.selected]
          if (!entry) return $.set(model)
          return $.set(model).run(ActOnEntry.make({ action: intent.action, id: entry.id, query: model.board.query }))
        }
        case "AcceptGhost": {
          const suffix = ghost(model)
          if (suffix === "") return $.set(model)
          const { next, commands } = typed(model, query + (intent.word ? nextWord(suffix) : suffix))
          return $.set(next).run(...commands, ...shellSync(model, next))
        }
        case "PickFilter": {
          const chip = filterChips(model.search.reply?.counts ?? emptyCounts, model.index === "indexing")[intent.index]
          if (!chip) return $.set(model)
          const next = { ...model, search: { ...model.search, filter: asFilter(chip.id), selected: 0 } }
          return $.set(next).run(searchFor(next.search))
        }
        case "PickKind": {
          const kind = boardKinds[intent.index]
          if (!kind) return $.set(model)
          const next = { ...model, board: { ...model.board, kind, selected: 0 } }
          return $.set(next).run(...refreshFor(next))
        }
        case "LeaveBoard": {
          const next = { ...model, mode: "search" as const, board: freshBoard }
          return $.set(next).run(...refreshFor(next), ...shellSync(model, next))
        }
      }
    },
    Presence: ($, { event }) => {
      const model = $.model
      if (event.kind === "hidden") {
        const hidden = { ...model, visible: false, focused: false, hiddenToken: model.hiddenToken + 1,
          board: { ...model.board, newestAtHide: model.newestClip } }
        return $.set(hidden.retention > 0 ? hidden : resetSessions(hidden))
      }
      const mode = event.mode ?? "search"
      const next = { ...model, visible: true, focused: true, mode, retention: event.retention ?? model.retention }
      return $.set(next).run(...refreshFor(next), ...shellSync({ ...model, mode: model.visible ? model.mode : "board" }, next))
    },
    IndexChanged: ($, { state }) => {
      const next = { ...$.model, index: state }
      return $.set(next).run(...(next.mode === "search" && next.search.query !== "" ? [searchFor(next.search)] : []))
    },
    ClipboardChanged: ($, { id }) => {
      const next = { ...$.model, newestClip: id }
      return $.set(next).run(...(next.visible && next.mode === "board" ? refreshFor(next) : []))
    },
    Expired: ($, { token }) =>
      token === $.model.hiddenToken && !$.model.visible ? $.set(resetSessions($.model)) : $.set($.model),
    Selected: ($, { index }) =>
      $.model.mode === "board"
        ? $.set({ ...$.model, board: { ...$.model.board, selected: index } })
        : $.set({ ...$.model, search: { ...$.model.search, selected: index } }),
    Opened: ($, { index }) => {
      const model = $.model
      if (model.mode === "board") {
        const entry = entries(model)[index]
        return entry ? $.set(model).run(ActOnEntry.make({ action: "paste", id: entry.id, query: model.board.query })) : $.set(model)
      }
      const row = rows(model)[index]
      return row ? $.set(model).run(Act.make({ action: "open", row, query: model.search.query })) : $.set(model)
    },
    PickedChip: ($, { id }) => {
      const model = $.model
      if (model.mode === "board") {
        const next = { ...model, board: { ...model.board, kind: isKind(id) ? id : "all", selected: 0 } }
        return $.set(next).run(...refreshFor(next))
      }
      const next = { ...model, search: { ...model.search, filter: asFilter(id), selected: 0 } }
      return $.set(next).run(searchFor(next.search))
    },
    FooterPressed: ($, { index }) => {
      const model = $.model
      if (model.mode === "board") {
        const entry = entries(model)[model.board.selected]
        const action = (["paste", "preview", "actions"] as const)[index]
        return entry && action ? $.set(model).run(ActOnEntry.make({ action, id: entry.id, query: model.board.query })) : $.set(model)
      }
      const row = rows(model)[model.search.selected]
      const action = (["open", "reveal", "copy"] as const)[index]
      if (!row || !action || (action === "reveal" && row.kind === "web")) return $.set(model)
      return $.set(model).run(Act.make({ action, row, query: model.search.query }))
    },
    Failed: ($, { reason }) => {
      console.error(`Nanospot: ${reason}`)
      return $.set($.model)
    },
    Done: $ => $.set($.model)
  },
  subscriptions: ({ model }) => [
    Subscription.make("presence", listen("shell", "presence", null, PresenceEvent).pipe(
      Stream.map(event => Message.Presence({ event })))),
    Subscription.make("keys", listen("shell", "keys", null, KeyEvent).pipe(
      Stream.map(event => Message.Pressed({ event })))),
    Subscription.make("index", listen("search", "index", null, IndexState).pipe(
      Stream.map(state => Message.IndexChanged({ state })))),
    Subscription.make("clipboard", listen("clipboard", "changes", null, Schema.Number).pipe(
      Stream.map(id => Message.ClipboardChanged({ id })))),
    model.visible && model.mode === "search" && wantsWebSuggestions(model.search.query) &&
      Subscription.make("web", model.search.query, query =>
        Stream.fromEffect(Effect.sleep("150 millis")).pipe(
          Stream.flatMap(() => listen("web", "suggest", { query }, Schema.Array(Schema.String))),
          Stream.map(items => Message.WebSuggested({ query, items })))),
    !model.visible && model.retention > 0 &&
      Subscription.make("expire", model.hiddenToken, token =>
        Stream.fromEffect(Effect.sleep(`${model.retention} seconds`)).pipe(Stream.as(Message.Expired({ token }))))
  ],
  view: (h, model) => {
    const board = model.mode === "board"
    const query = board ? model.board.query : model.search.query
    const field = h.field
      .prop("value", query)
      .prop("placeholder", board ? "Filter clipboard" : "Nanospot")
      .prop("accessibilityLabel", board ? "Filter clipboard" : "Search")
      .prop("plain", true)
      .prop("fontSize", 24)
      .prop("focused", model.focused)
      .on("change", text => Message.Typed({ query: text }))
    const bar = SearchBar<Message>(
      { mode: model.mode, query, ghost: ghost(model), keyChip: board ? "⌥⇧ C" : "⌥ Space" },
      () => Message.Typed({ query: "" })
    ).children(field)
    if (!expanded(model)) return Panel<Message>({ mode: model.mode, expanded: false }).children(bar)
    const well = board
      ? boardWell(model, (list, inspector) => h.row.children(list, inspector))
      : searchWell(model)
    return Panel<Message>({ mode: model.mode, expanded: true }).children(bar, ...well)
  }
}).pipe(Component.provide(native))

const emptyCounts = { all: 0, apps: 0, files: 0, folders: 0, pdfs: 0, images: 0, documents: 0 }

const nouns: Record<SearchFilter, string> = {
  all: "results", apps: "apps", files: "files", folders: "folders", pdfs: "PDFs", images: "images", documents: "documents"
}

function searchWell(model: Model) {
  const { query, filter, selected, reply } = model.search
  const list = rows(model)
  const chips = query === "" ? [] : filterChips(reply?.counts ?? emptyCounts, model.index === "indexing")
  const filterBar = FilterBar({ title: query === "" ? "Suggestions" : "", chips, selected: filter },
    id => Message.PickedChip({ id }))
  const body = list.length > 0
    ? ResultList({ rows: list, selected, topHit: query !== "" && filter === "all", shortcuts: query === "" },
      event => "open" in event ? Message.Opened({ index: event.open }) : Message.Selected({ index: event.select }))
    : EmptyState(emptyMessage(model))
  const row = list[selected]
  const footer = Footer({
    summary: resultSummary(list.length),
    chips: [
      { label: "Open", key: "↵", enabled: row !== undefined },
      { label: "Show in Finder", key: "⌘↵", enabled: row !== undefined && row.kind !== "web" },
      { label: "Copy", key: "⌘C", enabled: row !== undefined }
    ]
  }, index => Message.FooterPressed({ index }))
  return [filterBar, body, footer]
}

function emptyMessage(model: Model) {
  const { query, filter, reply } = model.search
  if (reply?.error) return { title: `Could not search for "${query}"`, detail: reply.error }
  if (model.index === "indexing") return { title: "Indexing your files…", detail: "Press ⌘1 to search everything." }
  if (model.index === "missing" && filter !== "apps") {
    return { title: "No File Index yet", detail: "Grant Full Disk Access so Nanospot can index your files." }
  }
  return { title: `No ${nouns[filter]} match "${query}"`, detail: "" }
}

const isFilter = Schema.is(SearchFilter)
const isKind = Schema.is(BoardKind)
function asFilter(id: string): SearchFilter {
  return isFilter(id) ? id : "all"
}

function boardWell<V>(model: Model, split: (list: ReturnType<typeof BoardList<Message>>, inspector: ReturnType<typeof BoardInspector<Message>>) => V) {
  const { kind, selected, reply } = model.board
  const list = entries(model)
  const filterBar = FilterBar({ title: "", chips: kindChips(reply?.counts ?? { all: 0, text: 0, files: 0, images: 0 }), selected: kind },
    id => Message.PickedChip({ id }))
  const entry = list[selected]
  const footer = Footer({
    summary: `${list.length} ${list.length === 1 ? "entry" : "entries"}`,
    chips: [
      { label: reply?.pasteLabel ?? "Copy", key: "↵", enabled: entry !== undefined },
      { label: "Preview", key: "Space", enabled: entry !== undefined },
      { label: "Actions", key: "⌘K", enabled: entry !== undefined }
    ]
  }, index => Message.FooterPressed({ index }))
  return [filterBar, split(
    BoardList<Message>({ entries: list, selected },
      event => "open" in event ? Message.Opened({ index: event.open }) : Message.Selected({ index: event.select })),
    BoardInspector<Message>({ id: entry?.id ?? null })
  ), footer] as const
}
