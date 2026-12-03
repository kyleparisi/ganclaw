import AppKit
import UniformTypeIdentifiers
import XCTest

@MainActor
final class ComposerPasteTests: XCTestCase {
    func testComposerMeasurementWrapsAndCapsHeight() {
        let short = MacComposerField.measuredHeight(for: "Hello", width: 120)
        let wrapped = MacComposerField.measuredHeight(for: String(repeating: "Hello world ", count: 4), width: 120)
        let long = MacComposerField.measuredHeight(for: String(repeating: "Hello world ", count: 100), width: 120)
        let newline = MacComposerField.measuredHeight(for: "Hello\n", width: 120)
        XCTAssertGreaterThan(wrapped, short)
        XCTAssertGreaterThan(newline, short)
        XCTAssertGreaterThan(long, wrapped)
        XCTAssertEqual(long, MacComposerField.measuredHeight(for: String(repeating: "Hello world ", count: 200), width: 120))
    }

    func testTabCompletesAnAvailableCommand() throws {
        let view = ComposerNSTextView()
        var completed = false
        view.onComplete = { completed = true; return true }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: 0, context: nil, characters: "\t",
                                                   charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        view.keyDown(with: event)
        XCTAssertTrue(completed)
    }

    func testImageEnablesPasteAndPreservesDraft() {
        let view = ComposerNSTextView()
        let image = PastedImage(data: Data([1, 2, 3]), mime: "image/png", name: "pasted.png")
        view.string = "Draft caption"
        view.setSelectedRange(NSRange(location: 6, length: 7))
        view.pasteboard.hasImages = { true }
        view.pasteboard.pastedImage = { image }
        var received: PastedImage?
        view.onImage = { received = $0 }
        let item = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "")

        XCTAssertTrue(view.validateUserInterfaceItem(item))
        view.paste(nil)
        XCTAssertEqual(received, image)
        XCTAssertEqual(view.string, "Draft caption")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 6, length: 7))
    }

    func testUnreadableImageDoesNotChangeDraft() {
        let view = ComposerNSTextView()
        view.string = "Draft"
        view.pasteboard.hasImages = { true }
        view.pasteboard.pastedImage = { nil }
        view.onImage = { _ in XCTFail("No image was available") }
        var reported = false
        view.onPasteError = { reported = true }
        view.paste(nil)
        XCTAssertTrue(reported)
        XCTAssertEqual(view.string, "Draft")
    }

    func testPasteboardAcceptsPNGAndJPEGImageData() throws {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        board.declareTypes([.png], owner: nil)
        board.setData(png, forType: .png)
        let client = PasteboardClient.macPasteboard(board)
        XCTAssertTrue(client.hasImages())
        XCTAssertEqual(client.pastedImage()?.data, png)
        XCTAssertEqual(client.pastedImage()?.mime, "image/png")

        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        board.declareTypes([NSPasteboard.PasteboardType(UTType.jpeg.identifier)], owner: nil)
        board.setData(jpeg, forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        XCTAssertTrue(client.hasImages())
        XCTAssertNotNil(client.pastedImage())
        XCTAssertTrue(["image/png", "image/jpeg"].contains(client.pastedImage()?.mime ?? ""))
    }

    func testPasteValidationDoesNotReadClipboardContents() {
        let view = ComposerNSTextView()
        view.pasteboard.hasFiles = { true }
        view.pasteboard.fileURLs = { XCTFail("Validation must not read files"); return [] }
        view.pasteboard.pastedImage = { XCTFail("Validation must not read images"); return nil }
        let item = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "")
        XCTAssertTrue(view.validateUserInterfaceItem(item))
    }

    func testPasteForwardsEveryCopiedFile() {
        let view = ComposerNSTextView()
        let files = [URL(fileURLWithPath: "/tmp/one.png"), URL(fileURLWithPath: "/tmp/two.pdf")]
        view.pasteboard.hasFiles = { true }
        view.pasteboard.hasImages = { true }
        view.pasteboard.pastedImage = { XCTFail("File URLs take precedence"); return nil }
        view.pasteboard.fileURLs = { files }
        var received: [URL] = []
        view.onFiles = { received = $0 }
        view.paste(nil)
        XCTAssertEqual(received, files)
    }

    func testPasteboardExposesCopiedFilesWithoutTreatingThemAsImages() {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        let files = [URL(fileURLWithPath: "/tmp/one.png"), URL(fileURLWithPath: "/tmp/two.pdf")]
        board.clearContents()
        board.writeObjects(files.map { $0 as NSURL })
        let client = PasteboardClient.macPasteboard(board)
        XCTAssertTrue(client.hasFiles())
        XCTAssertFalse(client.hasImages())
        XCTAssertEqual(client.fileURLs(), files)
    }

    func testPredictiveTextSettingUpdatesInlinePredictionAndCompletion() {
        let view = ComposerNSTextView()
        view.applyPredictiveText(false)
        XCTAssertEqual(view.inlinePredictionType, .no)
        XCTAssertFalse(view.isAutomaticTextCompletionEnabled)

        view.applyPredictiveText(true)
        XCTAssertEqual(view.inlinePredictionType, .default)
        XCTAssertTrue(view.isAutomaticTextCompletionEnabled)
    }

    func testPastedImageFilesAreClassifiedForInlineStaging() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = dir.appendingPathComponent("shot.png")
        let jpg = dir.appendingPathComponent("photo.jpg")
        let pdf = dir.appendingPathComponent("doc.pdf")
        let folder = dir.appendingPathComponent("folder.png")
        let missing = dir.appendingPathComponent("missing.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: png)
        try Data([0xFF, 0xD8, 0xFF]).write(to: jpg)
        try Data("%PDF".utf8).write(to: pdf)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        XCTAssertTrue(MacPastedFiles.areAllImageFiles([png]))
        XCTAssertTrue(MacPastedFiles.areAllImageFiles([png, jpg]))
        XCTAssertFalse(MacPastedFiles.areAllImageFiles([]))
        XCTAssertFalse(MacPastedFiles.areAllImageFiles([pdf]))
        XCTAssertFalse(MacPastedFiles.areAllImageFiles([png, pdf]))
        XCTAssertFalse(MacPastedFiles.areAllImageFiles([folder]))

        let loaded = MacPastedFiles.load([png, missing])
        XCTAssertEqual(loaded.files, [MacPastedFiles.LoadedFile(name: "shot.png", mime: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))])
        XCTAssertEqual(loaded.unreadable, ["missing.png"])
    }

}
