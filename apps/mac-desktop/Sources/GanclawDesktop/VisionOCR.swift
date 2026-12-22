import CoreGraphics
import Foundation
import GanclawDesktopCore
import Vision

/// Fast on-device OCR powered by Apple's Vision framework (Neural Engine / GPU).
/// Typically finishes in ~40-70 ms on Apple Silicon using `.fast` recognition.
enum VisionOCR {
    static func recognizeText(in image: CGImage) throws -> [OCRObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.01

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        guard let results = request.results else { return [] }
        var out: [OCRObservation] = []
        out.reserveCapacity(results.count)
        for obs in results {
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let box = obs.boundingBox
            out.append(OCRObservation(
                text: text,
                x: Double(box.origin.x),
                y: Double(box.origin.y),
                width: Double(box.size.width),
                height: Double(box.size.height),
                confidence: top.confidence
            ))
        }
        return out
    }
}
