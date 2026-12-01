import "./runtime.js"
import * as Component from "@effect/ui/Component"
import * as Renderer from "@effect/ui/Renderer"
import * as View from "@effect/ui/View"
import * as Cause from "effect/Cause"
import * as Context from "effect/Context"
import * as Effect from "effect/Effect"
import * as Exit from "effect/Exit"
import * as Fiber from "effect/Fiber"
import * as Scope from "effect/Scope"
import { type DevToolsBridge, hasDevTools, withDevTools } from "./devtools.js"

/** JavaScriptCore exports native objects, not indexes into a node registry. */
export interface NativeNode { readonly _nativeNode: unique symbol }
type CustomKind = `custom:${string}`
type Kind = "root" | "text" | keyof Tags<never> | CustomKind

function isCustom(tag: string): tag is CustomKind {
  return tag.startsWith("custom:")
}

export interface Bridge extends Partial<DevToolsBridge> {
  readonly __suRoot: NativeNode
  __suCreate(kind: Kind, value: string): NativeNode
  __suInsert(parent: NativeNode, node: NativeNode, before: NativeNode | null): void
  __suRemove(node: NativeNode): void
  __suSet(node: NativeNode, key: string, value: string): void
  __suOnClose?(release: () => Promise<void>): () => void
  __suListen(node: NativeNode, callback: ((payload?: unknown, extra?: true | string) => boolean | void) | null): void
}

export class SwiftUI extends Context.Service<SwiftUI, Bridge>()("effect-swiftui/SwiftUI") {}

interface Control<Msg, Props, Events> extends View.ElementBuilder<Msg, never, Events, NativeNode> {
  prop<K extends keyof Props & string>(key: K, value: Props[K]): this
  prop(key: "accessibilityIdentifier", value: string): this
}
interface Layout<Msg> extends View.ContainerBuilder<Msg, never, {}, NativeNode> {
  prop(key: "accessibilityIdentifier", value: string): this
}
const shortcutKeys = [
  "return", "escape", "space", "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
  "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
  "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z"
] as const
const shortcutModifiers = ["command", "option", "control", "shift"] as const
export type KeyboardShortcut = {
  readonly key: typeof shortcutKeys[number]
  readonly modifiers?: readonly (typeof shortcutModifiers[number])[]
}
type FocusProps = { focused: boolean }
type ButtonProps = FocusProps & { title: string; keyboardShortcut: KeyboardShortcut }
type FieldProps = FocusProps & {
  value: string
  placeholder: string
  accessibilityLabel: string
  fontSize: number
  plain: boolean
}
/** Editing commands a field reports instead of handling them itself. */
export type FieldKey = "up" | "down" | "escape" | "tab" | "backtab"
const fieldKeys: readonly FieldKey[] = ["up", "down", "escape", "tab", "backtab"]
const fieldEvents = ["change", "submit", "key"] as const
function isFieldKey(value: unknown): value is FieldKey {
  return fieldKeys.some(key => key === value)
}

function encodeShortcut(value: unknown): string {
  if (value === undefined) return ""
  if (value === null || typeof value !== "object" || !("key" in value) ||
      !shortcutKeys.some(key => key === value.key)) {
    throw new TypeError("SwiftUI: shortcut key must be a lowercase letter, digit, return, escape, or space")
  }
  const modifiers = "modifiers" in value ? value.modifiers : undefined
  if (modifiers !== undefined && (!Array.isArray(modifiers) ||
      !modifiers.every(m => shortcutModifiers.some(valid => valid === m)))) {
    throw new TypeError("SwiftUI: shortcut modifiers must be command, option, control, or shift")
  }
  return JSON.stringify({ key: value.key, modifiers: modifiers ?? [] })
}

type Tags<Msg> = {
  readonly stack: Layout<Msg>
  readonly row: Layout<Msg>
  readonly button: Control<Msg, ButtonProps, { press: undefined }>
  readonly checkbox: Control<Msg, ButtonProps & { checked: boolean }, { change: boolean }>
  readonly slider: Control<Msg, FocusProps & { value: number; accessibilityLabel: string }, { change: number }>
  readonly label: Control<Msg, { value: string }, {}>
  readonly field: Control<Msg, FieldProps, { change: string; submit: undefined; key: FieldKey }>
}
export interface Elements extends View.Elements {
  readonly Tags: Tags<this["Msg"]>
  readonly Host: SwiftUI
}
export const vocabulary: View.Vocabulary<Elements> = {
  name: "swiftui",
  tags: {
    stack: new View.ContainerBuilder("stack"),
    row: new View.ContainerBuilder("row"),
    button: new View.ElementBuilder("button"),
    checkbox: new View.ElementBuilder("checkbox"),
    slider: new View.ElementBuilder("slider"),
    label: new View.ElementBuilder("label"),
    field: new View.ElementBuilder("field")
  },
  textParents: ["stack", "row"]
}
/** Defines an Effect UI component with the SwiftUI element and event vocabulary. */
export const component = Component.withElements(vocabulary)

/** A leaf supplied by the embedding app. Props and native events must be JSON values. */
export function defineNativeView<Props, Event = never>(name: string) {
  if (!name) throw new Error("SwiftUI: a custom view needs a name")
  const base = new View.ElementBuilder<never, never, { event: Event }, NativeNode>(`custom:${name}`)
  return <Msg = never>(props: Props, onEvent?: (event: Event) => Msg | undefined) => {
    const view: Control<Msg, { props: Props }, { event: Event }> = base.prop("props", props)
    return onEvent === undefined ? view : view.on("event", onEvent)
  }
}

/** A native layout whose child views and their lifetimes belong to the Effect renderer. */
export function defineNativeContainer<Props, Event = never>(name: string) {
  if (!name) throw new Error("SwiftUI: a custom container needs a name")
  const base = new View.ContainerBuilder<never, never, { event: Event }, NativeNode>(`custom:${name}`)
  return <Msg = never>(props: Props, onEvent?: (event: Event) => Msg | undefined) => {
    const view: View.ContainerBuilder<Msg, never, { event: Event }, NativeNode> = base.prop("props", props)
    return onEvent === undefined ? view : view.on("event", onEvent)
  }
}

function encodeProps(kind: CustomKind, props: unknown): string {
  return JSON.stringify(props, function(key, value: unknown) {
    // stringify runs toJSON before the replacer. Only accept the original data value.
    if (Object.getOwnPropertyDescriptor(this, key)?.value === value) {
      if (value === null || typeof value === "boolean" || typeof value === "string" ||
        typeof value === "number" && Number.isFinite(value)) return value
      if (Array.isArray(value)) {
        // Dense indices plus length; reject extra fields that JSON would omit.
        if (Reflect.ownKeys(value).length === value.length + 1) return value
      } else if (typeof value === "object") {
        const proto = Object.getPrototypeOf(value)
        if ((proto === null || proto === Object.prototype) &&
          Reflect.ownKeys(value).length === Object.keys(value).length) return value
      }
    }
    throw new TypeError(`SwiftUI: 'props' on <${kind}> must be plain JSON data`)
  })
}

type State = {
  kind: Kind
  children: NativeNode[]
  parent?: NativeNode
  listening: boolean
  send?: (payload?: unknown) => void
  fieldSends?: Partial<Record<typeof fieldEvents[number], (payload?: unknown) => void>>
  wanted?: boolean | number | string
  actual?: boolean | number | string
}

function isNormalized(value: unknown): value is number {
  return typeof value === "number" && value >= 0 && value <= 1
}

/** Build one host per native root; all hierarchy mutations go through it. */
export function makeHost(bridge: Bridge): Renderer.Host<NativeNode> {
  const states = new WeakMap<NativeNode, State>()
  function register(native: NativeNode, kind: Kind) {
    states.set(native, { kind, children: [], listening: false })
    return native
  }
  register(bridge.__suRoot, "root")
  function state(node: NativeNode) {
    const s = states.get(node)
    if (!s) throw new Error("SwiftUI: node belongs to a different host")
    return s
  }
  function unlink(node: NativeNode, s: State) {
    if (!s.parent) return
    const siblings = state(s.parent).children
    siblings.splice(siblings.indexOf(node), 1)
    delete s.parent
  }
  function writeControl(node: NativeNode, s: State, value: boolean | number | string) {
    if (s.actual === value) return
    bridge.__suSet(node, s.kind === "checkbox" ? "checked" : "value", String(value))
    s.actual = value
  }
  function adopt(node: NativeNode, s: State, payload: boolean | number | string, send?: (payload: unknown) => void) {
    s.actual = payload
    try {
      send?.(payload)
    } finally {
      // Let the renderer's queued patch adopt the input before restoring a rejected edit.
      if (s.wanted !== undefined && s.wanted !== s.actual) queueMicrotask(() => {
        if (s.listening && s.wanted !== undefined) writeControl(node, s, s.wanted)
      })
    }
  }
  function updateListener(node: NativeNode, s: State) {
    const listen = s.send !== undefined || s.fieldSends !== undefined || s.wanted !== undefined
    if (s.listening === listen) return
    bridge.__suListen(node, !listen ? null : (payload, direct) => {
      if (s.kind === "field") {
        if (direct === "change") {
          if (typeof payload !== "string") throw new TypeError("SwiftUI: field change takes a string")
          adopt(node, s, payload, s.fieldSends?.change)
          return true
        }
        if (direct === "submit") {
          const send = s.fieldSends?.submit
          send?.()
          return send !== undefined
        }
        if (direct === "key") {
          if (!isFieldKey(payload)) throw new TypeError("SwiftUI: invalid field key")
          const send = s.fieldSends?.key
          send?.(payload)
          return send !== undefined
        }
        throw new TypeError("SwiftUI: invalid field event")
      }
      if (isCustom(s.kind)) {
        if (direct === true) {
          s.send?.(payload)
          return
        }
        if (typeof payload !== "string") throw new TypeError(`SwiftUI: expected a JSON event from <${s.kind}>`)
        s.send?.(JSON.parse(payload))
        return
      }
      if (s.kind === "button") {
        if (payload !== undefined) throw new TypeError("SwiftUI: button press takes no payload")
        s.send?.()
        return
      }
      if (!(s.kind === "checkbox" && typeof payload === "boolean" || s.kind === "slider" && isNormalized(payload))) {
        throw new TypeError(`SwiftUI: invalid change payload on <${s.kind}>`)
      }
      adopt(node, s, payload, s.send)
    })
    s.listening = listen
    if (!listen) delete s.actual
  }
  function clearListeners(node: NativeNode) {
    const s = state(node)
    delete s.send
    delete s.fieldSends
    if (s.listening) {
      bridge.__suListen(node, null)
      s.listening = false
    }
    for (const child of s.children) clearListeners(child)
  }
  return {
    elements: [vocabulary.name], controlled: new Set(["checked", "value"]), runsMounts: true,
    createElement(tag) {
      if (!isCustom(tag) && tag !== "stack" && tag !== "row" && tag !== "button" && tag !== "checkbox" && tag !== "slider" &&
        tag !== "label" && tag !== "field") {
        throw new Error(`SwiftUI: unsupported element <${tag}>`)
      }
      return register(bridge.__suCreate(tag, ""), tag)
    },
    createText: value => register(bridge.__suCreate("text", value), "text"),
    setText(node, value) {
      if (state(node).kind !== "text") throw new Error("SwiftUI: expected a text node")
      bridge.__suSet(node, "value", value)
    },
    setAttr(node, key) {
      throw new Error(`SwiftUI: <${state(node).kind}> does not support attribute '${key}'; use prop()`)
    },
    setProp(node, key, value) {
      const s = state(node), { kind } = s
      if (isCustom(kind) && key === "props") {
        bridge.__suSet(node, key, encodeProps(kind, value))
        return
      }
      if ((kind === "button" || kind === "checkbox") && key === "keyboardShortcut") {
        bridge.__suSet(node, key, encodeShortcut(value))
        return
      }
      if ((kind === "button" || kind === "checkbox" || kind === "slider" || kind === "field") && key === "focused" ||
        kind === "field" && key === "plain") {
        if (value !== undefined && typeof value !== "boolean") throw new TypeError(`SwiftUI: '${key}' must be a boolean`)
        bridge.__suSet(node, key, value ? "true" : "false")
        return
      }
      if (kind === "field" && key === "fontSize") {
        if (value !== undefined && !(typeof value === "number" && Number.isFinite(value) && value > 0)) {
          throw new TypeError("SwiftUI: 'fontSize' must be a positive number")
        }
        bridge.__suSet(node, key, String(value ?? 0))
        return
      }
      if ((kind === "checkbox" && key === "checked") || ((kind === "slider" || kind === "field") && key === "value")) {
        if (value === undefined) {
          delete s.wanted
        } else if (kind === "checkbox" && typeof value === "boolean" || kind === "slider" && isNormalized(value) ||
          kind === "field" && typeof value === "string") {
          s.wanted = value
        } else {
          throw new TypeError(`SwiftUI: '${key}' must be ${
            kind === "checkbox" ? "a boolean" : kind === "field" ? "a string" : "a number in [0, 1]"}`)
        }
        writeControl(node, s, s.wanted ?? (kind === "checkbox" ? false : kind === "field" ? "" : 0))
        updateListener(node, s)
        return
      }
      if (!(key === "accessibilityIdentifier" || (kind === "button" || kind === "checkbox") && key === "title" ||
        kind === "label" && key === "value" || (kind === "slider" || kind === "field") && key === "accessibilityLabel" ||
        kind === "field" && key === "placeholder")) {
        throw new Error(`SwiftUI: unsupported property '${key}' on <${kind}>`)
      }
      if (value !== undefined && typeof value !== "string") {
        throw new TypeError(`SwiftUI: '${key}' must be a string`)
      }
      bridge.__suSet(node, key, value ?? "")
    },
    insertBefore(parent, node, before) {
      const p = state(parent), s = state(node)
      if (p.kind !== "root" && p.kind !== "stack" && p.kind !== "row" && !isCustom(p.kind)) throw new Error(`SwiftUI: <${p.kind}> cannot contain children`)
      if (before && state(before).parent !== parent) throw new Error("SwiftUI: insertion reference is not a child of the parent")
      if (before === node) return
      if (s.kind === "root") throw new Error("SwiftUI: cannot insert the root")
      for (let ancestor: NativeNode | undefined = parent; ancestor; ancestor = state(ancestor).parent) {
        if (ancestor === node) throw new Error("SwiftUI: cannot insert an ancestor into its descendant")
      }
      bridge.__suInsert(parent, node, before ?? null)
      unlink(node, s)
      p.children.splice(before ? p.children.indexOf(before) : p.children.length, 0, node)
      s.parent = parent
    },
    remove(node) {
      const s = state(node)
      if (s.kind === "root") throw new Error("SwiftUI: cannot remove the root")
      clearListeners(node)
      bridge.__suRemove(node)
      unlink(node, s)
    },
    parentOf: node => state(node).parent,
    nextOf(node) {
      const parent = state(node).parent
      if (!parent) return undefined
      const siblings = state(parent).children
      return siblings[siblings.indexOf(node) + 1]
    },
    setEvents(node, handlers, dispatch, options) {
      const s = state(node)
      if (s.kind === "field") {
        const sends: NonNullable<State["fieldSends"]> = {}
        for (const name in handlers) {
          const event = fieldEvents.find(valid => valid === name)
          if (event === undefined) throw new Error(`SwiftUI: unsupported '${name}' event on <field>`)
          if (options[name]?.preventDefault) throw new Error(`SwiftUI: field ${name} is not cancellable`)
          const handler = handlers[name]
          if (handler !== undefined) sends[event] = payload => { dispatch(event, handler, payload) }
        }
        if (Object.keys(sends).length) s.fieldSends = sends
        else delete s.fieldSends
        updateListener(node, s)
        return
      }
      const event = isCustom(s.kind) ? "event" : s.kind === "button" ? "press" :
        s.kind === "checkbox" || s.kind === "slider" ? "change" : undefined
      for (const name in handlers) {
        if (name !== event) throw new Error(`SwiftUI: unsupported '${name}' event on <${s.kind}>`)
        if (options[name]?.preventDefault) throw new Error(`SwiftUI: ${s.kind} ${name} is not cancellable`)
      }
      const handler = event === undefined ? undefined : handlers[event]
      if (event !== undefined && handler !== undefined) s.send = payload => { dispatch(event, handler, payload) }
      else delete s.send
      updateListener(node, s)
    }
  }
}

function renderRoot<Name extends string, Props, Model, Msg, Events, R>(
  bridge: Bridge,
  root: Component.Members<Name, Props, Model, Msg, Events, R, Elements, any>,
  props: NoInfer<Props>
) {
  const run = (commit?: () => void) => {
    const host = makeHost(bridge)
    return Renderer.mount(root, props, bridge.__suRoot, {
      fallback: (failure, h) => h.label.prop("value",
        `EffectSwiftUI: ${root.definition.name} failed\n${String(Cause.squash(failure.cause))}`)
    }).pipe(
      Effect.provideService(Renderer.Renderer, { host: commit ? { ...host, commit } : host }),
      Effect.provideService(SwiftUI, bridge)
    )
  }
  return hasDevTools(bridge) ? withDevTools(bridge, run) : run()
}

/** The caller's scope or the native surface can end this mount, but neither owns the other's resources. */
export function mount<Name extends string, Props, Model, Msg, Events, R>(
  bridge: Bridge,
  root: Component.Members<Name, Props, Model, Msg, Events, R, Elements, any>,
  props: NoInfer<Props>
) {
  const tree = renderRoot(bridge, root, props)
  const onClose = bridge.__suOnClose
  if (!onClose) return tree
  return Effect.gen(function*() {
    const scope = Scope.makeUnsafe()
    let reason: Exit.Exit<unknown, unknown> = Exit.void
    // Closing an already-closing Scope is a no-op. Both owners must join the first release.
    const release = yield* Effect.cached(Effect.suspend(() => Scope.close(scope, reason)))
    yield* Effect.acquireRelease(
      Effect.sync(() => onClose(() => Effect.runPromise(release))),
      (unsubscribe, exit) => {
        reason = exit
        return Effect.ensuring(release, Effect.sync(unsubscribe))
      }
    )
    return yield* Scope.provide(tree, scope)
  })
}

/**
 * Mounts a root in the current EffectSwiftUISurface and replaces its previous root.
 * The returned stop function resolves after the root's scoped resources have been released.
 * Provide application-specific services on the component or use scoped `mount`.
 */
export function start<Name extends string, Props, Model, Msg, Events>(
  root: Component.Members<Name, Props, Model, Msg, Events, SwiftUI | Renderer.Renderer | Scope.Scope, Elements, any>,
  props: NoInfer<Props>
): () => Promise<void> {
  const bridge = globalThis as typeof globalThis & Bridge & { __suUnmount?: () => Promise<void> | void }
  if (!bridge.__suRoot) throw new Error("effect-swiftui: start() requires an EffectSwiftUISurface")
  const previous = bridge.__suUnmount?.()
  const lifetime = Effect.scoped(Effect.andThen(renderRoot(bridge, root, props), Effect.never))
  // Even a replacement cancelled before it mounts must wait for its predecessor's release.
  const fiber = Effect.runFork(previous === undefined ? lifetime :
    Effect.andThen(Effect.uninterruptible(Effect.promise(() => previous)), lifetime))
  const exit = fiber.pollUnsafe()
  if (exit?._tag === "Failure") throw Cause.squash(exit.cause)
  fiber.addObserver(exit => {
    if (exit._tag === "Failure" && !Cause.hasInterruptsOnly(exit.cause)) console.error(Cause.pretty(exit.cause))
  })
  let closing: Promise<void> | undefined
  const unmount = () => closing ??= Effect.runPromise(Fiber.interrupt(fiber)).finally(() => {
    if (bridge.__suUnmount === unmount) delete bridge.__suUnmount
  })
  bridge.__suUnmount = unmount
  return unmount
}
