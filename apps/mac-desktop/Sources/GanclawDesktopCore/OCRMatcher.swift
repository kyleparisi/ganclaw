import Foundation

/// A single recognized text span in Vision normalized coordinates (origin at bottom-left, 0...1).
public struct OCRObservation: Equatable, Sendable {
    public var text: String
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var confidence: Float

    public init(text: String, x: Double, y: Double, width: Double, height: Double, confidence: Float) {
        self.text = text
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.confidence = confidence
    }
}

/// Pure, testable matcher converting Vision OCR observations into exact macOS logical
/// screen click coordinates. Only returns a coordinate on an unambiguous exact label match.
public enum OCRMatcher {
    public struct MatchResult: Equatable, Sendable {
        public var point: PointDTO
        public var matchedText: String
        public var confidence: Float
    }

    public static func normalize(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.whitespaces)
        let filtered = s.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : " " }
        return String(filtered)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Finds an unambiguous exact label match for `query` inside `observations`
    /// captured over `captureFrame` (global macOS logical screen rect, top-left origin).
    /// Ambiguity is checked across all observations before applying `minConfidence` so a
    /// lower-confidence duplicate label cannot be silently ignored.
    public static func match(
        query: String,
        in observations: [OCRObservation],
        captureFrame: RectDTO,
        minConfidence: Float = 0.55
    ) -> MatchResult? {
        let needle = normalize(query)
        guard needle.count >= 2, captureFrame.width > 0, captureFrame.height > 0 else {
            return nil
        }

        let validBoxes = observations.filter { $0.width > 0 && $0.height > 0 }

        // Require exact normalized line match (never substring-match "Send" inside "Don't Send"
        // or click the midpoint of a multi-item toolbar line like "File Edit View").
        let exactMatches = validBoxes.filter { normalize($0.text) == needle }
        guard exactMatches.count == 1, let hit = exactMatches.first, hit.confidence >= minConfidence else {
            return nil
        }

        return MatchResult(
            point: centerPoint(for: hit, in: captureFrame),
            matchedText: hit.text,
            confidence: hit.confidence
        )
    }

    /// Converts a Vision bottom-left normalized bounding box into a global macOS top-left
    /// logical screen center point.
    public static func centerPoint(for obs: OCRObservation, in captureFrame: RectDTO) -> PointDTO {
        let midXNorm = obs.x + obs.width / 2.0
        let midYNormBottomLeft = obs.y + obs.height / 2.0
        let midYNormTopLeft = 1.0 - midYNormBottomLeft
        return PointDTO(
            x: captureFrame.x + midXNorm * captureFrame.width,
            y: captureFrame.y + midYNormTopLeft * captureFrame.height
        )
    }
}
