import JavaScriptCore
import SwiftUI

// Script may retain node identity, but cannot invoke the model's native methods.
@objc private protocol EffectSwiftUINodeExport: JSExport {}

@MainActor @Observable
final class NativeNode: NSObject, EffectSwiftUINodeExport {
    let kind: String
    let registration: NativeViewRegistration?
    @ObservationIgnored fileprivate weak var runtime: EffectSwiftUIRuntime?
    @ObservationIgnored fileprivate(set) weak var parent: NativeNode?
    fileprivate(set) var children: [NativeNode] = []
    fileprivate(set) var text: String
    fileprivate(set) var checked = false
    fileprivate(set) var value = 0.0
    fileprivate(set) var controlLabel = ""
    fileprivate(set) var placeholder = ""
    fileprivate(set) var fontSize = 0.0
    fileprivate(set) var plain = false
    fileprivate(set) var accessibilityIdentifier = ""
    fileprivate(set) var shortcut: KeyboardShortcut?
    fileprivate(set) var wantsFocus = false
    fileprivate(set) var focusRevision: UInt = 0
    fileprivate(set) var customContent: NativeViewRegistration.ContentBuilder?

    fileprivate init(_ kind: String, text: String = "", registration: NativeViewRegistration? = nil) {
        self.kind = kind
        self.text = text
        self.registration = registration
    }

    func press() { runtime?.send(self, []) }

    func change(checked: Bool) {
        guard let runtime, runtime.acceptsInput else { return }
        self.checked = checked
        runtime.send(self, [checked])
    }

    func change(value: Double) {
        guard let runtime, runtime.acceptsInput else { return }
        self.value = value
        runtime.send(self, [value])
    }

    func change(text: String) {
        guard let runtime, runtime.acceptsInput else { return }
        self.text = text
        runtime.send(self, [text, "change"])
    }

    /// Returns whether the field's script handled `name`, so the native editor can fall back to its default.
    func fieldEvent(_ name: String, _ payload: String? = nil) -> Bool {
        guard let runtime else { return false }
        return runtime.call(self, [payload ?? NSNull(), name])
    }

    func applyFocusRequest(_ setFocused: (Bool) -> Void) {
        guard focusRevision != 0 else { return }
        if wantsFocus {
            guard let runtime, runtime.pendingFocus === self else { return }
            runtime.pendingFocus = nil
        }
        setFocused(wantsFocus)
    }

    fileprivate func detach() {
        guard let parent else { return }
        if let index = parent.children.firstIndex(of: self) { parent.children.remove(at: index) }
        self.parent = nil
    }
}

struct ScriptFailure: LocalizedError {
    let message: String
    weak var closingRuntime: EffectSwiftUIRuntime?
    var errorDescription: String? { message }
}

private func bridgeError(_ message: String) {
    guard let context = JSContext.current() else { return }
    context.exception = JSValue(newErrorFromMessage: message, in: context)
}

@MainActor
final class EffectSwiftUIRuntime {
    let root = NativeNode("root")
    fileprivate weak var pendingFocus: NativeNode?
    private var context: JSContext?
    private var closeSurface: JSValue?
    // A disappearing surface or throwing initializer can drop the last external owner.
    private var closingOwner: EffectSwiftUIRuntime?
    private var closeCompletions: [() -> Void] = []
    #if DEBUG
    private var devTools = SwiftUIDevTools()
    private(set) var inspector: NativeInspector?
    #endif
    fileprivate var acceptsInput: Bool {
        #if DEBUG
        if inspector?.blocksInput == true { return false }
        #endif
        return context != nil && closingOwner == nil
    }
    private var lastException: String?
    // A JSValue retains its context; never put callbacks on nodes exported into that context.
    private var listeners: [NativeNode: JSValue] = [:]
    private var customNodes: Set<NativeNode> = []
    private var nextTimer = 0
    private var timers: [Int: (source: DispatchSourceTimer, callback: JSValue)] = [:]

    private let services = NativeServiceBridge()

    init(script: String, registrations: [NativeViewRegistration] = [], services: [NativeAppService] = []) throws {
        var byName: [String: NativeViewRegistration] = [:]
        for registration in registrations {
            guard !registration.name.isEmpty else { throw ScriptFailure(message: "Empty SwiftUI registration name") }
            guard byName.updateValue(registration, forKey: registration.name) == nil else {
                throw ScriptFailure(message: "Duplicate SwiftUI registration: \(registration.name)")
            }
        }
        guard let context = JSContext() else { throw ScriptFailure(message: "Cannot create JavaScriptCore context") }
        self.context = context
        root.runtime = self
        context.exceptionHandler = { [weak self] _, error in
            let message = error?.toString() ?? "Unknown JavaScript exception"
            self?.lastException = message
            NSLog("EffectSwiftUI: %@", message)
        }
        installBridge(in: context, registrations: byName)
        do { try self.services.install(services, in: context) }
        catch { lastException = error.localizedDescription }
        closeSurface = context.evaluateScript(Self.bootstrap)
        if lastException == nil { context.evaluateScript(script) }
        if let lastException {
            close()
            throw ScriptFailure(message: lastException, closingRuntime: self)
        }
    }

    func close(completion: (() -> Void)? = nil) {
        guard context != nil else { completion?(); return }
        if let completion { closeCompletions.append(completion) }
        guard closingOwner == nil else { return }
        closingOwner = self
        #if DEBUG
        inspector?.close()
        inspector = nil
        devTools?.close()
        devTools = nil
        #endif
        if let pending = closeSurface?.call(withArguments: []), pending.isObject {
            let done: @convention(block) () -> Void = { [weak self] in self?.dispose() }
            pending.invokeMethod("then", withArguments: [done, done])
        } else {
            dispose()
        }
    }

    private func dispose() {
        guard let context else { return }
        for timer in timers.values { timer.source.cancel() }
        timers.removeAll()
        services.close()
        listeners.removeAll()
        pendingFocus = nil
        // An exception can leave a partially constructed custom node outside the root.
        for node in customNodes { node.customContent = nil }
        customNodes.removeAll()
        for child in root.children { child.parent = nil }
        root.children.removeAll()
        context.exceptionHandler = nil
        closeSurface = nil
        self.context = nil
        closingOwner = nil
        let completions = closeCompletions
        closeCompletions.removeAll()
        for complete in completions { complete() }
    }

    fileprivate func send(_ node: NativeNode, _ arguments: [Any]) {
        guard acceptsInput else { return }
        listeners[node]?.call(withArguments: arguments)
    }

    fileprivate func call(_ node: NativeNode, _ arguments: [Any]) -> Bool {
        guard acceptsInput, let listener = listeners[node] else { return false }
        return listener.call(withArguments: arguments)?.toBool() ?? false
    }

    private func sendJSON(_ json: String, to node: NativeNode) {
        // Avoid the arguments array for short JSON. Converting a large UTF-8 buffer here didn't beat the object bridge.
        guard json.utf8.count <= 15 else {
            send(node, [json])
            return
        }
        guard acceptsInput, let listener = listeners[node], let context else { return }
        let ctx = context.jsGlobalContextRef
        var exception: JSValueRef?
        if let function = JSValueToObject(ctx, listener.jsValueRef, &exception) {
            // JSON escapes embedded NUL. JSC copies this UTF-8 string and receives one primitive JS argument.
            let text = json.withCString { JSStringCreateWithUTF8CString($0)! }
            defer { JSStringRelease(text) }
            var argument = JSValueMakeString(ctx, text)
            JSObjectCallAsFunction(ctx, function, nil, 1, &argument, &exception)
        }
        if let exception { context.exceptionHandler?(context, JSValue(jsValueRef: exception, in: context)) }
    }

    private func registrationError(_ message: String) {
        // Effect may catch a renderer exception before JSContext sees it.
        lastException = message
        NSLog("EffectSwiftUI: %@", message)
        bridgeError(message)
    }

    private func insert(_ node: NativeNode, into parent: NativeNode, anchor: JSValue) {
        guard node !== root else { return bridgeError("Cannot insert the root") }
        guard node.registration == nil || node.customContent != nil else {
            return bridgeError("Custom SwiftUI node requires props before insertion")
        }
        if let registration = parent.registration {
            guard customNodes.contains(parent) else { return bridgeError("Removed custom SwiftUI node: \(registration.name)") }
            guard registration.isContainer else { return registrationError("Custom leaf cannot contain children: \(registration.name)") }
        } else if parent.kind != "root" && parent.kind != "stack" && parent.kind != "row" {
            return bridgeError("Only stack, row and registered containers can have children")
        }
        var ancestor: NativeNode? = parent
        while let current = ancestor {
            guard current !== node else { return bridgeError("Cannot insert an ancestor") }
            ancestor = current.parent
        }
        let before = anchor.toObject() as? NativeNode
        guard anchor.isNull || anchor.isUndefined || before?.parent === parent else {
            return bridgeError("Insertion anchor is not a child of this parent")
        }
        if before === node { return }
        node.detach()
        if let before, let index = parent.children.firstIndex(of: before) {
            parent.children.insert(node, at: index)
        } else {
            parent.children.append(node)
        }
        node.parent = parent
    }

    private func remove(_ node: NativeNode) {
        guard node !== root else { return bridgeError("Cannot remove the root") }
        node.detach()
        discardListeners(in: node)
    }

    private func discardListeners(in node: NativeNode) {
        if pendingFocus === node { pendingFocus = nil }
        listeners.removeValue(forKey: node)
        for child in node.children { discardListeners(in: child) }
        if customNodes.remove(node) != nil {
            node.customContent = nil
            node.detach()
            for child in node.children { child.parent = nil }
            node.children.removeAll()
        }
    }

    private func set(_ node: NativeNode, key: String, value: String) {
        if key == "accessibilityIdentifier" {
            if node.accessibilityIdentifier != value { node.accessibilityIdentifier = value }
            return
        }
        if let registration = node.registration {
            guard key == "props" else { return bridgeError("Unsupported custom SwiftUI property: \(key)") }
            guard customNodes.contains(node) else { return bridgeError("Removed custom SwiftUI node: \(registration.name)") }
            do {
                node.customContent = try registration.decode(Data(value.utf8)) { [weak self, weak node] encode in
                    guard let self, let node, self.acceptsInput, self.listeners[node] != nil, let context = self.context else { return }
                    // Encoding can synchronously remove the node or replace its listener. Both sends look it up again.
                    switch try encode(context) {
                    case .json(let text): self.sendJSON(text, to: node)
                    case .direct(let value): self.send(node, [value, true])
                    }
                }
            } catch {
                registrationError("Invalid props for custom:\(registration.name): \(error)")
            }
            return
        }
        switch (node.kind, key) {
        case ("button", "focused"), ("checkbox", "focused"), ("slider", "focused"), ("field", "focused"):
            guard let focused = Bool(value) else { return bridgeError("Expected a boolean focus request") }
            guard !focused || !node.wantsFocus else { return }
            node.wantsFocus = focused
            if focused { pendingFocus = node }
            else if pendingFocus === node { pendingFocus = nil }
            node.focusRevision &+= 1
        case ("button", "keyboardShortcut"), ("checkbox", "keyboardShortcut"):
            do { node.shortcut = try Self.shortcut(value) }
            catch { bridgeError(error.localizedDescription) }
        case ("button", "title"), ("checkbox", "title"), ("label", "value"), ("text", "value"), ("field", "value"):
            if node.text != value { node.text = value }
        case ("field", "placeholder"):
            if node.placeholder != value { node.placeholder = value }
        case ("field", "fontSize"):
            guard let size = Double(value), size.isFinite, size >= 0 else { return bridgeError("Expected a field font size") }
            if node.fontSize != size { node.fontSize = size }
        case ("field", "plain"):
            guard let plain = Bool(value) else { return bridgeError("Expected a boolean field style") }
            if node.plain != plain { node.plain = plain }
        case ("checkbox", "checked"):
            guard let checked = Bool(value) else { return bridgeError("Expected a boolean checkbox state") }
            if node.checked != checked { node.checked = checked }
        case ("slider", "value"):
            guard let number = Double(value), (0.0...1.0).contains(number) else {
                return bridgeError("Expected a slider value from 0 to 1")
            }
            if node.value != number { node.value = number }
        case ("slider", "accessibilityLabel"), ("field", "accessibilityLabel"):
            if node.controlLabel != value { node.controlLabel = value }
        default: bridgeError("Unsupported SwiftUI property: \(key)")
        }
    }

    private static func shortcut(_ json: String) throws -> KeyboardShortcut? {
        if json.isEmpty { return nil }
        struct Shortcut: Decodable { let key: String; let modifiers: [String]? }
        guard let shortcut = try? JSONDecoder().decode(Shortcut.self, from: Data(json.utf8)) else {
            throw ScriptFailure(message: "Expected a SwiftUI keyboard shortcut")
        }
        let key: KeyEquivalent
        switch shortcut.key {
        case "return": key = .return
        case "escape": key = .escape
        case "space": key = .space
        default:
            guard shortcut.key.utf8.count == 1, let byte = shortcut.key.utf8.first,
                  (97...122).contains(byte) || (48...57).contains(byte) else {
                throw ScriptFailure(message: "Invalid SwiftUI keyboard shortcut key: \(shortcut.key)")
            }
            key = KeyEquivalent(Character(shortcut.key))
        }
        var modifiers: EventModifiers = []
        for modifier in shortcut.modifiers ?? [] {
            switch modifier {
            case "command": modifiers.insert(.command)
            case "option": modifiers.insert(.option)
            case "control": modifiers.insert(.control)
            case "shift": modifiers.insert(.shift)
            default: throw ScriptFailure(message: "Invalid SwiftUI keyboard shortcut modifier: \(modifier)")
            }
        }
        return KeyboardShortcut(key, modifiers: modifiers)
    }

    private func installBridge(in context: JSContext, registrations: [String: NativeViewRegistration]) {
        func bind(_ key: String, _ value: Any) { context.setObject(value, forKeyedSubscript: key as NSString) }
        #if DEBUG
        if let devTools {
            devTools.install(bind)
            if devTools.dispatch {
                let inspector = NativeInspector(root: root)
                self.inspector = inspector
                inspector.install(bind)
            }
        }
        #endif
        bind("__suRoot", root)
        bind("__suCreate", { [weak self] (kind: String, value: String) -> NSObject? in
            guard let self else { return nil }
            let node: NativeNode
            switch kind {
            case "root", "stack", "row", "button", "checkbox", "slider", "label", "text", "field":
                node = NativeNode(kind, text: value)
            case _ where kind.hasPrefix("custom:"):
                guard let registration = registrations[String(kind.dropFirst("custom:".count))] else {
                    self.registrationError("Unregistered custom SwiftUI node: \(kind)")
                    return nil
                }
                node = NativeNode(kind, registration: registration)
                self.customNodes.insert(node)
            default: bridgeError("Unknown SwiftUI node: \(kind)"); return nil
            }
            node.runtime = self
            return node
        } as @convention(block) (String, String) -> NSObject?)
        bind("__suInsert", { [weak self] (parent: NativeNode, node: NativeNode, anchor: JSValue) in
            self?.insert(node, into: parent, anchor: anchor)
        } as @convention(block) (NativeNode, NativeNode, JSValue) -> Void)
        bind("__suRemove", { [weak self] (node: NativeNode) in self?.remove(node) } as @convention(block) (NativeNode) -> Void)
        bind("__suSet", { [weak self] (node: NativeNode, key: String, value: String) in
            self?.set(node, key: key, value: value)
        } as @convention(block) (NativeNode, String, String) -> Void)
        bind("__suListen", { [weak self] (node: NativeNode, callback: JSValue) in
            guard let self else { return }
            guard node.registration != nil || ["button", "checkbox", "slider", "field"].contains(node.kind) else {
                return bridgeError("Only buttons, checkboxes, sliders, fields and custom nodes support events")
            }
            if callback.isNull || callback.isUndefined { self.listeners.removeValue(forKey: node) }
            else if node.registration == nil || self.customNodes.contains(node) { self.listeners[node] = callback }
            else { bridgeError("Cannot listen on a removed custom SwiftUI node") }
        } as @convention(block) (NativeNode, JSValue) -> Void)
        bind("__suSchedule", { [weak self] (callback: JSValue, delay: Int, repeats: Bool) -> Int in
            self?.schedule(callback, delay: delay, repeats: repeats) ?? 0
        } as @convention(block) (JSValue, Int, Bool) -> Int)
        bind("__suCancel", { [weak self] (id: Int) in
            self?.timers.removeValue(forKey: id)?.source.cancel()
        } as @convention(block) (Int) -> Void)
        let origin = DispatchTime.now().uptimeNanoseconds
        bind("__suNow", { Double(DispatchTime.now().uptimeNanoseconds - origin) / 1_000_000 } as @convention(block) () -> Double)
        bind("__suLog", { (text: String) in NSLog("EffectSwiftUI: %@", text) } as @convention(block) (String) -> Void)
    }

    private func schedule(_ callback: JSValue, delay: Int, repeats: Bool) -> Int {
        nextTimer += 1
        let id = nextTimer
        let source = DispatchSource.makeTimerSource(queue: .main)
        let interval = DispatchTimeInterval.milliseconds(max(repeats ? 1 : 0, delay))
        source.schedule(deadline: .now() + interval, repeating: repeats ? interval : .never)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let timer = self.timers[id] else { return }
                if !repeats { self.timers.removeValue(forKey: id)?.source.cancel() }
                timer.callback.call(withArguments: [])
            }
        }
        timers[id] = (source, callback)
        source.resume()
        return id
    }

    private static let bootstrap = """
        (() => {
          const g = globalThis;
          function schedule(repeats, callback, delay, args) {
            if (typeof callback !== 'function') throw new TypeError('Expected timer callback');
            return __suSchedule(args.length ? () => callback(...args) : callback, Math.max(0, delay | 0), repeats);
          }
          g.setTimeout = (fn, ms = 0, ...args) => schedule(false, fn, ms, args);
          g.setInterval = (fn, ms = 0, ...args) => schedule(true, fn, ms, args);
          g.clearTimeout = g.clearInterval = id => __suCancel(id | 0);
          g.performance = { timeOrigin: Date.now() - __suNow(), now: __suNow };
          g.queueMicrotask ??= fn => { Promise.resolve().then(fn).catch(error => __suLog(String(error))); };
          if (!g.console) {
            const log = (...args) => __suLog(args.map(String).join(' '));
            g.console = { log, debug: log, info: log, warn: log, error: log };
          }
          const stops = new Set();
          g.__suOnClose = stop => {
            stops.add(stop);
            return () => stops.delete(stop);
          };
          return g.__suCloseSurface = () => {
            const pending = [];
            const close = stop => {
              try {
                const result = stop();
                if (typeof result?.then === 'function') pending.push(result);
              } catch (error) { __suLog(String(error)); }
            };
            close(() => g.__suUnmount?.());
            for (const stop of stops) close(stop);
            if (pending.length) return Promise.allSettled(pending).then(results => {
              for (const result of results) if (result.status === 'rejected') __suLog(String(result.reason));
            });
          };
        })();
        """
}
