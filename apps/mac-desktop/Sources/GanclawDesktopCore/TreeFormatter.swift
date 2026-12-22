import Foundation

/// Compact formatter for accessibility snapshot entries.
public enum TreeFormatter {
    public static func formatLine(depth: Int, element: SnapshotElementDTO) -> String {
        let indent = String(repeating: "  ", count: min(max(depth, 0), 10))
        var parts: [String] = ["\(indent)\(element.ref) [\(element.role)]"]
        if let title = element.title, !title.isEmpty {
            parts.append(quote(truncate(title, limit: 80)))
        } else if let desc = element.description, !desc.isEmpty {
            parts.append(quote(truncate(desc, limit: 80)))
        }
        if let val = element.value, !val.isEmpty {
            let clean = truncate(val.replacingOccurrences(of: "\n", with: "\\n"), limit: 80)
            parts.append("val=\(quote(clean))")
        }
        if element.focused {
            parts.append("focused")
        }
        if !element.enabled {
            parts.append("disabled")
        }
        if let f = element.frame {
            parts.append("(\(Int(f.x.rounded())),\(Int(f.y.rounded())) \(Int(f.width.rounded()))x\(Int(f.height.rounded())))")
        }
        return parts.joined(separator: " ")
    }

    private static func truncate(_ s: String, limit: Int) -> String {
        if s.count <= limit { return s }
        return String(s.prefix(limit - 1)) + "…"
    }

    private static func quote(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
