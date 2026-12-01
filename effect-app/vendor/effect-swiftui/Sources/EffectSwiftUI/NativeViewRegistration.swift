import JavaScriptCore
import SwiftUI

enum NativeEventPayload {
    case json(String)
    case direct(JSValue)
}

/// An application-owned SwiftUI element. Reuse registrations across surface updates.
@MainActor
public final class NativeViewRegistration {
    public let name: String
    let isContainer: Bool
    typealias ContentBuilder = @MainActor ([AnyView]) -> AnyView
    typealias SendEvent = @MainActor ((JSContext) throws -> NativeEventPayload) throws -> Void
    let decode: (Data, @escaping SendEvent) throws -> ContentBuilder
    private static let eventEncoder = JSONEncoder()

    public convenience init<Props: Decodable, Event: Encodable, Content: View>(
        name: String,
        @ViewBuilder content: @escaping @MainActor (Props, @escaping @MainActor (Event) -> Void) -> Content
    ) {
        self.init(name: name, isContainer: false, encode: Self.json) { props, emit, _ in content(props, emit) }
    }

    public convenience init<Props: Decodable, Event: Encodable, Content: View>(
        name: String,
        @ViewBuilder container: @escaping @MainActor (Props, @escaping @MainActor (Event) -> Void, [AnyView]) -> Content
    ) {
        self.init(name: name, isContainer: true, encode: Self.json, build: container)
    }

    public convenience init<Props: Decodable, Event, Content: View>(
        name: String, event: NativeEventFormat<Event>,
        @ViewBuilder content: @escaping @MainActor (Props, @escaping @MainActor (Event) -> Void) -> Content
    ) {
        self.init(name: name, isContainer: false, encode: event.encode) { props, emit, _ in content(props, emit) }
    }

    public convenience init<Props: Decodable, Event, Content: View>(
        name: String, event: NativeEventFormat<Event>,
        @ViewBuilder container: @escaping @MainActor (Props, @escaping @MainActor (Event) -> Void, [AnyView]) -> Content
    ) {
        self.init(name: name, isContainer: true, encode: event.encode, build: container)
    }

    private static func json<Event: Encodable>(_ event: Event, in _: JSContext) throws -> NativeEventPayload {
        if Event.self == Int.self, let value = event as? Int { return .json(String(value)) }
        return .json(String(decoding: try eventEncoder.encode(event), as: UTF8.self))
    }

    private init<Props: Decodable, Event, Content: View>(
        name: String, isContainer: Bool,
        encode: @escaping @MainActor (Event, JSContext) throws -> NativeEventPayload,
        build: @escaping @MainActor (Props, @escaping @MainActor (Event) -> Void, [AnyView]) -> Content
    ) {
        self.name = name
        self.isContainer = isContainer
        decode = { data, send in
            let props = try JSONDecoder().decode(Props.self, from: data)
            let emit: @MainActor (Event) -> Void = { event in
                do { try send { try encode(event, $0) } }
                catch { NSLog("EffectSwiftUI: cannot encode event for custom:%@: %@", name, String(describing: error)) }
            }
            return { children in AnyView(build(props, emit, children)) }
        }
    }
}
