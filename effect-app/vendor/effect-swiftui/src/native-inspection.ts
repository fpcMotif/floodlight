import type * as Component from "@effect/ui/Component"
import type * as Effect from "effect/Effect"
import type { Bridge, NativeNode } from "./swiftui.js"

export type Outcome = { _tag: "Updated" | "Failed"; seq: number } | { _tag: "Ignored"; reason: string } | { _tag: "Unknown" }

// These are the live hooks used by upstream BrowserHost.controlledInstance. Renderer.Root
// doesn't declare them. Keep the pin-sensitive shape here, feature-detect it, and never
// import private modules, synthesize a child send, or silently dispatch to its parent.
interface Instance {
  readonly path: string
  readonly component: Component.Any
  readonly closed: boolean
  readonly rendered?: RenderRecord
  readonly at?: RenderRecord
}
interface RenderRecord {
  readonly inst: Instance
  readonly v: { _tag: string; tag?: string; text?: string; props?: Record<string, unknown>; owned?: readonly { owner: Instance }[] }
  readonly node?: NativeNode
  readonly kids?: readonly RenderRecord[]
}
export interface LiveRoot {
  readonly instance: Instance
  readonly session: string
  find(id: number): Instance | undefined
  numberOf(instance: Instance): number | undefined
  dispatch(instance: Instance, message: unknown): Effect.Effect<Outcome>
}
export function liveRoot(root: object): LiveRoot | undefined {
  return "find" in root && typeof root.find === "function" && "dispatch" in root && typeof root.dispatch === "function" &&
    "numberOf" in root && typeof root.numberOf === "function" && "instance" in root && root.instance != null
    ? root as LiveRoot : undefined
}

type Display =
  | { kind: "stack" | "row"; children: Display[] }
  | { kind: "button" | "label" | "text" | "slider"; value: string }
  | { kind: "checkbox"; value: string; checked: boolean }
export type Match = { tag: string; instance: number; path: string; component: string }
export interface InspectionBridge {
  __suDevToolsMatch(node: NativeNode, key: string, value: string): boolean
  __suDevToolsObserve(pick: ((contains: (node: NativeNode) => boolean) => boolean) | null, resume: (() => void) | null): void
  __suDevToolsPreview(node: NativeNode | null, seq: number): boolean
}

// Only placed records: a parked child, an unmounted instance at the same path and the
// inspector's own painted copy must not be attributed to the live application.
function visit(rec: RenderRecord | undefined, f: (rec: RenderRecord, owner: Instance, tag: string) => boolean): void {
  if (!rec) return
  if (rec.node !== undefined) {
    const owners = rec.v.owned
    const owner = owners?.length ? owners.reduce((a, b) => a.path.length <= b.owner.path.length ? a : b.owner, owners[0]!.owner) : rec.inst
    if (!f(rec, owner, rec.v.tag ?? "text")) return
  }
  if (rec.kids) for (const kid of rec.kids) visit(kid, f)
  else if (rec.v._tag === "Child" && rec.inst.at === rec) visit(rec.inst.rendered, f)
}

export function findNative(root: LiveRoot, bridge: InspectionBridge, selector: string) {
  const key = selector.startsWith("#") ? "id" : selector.startsWith("label=") ? "label" : selector.startsWith("text=") ? "text" : "tag"
  const value = key === "id" ? selector.slice(1) : key === "tag" ? selector : selector.slice(key.length + 1)
  if (!value || key === "tag" && value !== "*" && !/^[a-zA-Z][\w:-]*$/.test(value)) {
    throw new Error("SwiftUI selectors: tag, *, #identifier, label=exact or text=exact. CSS is not available.")
  }
  const matches: (Match & { index: number })[] = []
  let total = 0
  visit(root.instance.rendered, (rec, owner, tag) => {
    if (key === "text" && tag !== "button" && tag !== "checkbox" && tag !== "label" && tag !== "text") return true
    if ((key !== "tag" || value === "*" || value === tag) && bridge.__suDevToolsMatch(rec.node!, key, value)) {
      const id = root.numberOf(owner)
      if (id !== undefined && total++ < 20) matches.push({ index: total - 1, tag, instance: id, path: owner.path, component: owner.component.definition.name })
    }
    return true
  })
  return { total, matches }
}
export function pickNative(root: LiveRoot, contains: (node: NativeNode) => boolean) {
  let found: Match | undefined
  visit(root.instance.rendered, (rec, owner, tag) => {
    if (!contains(rec.node!)) return false
    const instance = root.numberOf(owner)
    if (instance !== undefined) found = { tag, instance, path: owner.path, component: owner.component.definition.name }
    return true
  })
  return found
}

// A semantic drawing of a committed render, not an image or a replay of messages. Keep
// no closures/models/native objects; in particular never save an edit buffer or custom
// view props. Unknown widgets are reported as skipped rather than executing their code.
export function visualHistory(bridge: Bridge & InspectionBridge) {
  const entries = new Map<number, { json: string; skipped: string[]; size: number }>()
  let bytes = 0
  function capture(root: LiveRoot, seq: number) {
    if (root.instance.closed || entries.has(seq)) return
    const skipped = new Set<string>()
    let nodes = 0, units = 0
    const displays = (rec: RenderRecord | undefined, output: Display[]) => {
      if (!rec || nodes > 2048 || units > 32_768) return
      if (!rec.node) {
        if (rec.kids) for (const kid of rec.kids) displays(kid, output)
        else if (rec.v._tag === "Child" && rec.inst.at === rec) displays(rec.inst.rendered, output)
        return
      }
      ++nodes
      const kind = rec.v.tag ?? "text", props = rec.v.props
      let display: Display
      switch (kind) {
        case "row": case "stack": {
          const children: Display[] = []
          for (const kid of rec.kids ?? []) displays(kid, children)
          display = { kind, children }
          break
        }
        case "button": display = { kind, value: String(props?.title ?? "") }; break
        case "checkbox": display = { kind, value: String(props?.title ?? ""), checked: props?.checked === true }; break
        case "slider": display = { kind, value: String(props?.value ?? 0) }; break
        case "label": case "text": display = { kind, value: String(rec.v.text ?? props?.value ?? "") }; break
        default:
          skipped.add(rec.inst.path)
          display = { kind: "label", value: `[${kind} not painted]` }
          break
      }
      units += "value" in display ? display.value.length : 0
      output.push(display)
      if (kind.startsWith("custom:") && rec.kids) for (const kid of rec.kids) displays(kid, output)
    }
    const elements: Display[] = []
    displays(root.instance.rendered, elements)
    if (nodes > 2048 || units > 32_768 || !elements.length) return
    const json = JSON.stringify(elements), size = json.length * 2 + [...skipped].reduce((n, path) => n + path.length * 2, 0)
    if (size > 128 * 1024) return
    entries.set(seq, { json, skipped: [...skipped], size })
    bytes += size
    for (const [key, entry] of entries) {
      if (entries.size <= 64 && bytes <= 1024 * 1024) break
      entries.delete(key); bytes -= entry.size
    }
  }
  function draw(item: Display): NativeNode {
    const node = bridge.__suCreate(item.kind, "value" in item ? item.value : "")
    if (item.kind === "slider") bridge.__suSet(node, "value", item.value)
    if (item.kind === "checkbox") bridge.__suSet(node, "checked", String(item.checked))
    if ("children" in item) for (const child of item.children) bridge.__suInsert(node, draw(child), null)
    return node
  }
  return { capture, show(seq: number) {
    const entry = entries.get(seq)
    if (!entry) throw new Error(`No retained native render committed at #${seq}; intermediate or oversized renders cannot be shown.`)
    const wrapper = draw({ kind: "stack", children: JSON.parse(entry.json) })
    if (!bridge.__suDevToolsPreview(wrapper, seq)) throw new Error("The SwiftUI surface is not visible in a window.")
    return { fellBack: [], fallbacks: [], skipped: entry.skipped }
  }, resume() { bridge.__suDevToolsPreview(null, 0) } }
}
