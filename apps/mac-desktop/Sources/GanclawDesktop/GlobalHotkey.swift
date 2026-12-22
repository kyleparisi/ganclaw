import Carbon.HIToolbox
import Foundation

/// Registers a global macOS hotkey (Option+Space) via Carbon `RegisterEventHotKey`,
/// which works across all spaces and apps without requiring Input Monitoring permission.
@MainActor
final class GlobalHotkey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private static var activeCallback: (@MainActor () -> Void)?

    /// Registers Option+Space (`kVK_Space` + `optionKey`).
    func registerOptionSpace(onTrigger: @escaping @MainActor () -> Void) {
        unregister()
        Self.activeCallback = onTrigger

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ -> OSStatus in
                Task { @MainActor in
                    GlobalHotkey.activeCallback?()
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &handlerRef
        )
        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x47434454), id: 1) // 'GCDT'
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let h = handlerRef {
            RemoveEventHandler(h)
            handlerRef = nil
        }
        Self.activeCallback = nil
    }
}
