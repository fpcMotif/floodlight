import SwiftUI

/// Runs one trusted, self-mounting JavaScriptCore bundle for the lifetime of this surface.
@MainActor
public struct EffectSwiftUISurface: View {
    fileprivate struct Source: Equatable {
        let script: String
        let registrations: [NativeViewRegistration]
        let services: [NativeAppService]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.script.utf8.elementsEqual(rhs.script.utf8) &&
                lhs.registrations.elementsEqual(rhs.registrations, by: { $0 === $1 }) &&
                lhs.services.elementsEqual(rhs.services, by: { $0 === $1 })
        }
    }

    private let source: Source
    @State private var lifetime = Lifetime()

    /// Retain `services` like registrations: a new identity remounts the surface.
    public init(script: String, registrations: [NativeViewRegistration] = [], services: [NativeAppService] = []) {
        source = Source(script: script, registrations: registrations, services: services)
    }

    public var body: some View {
        ZStack {
            if let runtime = lifetime.runtime {
                #if DEBUG
                if let inspector = runtime.inspector {
                    DevToolsSurface(root: runtime.root, inspector: inspector)
                        .id(ObjectIdentifier(inspector))
                } else {
                    NodeView(node: runtime.root)
                }
                #else
                NodeView(node: runtime.root)
                #endif
            } else if let message = lifetime.errorMessage { Text(verbatim: message).textSelection(.enabled) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { lifetime.replace(with: source) }
        .onChange(of: source) { if lifetime.isVisible { lifetime.replace(with: source) } }
        .onDisappear { lifetime.replace(with: nil) }
    }

    @MainActor @Observable
    fileprivate final class Lifetime {
        private(set) var runtime: EffectSwiftUIRuntime?
        private(set) var errorMessage: String?
        @ObservationIgnored private(set) var isVisible = false
        @ObservationIgnored private var pending: Source?
        @ObservationIgnored private var closing = false

        func replace(with source: Source?) {
            isVisible = source != nil
            pending = source
            errorMessage = nil
            guard !closing else { return }
            if let runtime {
                self.runtime = nil
                close(runtime)
            } else {
                mountPending()
            }
        }

        private func close(_ runtime: EffectSwiftUIRuntime) {
            closing = true
            runtime.close { [weak self] in
                guard let self else { return }
                self.closing = false
                self.mountPending()
            }
        }

        private func mountPending() {
            guard let source = pending else { return }
            pending = nil
            do {
                runtime = try EffectSwiftUIRuntime(
                    script: source.script, registrations: source.registrations, services: source.services)
            } catch {
                errorMessage = "EffectSwiftUI: \(error.localizedDescription)"
                if let runtime = (error as? ScriptFailure)?.closingRuntime { close(runtime) }
            }
        }
    }
}

@MainActor
struct NodeView: View {
    let node: NativeNode
    #if DEBUG
    @Environment(NativeInspector.self) private var inspector: NativeInspector?
    #endif

    init(node: NativeNode) { self.node = node }

    var body: some View {
        #if DEBUG
        if let inspector {
            identified.modifier(InspectionTarget(node: node, inspector: inspector))
        } else {
            identified
        }
        #else
        identified
        #endif
    }

    @ViewBuilder private var identified: some View {
        if #available(macOS 15, iOS 18, *) {
            content.accessibilityIdentifier(node.accessibilityIdentifier, isEnabled: !node.accessibilityIdentifier.isEmpty)
        } else if node.accessibilityIdentifier.isEmpty {
            content
        } else {
            content.accessibilityIdentifier(node.accessibilityIdentifier)
        }
    }

    @ViewBuilder private var content: some View {
        switch node.kind {
        case "root", "stack":
            VStack(alignment: .leading, spacing: 8) { children }
        case "row":
            HStack(spacing: 8) { children }
        case "button":
            Button(action: node.press) { Text(verbatim: node.text) }
                .keyboardShortcut(node.shortcut)
                .modifier(NodeFocus(node: node))
        case "checkbox":
            Toggle(isOn: Binding(get: { node.checked }, set: { node.change(checked: $0) })) { Text(verbatim: node.text) }
                #if os(macOS)
                .toggleStyle(.checkbox)
                #endif
                .keyboardShortcut(node.shortcut)
                .modifier(NodeFocus(node: node))
        case "slider":
            Slider(value: Binding(get: { node.value }, set: { node.change(value: $0) }), in: 0...1)
                .frame(width: 160)
                .accessibilityLabel(Text(verbatim: node.controlLabel))
                .modifier(NodeFocus(node: node))
        case "label", "text":
            Text(verbatim: node.text)
        case "field":
            FieldView(node: node)
        default:
            if let build = node.customContent {
                build(node.children.map { AnyView(NodeView(node: $0).id(ObjectIdentifier($0))) })
            }
        }
    }

    private var children: some View {
        ForEach(node.children, id: \.self) { child in NodeView(node: child) }
    }
}

@MainActor
struct NodeFocus: ViewModifier {
    let node: NativeNode
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focused($focused)
            .onAppear { apply() }
            .onChange(of: node.focusRevision) { apply() }
    }

    private func apply() {
        node.applyFocusRequest { if focused != $0 { focused = $0 } }
    }
}
