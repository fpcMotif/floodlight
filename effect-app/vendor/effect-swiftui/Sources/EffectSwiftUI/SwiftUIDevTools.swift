#if DEBUG
import Foundation
import JavaScriptCore

/// Transport for one surface. JavaScript owns the upstream protocol; it cannot choose a URL.
@MainActor
final class SwiftUIDevTools {
    let dispatch: Bool
    let origin: URL
    private var session: URLSession?
    private var log: Channel?
    private var control: Channel?
    private var onControl: JSValue?
    private var onOpen: JSValue?
    private var onLoss: JSValue?
    private var generation = 0
    private var retry: Task<Void, Never>?
    private var delayMilliseconds = 200
    private var warned = false

    init?(environment env: [String: String] = ProcessInfo.processInfo.environment) {
        switch env["EFFECT_SWIFTUI_DEVTOOLS"] {
        case "inspect": dispatch = false
        case "dispatch": dispatch = true
        default: return nil
        }
        if let raw = env["EFFECT_SWIFTUI_DEVTOOLS_ORIGIN"] {
            guard let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
                  parts.scheme?.lowercased() == "wss", let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
                  parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
                  !raw.hasSuffix(":"), !raw.hasSuffix(":/"),
                  parts.rangeOfPort == nil || parts.port.map({ (1...65535).contains($0) }) == true,
                  let url = parts.url else { return nil }
            origin = url
        } else {
            guard let port = UInt16(env["EFFECT_SWIFTUI_DEVTOOLS_PORT"] ?? "4774"), port > 0 else { return nil }
            origin = URL(string: "ws://127.0.0.1:\(port)")!
        }
    }

    func install(_ bind: (String, Any) -> Void) {
        bind("__suDevToolsVersion", 2)
        bind("__suDevToolsDispatch", dispatch)
        bind("__suDevToolsConnect", { [weak self] (receive: JSValue, opened: JSValue, lost: JSValue) in
            self?.connect(receive: receive, opened: opened, lost: lost)
        } as @convention(block) (JSValue, JSValue, JSValue) -> Void)
        bind("__suDevToolsSend", { [weak self] (name: String, text: String, generation: Int) in
            guard let self, self.generation == generation, self.ready else { return }
            switch name {
            case "log": self.enqueue(text, on: self.log)
            case "control": self.enqueue(text, on: self.control)
            default: break
            }
        } as @convention(block) (String, String, Int) -> Void)
        bind("__suDevToolsClose", { [weak self] in self?.close() } as @convention(block) () -> Void)
    }

    private var ready: Bool { log?.open == true && (!dispatch || control?.open == true) }

    private func connect(receive: JSValue, opened: JSValue, lost: JSValue) {
        close()
        onControl = dispatch ? receive : nil
        onOpen = opened
        onLoss = lost
        openPair()
    }

    private func openPair() {
        generation += 1
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:] // Never use the system's HTTP/SOCKS proxy.
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let delegate = Delegate()
        delegate.owner = self
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
        self.session = session
        func open(_ path: String) -> Channel {
            let task = session.webSocketTask(with: origin.appendingPathComponent(path))
            task.maximumMessageSize = Channel.byteLimit
            task.resume()
            return Channel(task)
        }
        log = open("log")
        if dispatch { control = open("control") }
    }

    func close() {
        retry?.cancel()
        retry = nil
        onControl = nil
        onOpen = nil
        onLoss = nil
        delayMilliseconds = 200
        warned = false
        discardPair()
    }

    private func discardPair() {
        log = nil
        control = nil
        session?.invalidateAndCancel()
        session = nil
    }

    deinit {
        retry?.cancel()
        session?.invalidateAndCancel()
    }

    private final class Channel {
        static let byteLimit = 1024 * 1024
        let task: URLSessionWebSocketTask
        var pending: [String] = []
        // Includes the batch currently being written.
        var frames = 0
        var bytes = 0
        var open = false
        var writing = false
        init(_ task: URLSessionWebSocketTask) { self.task = task }
    }

    private func channel(for task: URLSessionTask) -> Channel? {
        if log?.task === task { return log }
        if control?.task === task { return control }
        return nil
    }

    private func enqueue(_ text: String, on channel: Channel?) {
        guard let channel else { return }
        let bytes = text.utf8.count
        guard channel.frames < 1024, bytes <= Channel.byteLimit - channel.bytes else {
            return lost("send queue limit reached")
        }
        channel.frames += 1
        channel.bytes += bytes
        channel.pending.append(text)
        flush(channel)
    }

    private func flush(_ channel: Channel) {
        guard channel.open, !channel.writing, !channel.pending.isEmpty else { return }
        channel.writing = true
        Task { @MainActor [weak self, weak channel] in
            // Swapping avoids shifting the array for every send and keeps writes ordered.
            var batch: [String] = []
            while let channel, !channel.pending.isEmpty {
                swap(&batch, &channel.pending)
                let batchBytes = channel.bytes
                do {
                    for text in batch {
                        guard self?.channel(for: channel.task) === channel else { return }
                        try await channel.task.send(.string(text))
                    }
                    // Account for the entire retained batch until its storage is cleared.
                    channel.frames -= batch.count
                    channel.bytes -= batchBytes
                } catch {
                    self?.ended(channel.task)
                    return
                }
                batch.removeAll(keepingCapacity: true)
            }
            channel?.writing = false
        }
    }

    private func opened(_ task: URLSessionWebSocketTask) {
        guard let channel = channel(for: task) else { return }
        channel.open = true
        guard ready, let log else { return }
        delayMilliseconds = 200
        if warned { NSLog("EffectSwiftUI DevTools: reconnected (generation %d); sending retained log history", generation) }
        warned = false
        readFrames(log.task)
        if let control { readFrames(control.task) }
        // JS sends a fresh log Hello and control State before live traffic for this pair.
        onOpen?.call(withArguments: [generation])
    }

    private func readFrames(_ task: URLSessionWebSocketTask) {
        Task { @MainActor [weak self] in
            do {
                while self?.channel(for: task) != nil {
                    let frame = try await task.receive()
                    guard let self, self.channel(for: task) != nil else { return }
                    // /log is write-only. Only the separately opted-in control socket can call JS.
                    guard self.control?.task === task else { return self.lost("unexpected /log input") }
                    let text: String?
                    switch frame {
                    case .string(let value): text = value
                    case .data(let data): text = String(data: data, encoding: .utf8)
                    @unknown default: text = nil
                    }
                    guard let text else { return self.lost("invalid /control text") }
                    self.onControl?.call(withArguments: [text, self.generation])
                }
            } catch { self?.ended(task) }
        }
    }

    private func ended(_ task: URLSessionTask) {
        if channel(for: task) != nil { lost("socket disconnected") }
    }

    private func lost(_ reason: String) {
        let outstanding = (log?.frames ?? 0) + (control?.frames ?? 0)
        discardPair() // Invalidate both channels and their outstanding sends before notifying JS.
        if !warned {
            NSLog("EffectSwiftUI DevTools: %@ (%d outstanding frame(s)); retrying", reason, outstanding)
            warned = true
        }
        let delay = delayMilliseconds
        delayMilliseconds = min(delay * 2, 10_000)
        retry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            self.openPair()
        }
        onLoss?.call(withArguments: [generation])
    }

    // URLSession retains its delegate until invalidation. Keep the surface and its JSValues out
    // of that retain cycle; all session delegate callbacks use the main operation queue.
    private final class Delegate: NSObject, URLSessionWebSocketDelegate {
        @MainActor weak var owner: SwiftUIDevTools?

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                        didOpenWithProtocol protocol: String?) {
            MainActor.assumeIsolated { owner?.opened(webSocketTask) }
        }

        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            MainActor.assumeIsolated { owner?.ended(webSocketTask) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            MainActor.assumeIsolated { owner?.ended(task) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
#endif
