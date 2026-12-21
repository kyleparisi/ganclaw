import SwiftUI
import UIKit
import XCTest
@testable import Ganclaw

@MainActor
final class ComposerPasteTests: XCTestCase {
    func testImagePasteOffersPasteWithoutReadingClipboard() {
        let view = ImagePasteTextView()
        view.pasteboard.hasImages = { true }
        view.pasteboard.pastedImage = {
            XCTFail("The edit menu must not read the image")
            return nil
        }
        XCTAssertTrue(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
    }

    func testImagePasteHandsOverTheClipboardImageAndPreservesDraftAndSelection() {
        let view = ImagePasteTextView()
        view.text = "Draft caption"
        view.selectedRange = NSRange(location: 6, length: 7)
        let image = PastedImage(data: Data([1, 2, 3]), mime: "image/png", name: "pasted.png")
        view.pasteboard.hasImages = { true }
        view.pasteboard.pastedImage = { image }
        var pasted: PastedImage?
        view.onImage = { pasted = $0 }

        view.paste(nil)

        XCTAssertEqual(pasted, image)
        XCTAssertEqual(view.text, "Draft caption")
        XCTAssertEqual(view.selectedRange, NSRange(location: 6, length: 7))
    }

    func testUnavailableImageDoesNotStageAttachmentOrChangeDraft() {
        let view = ImagePasteTextView()
        view.text = "Draft"
        view.pasteboard.hasImages = { true }
        view.pasteboard.pastedImage = { nil }
        view.onImage = { _ in XCTFail("No image was available") }

        view.paste(nil)

        XCTAssertEqual(view.text, "Draft")
    }

    // MARK: Focus

    private func composer(focused: Binding<Bool>) -> ComposerTextView {
        ComposerTextView(text: .constant(""), focused: focused, placeholder: "Message", pasteboard: .inert, onImage: { _ in })
    }

    func testFocusChangesFromUIKitAreReportedOnce() {
        var focused = false
        var writes: [Bool] = []
        let binding = Binding(get: { focused }, set: { focused = $0; writes.append($0) })
        let coordinator = composer(focused: binding).makeCoordinator()
        let view = UITextView()

        coordinator.textViewDidBeginEditing(view)
        coordinator.textViewDidBeginEditing(view)
        coordinator.textViewDidEndEditing(view)
        coordinator.textViewDidEndEditing(view)

        XCTAssertEqual(writes, [true, false])
    }

    func testFocusCallbacksDuringSyncDoNotWriteBack() {
        var writes = 0
        let binding = Binding(get: { false }, set: { _ in writes += 1 })
        let coordinator = composer(focused: binding).makeCoordinator()

        coordinator.syncing = true
        coordinator.textViewDidBeginEditing(UITextView())
        coordinator.syncing = false

        XCTAssertEqual(writes, 0)
    }

    func testFocusRequestWithoutAWindowIsKeptForLater() {
        // Becoming first responder needs a window; didMoveToWindow applies
        // the request then. test_app.py covers that path on a simulator.
        let view = ImagePasteTextView()
        view.setWantsFocus(true)
        XCTAssertTrue(view.wantsFocus)
        XCTAssertFalse(view.isFirstResponder)
        view.setWantsFocus(false)
        XCTAssertFalse(view.wantsFocus)
    }

    func testEndingEditingClearsPendingFocusFlag() {
        var focused = true
        let binding = Binding(get: { focused }, set: { focused = $0 })
        let coordinator = composer(focused: binding).makeCoordinator()
        let view = ImagePasteTextView()
        view.setWantsFocus(true)
        XCTAssertTrue(view.wantsFocus)

        coordinator.textViewDidEndEditing(view)

        XCTAssertFalse(view.wantsFocus)
        XCTAssertFalse(focused)
    }

    func testPredictiveTextSettingUpdatesInlinePredictionAndAutocorrect() {
        let view = ImagePasteTextView()
        view.applyPredictiveText(false)
        XCTAssertEqual(view.inlinePredictionType, .no)
        XCTAssertEqual(view.autocorrectionType, .no)
        XCTAssertEqual(view.spellCheckingType, .no)

        view.applyPredictiveText(true)
        XCTAssertEqual(view.inlinePredictionType, .default)
        XCTAssertEqual(view.autocorrectionType, .default)
        XCTAssertEqual(view.spellCheckingType, .default)
    }
}

final class PastedImageTests: XCTestCase {
    private func image(width: Int, height: Int, alpha: Bool, orientation: UIImage.Orientation = .up) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !alpha
        let base = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return UIImage(cgImage: base.cgImage!, scale: 1, orientation: orientation)
    }

    private func pixels(_ data: Data) throws -> (Int, Int) {
        let cg = try XCTUnwrap(UIImage(data: data)?.cgImage)
        return (cg.width, cg.height)
    }

    func testClipboardPNGBytesPassThroughUnchanged() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 9, 9, 9])
        let result = try XCTUnwrap(PastedImage.make(png: png, image: image(width: 4, height: 2, alpha: false)))
        XCTAssertEqual(result, PastedImage(data: png, mime: "image/png", name: "pasted.png"))
    }

    func testOpaqueImageIsUprightJPEGAtPixelSize() throws {
        let rotated = image(width: 4, height: 2, alpha: false, orientation: .right)
        let result = try XCTUnwrap(PastedImage.make(png: nil, image: rotated))
        XCTAssertEqual(result.mime, "image/jpeg")
        XCTAssertEqual(result.name, "pasted.jpg")
        let (w, h) = try pixels(result.data)
        XCTAssertEqual(w, 2, "orientation is drawn into the pixels")
        XCTAssertEqual(h, 4)
    }

    func testTransparentImageStaysPNG() throws {
        let result = try XCTUnwrap(PastedImage.make(png: nil, image: image(width: 3, height: 5, alpha: true)))
        XCTAssertEqual(result.mime, "image/png")
        let (w, h) = try pixels(result.data)
        XCTAssertEqual(w, 3)
        XCTAssertEqual(h, 5)
    }

    func testRetinaImageKeepsItsPixelsRegardlessOfDeviceScale() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        let retina = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2), format: format).image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let result = try XCTUnwrap(PastedImage.make(png: nil, image: retina))
        let (w, h) = try pixels(result.data)
        XCTAssertEqual(w, 6)
        XCTAssertEqual(h, 6)
    }

    func testSameInputGivesSameBytes() {
        let source = image(width: 8, height: 6, alpha: false, orientation: .left)
        XCTAssertEqual(PastedImage.make(png: nil, image: source), PastedImage.make(png: nil, image: source))
    }

    func testNoImageGivesNothing() {
        XCTAssertNil(PastedImage.make(png: nil, image: nil))
        XCTAssertNil(PastedImage.make(png: Data(), image: nil))
    }
}

private final class DraftUploadMockProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.handler?(request) ?? (200, Data(#"{"ok":true}"#.utf8))
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func readRequestBody(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while stream.hasBytesAvailable {
        let n = stream.read(&buffer, maxLength: buffer.count)
        if n <= 0 { break }
        data.append(buffer, count: n)
    }
    return data
}

@MainActor
final class InlineDraftAttachmentStoreTests: XCTestCase {
    private func makeConnectedStore(handler: @escaping (URLRequest) -> (Int, Data)) -> (AppStore, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DraftUploadMockProtocol.self]
        let session = URLSession(configuration: config)
        DraftUploadMockProtocol.handler = handler
        let store = AppStore(platform: .inert)
        store.makeClient = { APIClient(baseURL: $0, token: $1, session: session) }
        store.connect(Credentials(server: URL(string: "https://gateway.example")!, token: "test-token", deviceName: "Test"))
        return (store, session)
    }

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(what)", file: file, line: line)
    }

    func testInlinePastedImageUploadsAndSendsWithDraftWithoutOpeningAttachSheet() async throws {
        var sentPayload: [String: Any]?
        let (store, session) = makeConnectedStore { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/app/v1/threads/support/files"):
                return (200, Data(#"{"file":{"id":"file-1","name":"pasted.png","mime":"image/png","size":4}}"#.utf8))
            case ("POST", "/app/v1/threads/support/messages"):
                sentPayload = (try? JSONSerialization.jsonObject(with: readRequestBody(request))) as? [String: Any]
                return (200, Data(#"{"message":{"id":7,"thread":"support","role":"user","text":"Check this","files":[{"id":"file-1","name":"pasted.png","mime":"image/png","size":4}],"actions":[],"status":"done","created_at":"2026-11-01T00:00:00Z","updated_at":"2026-11-01T00:00:00Z"}}"#.utf8))
            default:
                return (200, Data(#"{"agents":[],"jobs":[],"runs":[],"commands":[],"device":{"id":"d1","name":"Test"}}"#.utf8))
            }
        }
        defer {
            store.unpair(reason: "")
            session.invalidateAndCancel()
            DraftUploadMockProtocol.handler = nil
        }

        let png = Data([0x89, 0x50, 0x4E, 0x47])
        store.send(.draft("support", "Check this"))
        store.addDraftAttachment(agent: "support", name: "pasted.png", mime: "image/png", data: png)

        XCTAssertFalse(store.state.attach.presented)
        let stagedID = try XCTUnwrap(store.state.thread("support").draftAttachments.first?.id)
        XCTAssertEqual(store.draftAttachmentData(for: stagedID), png)

        try await waitUntil("inline upload") { store.state.thread("support").draftAttachments.first?.file?.id == "file-1" }
        XCTAssertTrue(store.state.thread("support").canSend)

        await store.sendDraft("support")

        XCTAssertEqual(sentPayload?["text"] as? String, "Check this")
        XCTAssertEqual(sentPayload?["file_ids"] as? [String], ["file-1"])
        XCTAssertEqual(store.state.thread("support").draft, "")
        XCTAssertTrue(store.state.thread("support").draftAttachments.isEmpty)
        XCTAssertNil(store.draftAttachmentData(for: stagedID))
    }

    func testInlinePastedImageCanBeSentWithoutTextAndRemovedBeforeSending() async throws {
        var sentPayload: [String: Any]?
        let (store, session) = makeConnectedStore { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/app/v1/threads/support/files"):
                return (200, Data(#"{"file":{"id":"file-2","name":"solo.png","mime":"image/png","size":3}}"#.utf8))
            case ("POST", "/app/v1/threads/support/messages"):
                sentPayload = (try? JSONSerialization.jsonObject(with: readRequestBody(request))) as? [String: Any]
                return (200, Data(#"{"message":{"id":8,"thread":"support","role":"user","text":"","files":[{"id":"file-2","name":"solo.png","mime":"image/png","size":3}],"actions":[],"status":"done","created_at":"2026-11-01T00:00:00Z","updated_at":"2026-11-01T00:00:00Z"}}"#.utf8))
            default:
                return (200, Data(#"{"agents":[],"jobs":[],"runs":[],"commands":[],"device":{"id":"d1","name":"Test"}}"#.utf8))
            }
        }
        defer {
            store.unpair(reason: "")
            session.invalidateAndCancel()
            DraftUploadMockProtocol.handler = nil
        }

        store.addDraftAttachment(agent: "support", name: "drop.png", mime: "image/png", data: Data([1, 2]))
        let removedID = try XCTUnwrap(store.state.thread("support").draftAttachments.first?.id)
        store.removeDraftAttachment("support", id: removedID)
        XCTAssertTrue(store.state.thread("support").draftAttachments.isEmpty)
        XCTAssertNil(store.draftAttachmentData(for: removedID))
        XCTAssertFalse(store.state.thread("support").canSend)

        store.addDraftAttachment(agent: "support", name: "solo.png", mime: "image/png", data: Data([1, 2, 3]))
        try await waitUntil("solo upload") { store.state.thread("support").draftAttachments.first?.file?.id == "file-2" }
        XCTAssertTrue(store.state.thread("support").canSend)

        await store.sendDraft("support")
        XCTAssertEqual(sentPayload?["text"] as? String, "")
        XCTAssertEqual(sentPayload?["file_ids"] as? [String], ["file-2"])
        XCTAssertTrue(store.state.thread("support").draftAttachments.isEmpty)
    }

    func testFailedInlineImageUploadCanBeRetried() async throws {
        var attempts = 0
        let (store, session) = makeConnectedStore { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/app/v1/threads/support/files"):
                attempts += 1
                if attempts == 1 {
                    return (500, Data(#"{"error":{"code":"failed","message":"Temporary upload error"}}"#.utf8))
                }
                return (200, Data(#"{"file":{"id":"file-retry","name":"pasted.png","mime":"image/png","size":3}}"#.utf8))
            default:
                return (200, Data(#"{"agents":[],"jobs":[],"runs":[],"commands":[],"device":{"id":"d1","name":"Test"}}"#.utf8))
            }
        }
        defer {
            store.unpair(reason: "")
            session.invalidateAndCancel()
            DraftUploadMockProtocol.handler = nil
        }

        store.addDraftAttachment(agent: "support", name: "pasted.png", mime: "image/png", data: Data([1, 2, 3]))
        let id = try XCTUnwrap(store.state.thread("support").draftAttachments.first?.id)

        try await waitUntil("upload failure") { store.state.thread("support").draftAttachments.first?.error != nil }
        XCTAssertEqual(store.state.thread("support").draftAttachments.first?.error, "Temporary upload error")
        XCTAssertFalse(store.state.thread("support").canSend)
        XCTAssertNotNil(store.draftAttachmentData(for: id))

        store.retryDraftAttachment(agent: "support", id: id)
        try await waitUntil("retried upload") { store.state.thread("support").draftAttachments.first?.file?.id == "file-retry" }
        XCTAssertNil(store.state.thread("support").draftAttachments.first?.error)
        XCTAssertTrue(store.state.thread("support").canSend)
    }

    func testImagePastedWhileSendingSurvivesSendAndLateCancelledUploadsAreIgnored() async throws {
        let sendEntered = DispatchSemaphore(value: 0)
        let releaseSend = DispatchSemaphore(value: 0)
        var uploadCount = 0
        let (store, session) = makeConnectedStore { request in
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/app/v1/threads/support/files"):
                uploadCount += 1
                let n = uploadCount
                return (200, Data(#"{"file":{"id":"file-\#(n)","name":"img-\#(n).png","mime":"image/png","size":3}}"#.utf8))
            case ("POST", "/app/v1/threads/support/messages"):
                sendEntered.signal()
                _ = releaseSend.wait(timeout: .now() + 5)
                return (200, Data(#"{"message":{"id":9,"thread":"support","role":"user","text":"first","files":[{"id":"file-1","name":"img-1.png","mime":"image/png","size":3}],"actions":[],"status":"done","created_at":"2026-11-01T00:00:00Z","updated_at":"2026-11-01T00:00:00Z"}}"#.utf8))
            default:
                return (200, Data(#"{"agents":[],"jobs":[],"runs":[],"commands":[],"device":{"id":"d1","name":"Test"}}"#.utf8))
            }
        }
        defer {
            releaseSend.signal()
            store.unpair(reason: "")
            session.invalidateAndCancel()
            DraftUploadMockProtocol.handler = nil
        }

        store.send(.draft("support", "first"))
        store.addDraftAttachment(agent: "support", name: "img-1.png", mime: "image/png", data: Data([1, 2, 3]))
        try await waitUntil("first upload") { store.state.thread("support").draftAttachments.first?.file?.id == "file-1" }

        let sendTask = Task { await store.sendDraft("support") }
        try await waitUntil("send in flight") { sendEntered.wait(timeout: .now()) == .success }

        // Paste a second image while the first message is still being sent.
        store.addDraftAttachment(agent: "support", name: "img-2.png", mime: "image/png", data: Data([4, 5, 6]))
        let secondID = try XCTUnwrap(store.state.thread("support").draftAttachments.last?.id)
        releaseSend.signal()
        await sendTask.value

        try await waitUntil("second upload") {
            store.state.thread("support").draftAttachments.first(where: { $0.id == secondID })?.file?.id == "file-2"
        }
        XCTAssertEqual(store.state.thread("support").draftAttachments.map(\.id), [secondID])
        XCTAssertNotNil(store.draftAttachmentData(for: secondID))

        // Unpairing cancels any in-flight upload and leaves no stale draft attachments.
        store.addDraftAttachment(agent: "support", name: "img-3.png", mime: "image/png", data: Data([7, 8, 9]))
        store.unpair(reason: "")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(store.state.thread("support").draftAttachments.isEmpty)
        XCTAssertNil(store.draftAttachmentData(for: secondID))
    }
}
