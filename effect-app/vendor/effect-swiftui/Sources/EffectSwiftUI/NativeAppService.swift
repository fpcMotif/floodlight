import Foundation
import JavaScriptCore

public struct NativeServiceError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// A named capability installed separately for each surface. Values crossing the boundary
/// must be JSON-compatible; no JSContext, native object, or filesystem handle escapes.
@MainActor
public final class NativeAppService {
    public enum Event { case value(Any), failure(String), end }
    public typealias Emit = @MainActor (Event) -> Void
    public typealias Cancel = @MainActor () -> Void
    public struct Endpoint {
        let call: @MainActor (String, Any) throws -> Any
        let listen: @MainActor (String, Any, @escaping Emit) throws -> Cancel
        let close: Cancel

        public init(call: @escaping @MainActor (String, Any) throws -> Any = { method, _ in
            throw NativeServiceError("Unknown service method: \(method)")
        }, listen: @escaping @MainActor (String, Any, @escaping Emit) throws -> Cancel = { method, _, _ in
            throw NativeServiceError("Unknown service stream: \(method)")
        }, close: @escaping Cancel = {}) {
            self.call = call; self.listen = listen; self.close = close
        }
    }

    let name: String
    let install: @MainActor () throws -> Endpoint
    public init(_ name: String, install: @escaping @MainActor () throws -> Endpoint) {
        self.name = name; self.install = install
    }
}

@MainActor
final class NativeServiceBridge {
    private struct Subscription {
        let callback: JSValue
        var cancel: NativeAppService.Cancel?
    }
    private var endpoints: [String: NativeAppService.Endpoint] = [:]
    private var subscriptions: [Int: Subscription] = [:]
    private var nextID = 0

    private func endpoint(_ name: String) throws -> NativeAppService.Endpoint {
        guard let endpoint = endpoints[name] else { throw NativeServiceError("Native service not installed: \(name)") }
        return endpoint
    }
    private func decode(_ json: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
    }
    private func encode(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), as: UTF8.self)
    }

    func install(_ services: [NativeAppService], in context: JSContext) throws {
        guard !services.isEmpty else { return }
        for service in services {
            guard !service.name.isEmpty, endpoints[service.name] == nil else {
                throw NativeServiceError("Empty or duplicate native service: \(service.name)")
            }
            endpoints[service.name] = try service.install()
        }
        let call: @convention(block) (String, String, String) -> NSArray = { [weak self] name, method, json in
            guard let self else { return [false, "Native surface closed"] }
            do { return [true, try self.encode(self.endpoint(name).call(method, self.decode(json)))] }
            catch { return [false, error.localizedDescription] }
        }
        let listen: @convention(block) (String, String, String, JSValue) -> NSArray = { [weak self] name, method, json, callback in
            guard let self else { return [false, "Native surface closed"] }
            self.nextID += 1
            let id = self.nextID
            self.subscriptions[id] = Subscription(callback: callback)
            do {
                let cancel = try self.endpoint(name).listen(method, self.decode(json)) { [weak self] event in self?.send(event, to: id) }
                // A producer may end synchronously (or JS may close the surface from the callback).
                if self.subscriptions[id] == nil { cancel() } else { self.subscriptions[id]?.cancel = cancel }
            } catch { self.stop(id); return [false, error.localizedDescription] }
            return [true, id]
        }
        let stop: @convention(block) (Int) -> Void = { [weak self] in self?.stop($0) }
        // Throw in the caller's JS frame, not through the context's uncaught-exception handler.
        let wrap = context.evaluateScript("(native) => (...args) => { const [ok, value] = native(...args); if (!ok) throw new Error(value); return value }")
        context.setObject(wrap?.call(withArguments: [call]), forKeyedSubscript: "__suServiceCall" as NSString)
        context.setObject(wrap?.call(withArguments: [listen]), forKeyedSubscript: "__suServiceListen" as NSString)
        context.setObject(stop, forKeyedSubscript: "__suServiceStop" as NSString)
    }

    private func send(_ event: NativeAppService.Event, to id: Int) {
        guard let callback = subscriptions[id]?.callback else { return }
        let args: [Any]
        switch event {
        case .value(let value):
            do { args = ["value", try encode(value)] }
            catch { send(.failure(error.localizedDescription), to: id); return }
        case .failure(let message): stop(id); args = ["failure", message]
        case .end: stop(id); args = ["end", ""]
        }
        guard !endpoints.isEmpty else { return } // A producer's cancellation may have closed the entire surface.
        callback.call(withArguments: args)
    }
    private func stop(_ id: Int) { subscriptions.removeValue(forKey: id)?.cancel?() }
    func close() {
        let pending = subscriptions; subscriptions.removeAll()
        let installed = endpoints; endpoints.removeAll()
        for subscription in pending.values { subscription.cancel?() }
        for endpoint in installed.values { endpoint.close() }
    }

    deinit {
        // Explicit close is synchronous. If the owner drops its view instead, do not
        // strand a URLSession, NWPathMonitor, or NotificationCenter observer.
        let cancels = subscriptions.values.compactMap(\.cancel)
        let closes = endpoints.values.map(\.close)
        if !cancels.isEmpty || !closes.isEmpty {
            Task { @MainActor in for cancel in cancels { cancel() }; for close in closes { close() } }
        }
    }
}
