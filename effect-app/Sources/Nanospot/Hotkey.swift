import Carbon.HIToolbox

/// A system-wide key combination registered with the Carbon event manager, which needs no
/// Accessibility permission. Every hotkey's handler sees every press, so each one matches its own id.
@MainActor
final class Hotkey {
    static let signature = OSType(0x4E_53_50_54)

    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let id: UInt32
    private let action: @MainActor () -> Void

    init?(id: UInt32, keyCode: UInt32, modifiers: UInt32, action: @escaping @MainActor () -> Void) {
        precondition(id > 0)
        self.id = id
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var pressed = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
            let hotkey = Unmanaged<Hotkey>.fromOpaque(context).takeUnretainedValue()
            guard status == noErr, pressed.signature == Hotkey.signature, pressed.id == hotkey.id else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated { hotkey.action() }
            return noErr
        }, 1, &spec, context, &handler)
        let hotKeyID = EventHotKeyID(signature: Hotkey.signature, id: id)
        let registered = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &reference)
        guard installed == noErr, registered == noErr else { return nil }
    }

    isolated deinit {
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }
}
