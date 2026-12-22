import CoreGraphics
import Foundation

/// Maps human-readable key names and modifier strings to macOS virtual key codes and CGEventFlags.
public enum KeyCodes {
    public static func keyCode(for name: String) -> CGKeyCode? {
        let k = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch k {
        case "a": return 0x00
        case "s": return 0x01
        case "d": return 0x02
        case "f": return 0x03
        case "h": return 0x04
        case "g": return 0x05
        case "z": return 0x06
        case "x": return 0x07
        case "c": return 0x08
        case "v": return 0x09
        case "b": return 0x0B
        case "q": return 0x0C
        case "w": return 0x0D
        case "e": return 0x0E
        case "r": return 0x0F
        case "y": return 0x10
        case "t": return 0x11
        case "1": return 0x12
        case "2": return 0x13
        case "3": return 0x14
        case "4": return 0x15
        case "6": return 0x16
        case "5": return 0x17
        case "=", "equal", "plus": return 0x18
        case "9": return 0x19
        case "7": return 0x1A
        case "-", "minus": return 0x1B
        case "8": return 0x1C
        case "0": return 0x1D
        case "]": return 0x1E
        case "o": return 0x1F
        case "u": return 0x20
        case "[": return 0x21
        case "i": return 0x22
        case "p": return 0x23
        case "return", "enter": return 0x24
        case "l": return 0x25
        case "j": return 0x26
        case "'", "quote": return 0x27
        case "k": return 0x28
        case ";", "semicolon": return 0x29
        case "\\", "backslash": return 0x2A
        case ",", "comma": return 0x2B
        case "/", "slash": return 0x2C
        case "n": return 0x2D
        case "m": return 0x2E
        case ".", "period": return 0x2F
        case "tab": return 0x30
        case "space", " ": return 0x31
        case "`", "grave": return 0x32
        case "delete", "backspace": return 0x33
        case "escape", "esc": return 0x35
        case "f5": return 0x60
        case "f6": return 0x61
        case "f7": return 0x62
        case "f3": return 0x63
        case "f8": return 0x64
        case "f9": return 0x65
        case "f11": return 0x67
        case "f10": return 0x6D
        case "f12": return 0x6F
        case "home": return 0x73
        case "pageup", "page_up": return 0x74
        case "forwarddelete", "forward_delete", "del": return 0x75
        case "f4": return 0x76
        case "end": return 0x77
        case "f2": return 0x78
        case "pagedown", "page_down": return 0x79
        case "f1": return 0x7A
        case "left", "arrowleft": return 0x7B
        case "right", "arrowright": return 0x7C
        case "down", "arrowdown": return 0x7D
        case "up", "arrowup": return 0x7E
        default: return nil
        }
    }

    public static func modifierFlags(for names: [String]?) throws -> CGEventFlags {
        guard let names else { return [] }
        var flags: CGEventFlags = []
        for raw in names {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn", "function":
                flags.insert(.maskSecondaryFn)
            default:
                throw KeyCodeError.unknownModifier(raw)
            }
        }
        return flags
    }
}

public enum KeyCodeError: LocalizedError, Equatable {
    case unknownModifier(String)
    case unknownKey(String)

    public var errorDescription: String? {
        switch self {
        case .unknownModifier(let m): return "unknown modifier key: \(m)"
        case .unknownKey(let k): return "unknown key: \(k)"
        }
    }
}
