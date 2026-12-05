import EffectSwiftUI
import Foundation

@MainActor
func clipboardService(history: ClipboardHistory) -> NativeAppService {
    NativeAppService("clipboard") {
        NativeAppService.Endpoint(call: { method, input in
            switch method {
            case "list": return try clipboardEncode(history.list(clipboardDecode(BoardRequest.self, input)))
            case "act":
                history.act(try clipboardDecode(EntryActionRequest.self, input))
                return NSNull()
            default: throw NativeServiceError("Unknown clipboard method: \(method)")
            }
        }, listen: { method, _, emit in
            guard method == "changes" else { throw NativeServiceError("Unknown clipboard stream: \(method)") }
            return history.observeChanges { emit(.value(NSNumber(value: $0))) }
        })
    }
}

private func clipboardDecode<T: Decodable>(_ type: T.Type, _ input: Any) throws -> T {
    try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: input, options: .fragmentsAllowed))
}

private func clipboardEncode<T: Encodable>(_ value: T) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
}
