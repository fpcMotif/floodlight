import Foundation
import JavaScriptCore

private final class PropertyName {
    let ref: JSStringRef
    init(_ name: String) { ref = JSStringCreateWithCFString(name as CFString)! }
    deinit { JSStringRelease(ref) }
}

/// Describes the JavaScript snapshot sent by a native view. A format can be reused across runtimes.
public struct NativeEventFormat<Value> {
    // Each writer attaches exactly once, before filling a container. The root JSValue owns all descendants.
    private typealias Write = @MainActor (JSContextRef, Value, (JSValueRef) throws -> Void) throws -> Void
    private let write: Write

    init(_ encode: @escaping @MainActor (JSContextRef, Value) throws -> JSValueRef) {
        write = { ctx, value, attach in try attach(encode(ctx, value)) }
    }

    private init(write: @escaping Write) { self.write = write }

    /// A named, enumerable property of an object snapshot.
    public struct Field {
        fileprivate let write: @MainActor (JSContextRef, JSObjectRef, Value) throws -> Void

        public static func field<Member>(
            _ name: String, _ format: NativeEventFormat<Member>, _ get: @escaping @MainActor (Value) -> Member
        ) -> Self {
            let key = PropertyName(name)
            return Self { ctx, object, value in
                try format.write(ctx, get(value)) { child in
                    var error: JSValueRef?
                    JSObjectSetProperty(ctx, object, key.ref, child, 0, &error)
                    if error != nil { throw ScriptFailure(message: "Cannot construct native event object") }
                }
            }
        }
    }

    /// Creates an ordinary JavaScript object, defining fields in the order supplied.
    public static func object(_ fields: Field...) -> Self {
        Self(write: { ctx, value, attach in
            let object = JSObjectMake(ctx, nil, nil)!
            try populate(object, in: ctx, attach: attach) {
                for field in fields { try field.write(ctx, object, value) }
            }
        })
    }

    /// Creates a JavaScript array, preserving element order.
    public static func array<Element>(_ element: NativeEventFormat<Element>) -> Self where Value == [Element] {
        Self(write: { ctx, values, attach in
            guard values.count <= UInt32.max else { throw ScriptFailure(message: "Array exceeds JavaScript length limit") }
            var error: JSValueRef?
            guard let array = JSObjectMakeArray(ctx, 0, nil, &error), error == nil else {
                throw ScriptFailure(message: "Cannot construct native event array")
            }
            try populate(array, in: ctx, attach: attach) {
                for (index, value) in values.enumerated() {
                    try element.write(ctx, value) { child in
                        JSObjectSetPropertyAtIndex(ctx, array, UInt32(index), child, &error)
                        if error != nil { throw ScriptFailure(message: "Cannot set native event array element") }
                    }
                }
            }
        })
    }

    /// Maps Swift `nil` to JavaScript `null`, including when used as an object field.
    public static func nullable<Wrapped>(_ wrapped: NativeEventFormat<Wrapped>) -> Self where Value == Wrapped? {
        Self(write: { ctx, value, attach in
            guard let value else { return try attach(JSValueMakeNull(ctx)) }
            try wrapped.write(ctx, value, attach)
        })
    }

    @MainActor
    func encode(_ value: Value, in context: JSContext) throws -> NativeEventPayload {
        var root: JSValue!
        try write(context.jsGlobalContextRef, value) { root = JSValue(jsValueRef: $0, in: context) }
        return .direct(root)
    }
}

extension NativeEventFormat where Value == String {
    public static var string: Self {
        Self { ctx, value in
            let text = value.utf8.contains(0)
                ? JSStringCreateWithCFString(value as CFString)!
                : value.withCString { JSStringCreateWithUTF8CString($0)! }
            defer { JSStringRelease(text) }
            return JSValueMakeString(ctx, text)
        }
    }
}

extension NativeEventFormat where Value == Bool {
    public static var bool: Self {
        Self { JSValueMakeBoolean($0, $1) }
    }
}

extension NativeEventFormat where Value == Int {
    /// Uses JavaScript Number precision, like the JSON event transport.
    public static var int: Self {
        Self { JSValueMakeNumber($0, Double($1)) }
    }
}

extension NativeEventFormat where Value == Double {
    /// Rejects NaN and infinities rather than dispatching an invalid snapshot.
    public static var double: Self {
        Self { ctx, value in
            guard value.isFinite else { throw ScriptFailure(message: "Non-finite Double in native event") }
            return JSValueMakeNumber(ctx, value)
        }
    }
}

@MainActor
private func populate(
    _ object: JSObjectRef, in ctx: JSContextRef, attach: (JSValueRef) throws -> Void, fields: () throws -> Void
) throws {
    try attach(object)
    // Define own properties without invoking inherited setters (including numeric array indexes).
    let prototype = JSObjectGetPrototype(ctx, object)
    JSObjectSetPrototype(ctx, object, JSValueMakeNull(ctx))
    try fields()
    JSObjectSetPrototype(ctx, object, prototype)
}
