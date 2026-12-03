import Foundation
import UniformTypeIdentifiers

/// Classifies and reads Finder-copied files pasted into the Mac composer.
/// Pure image files stage inline above the text box; non-image or mixed
/// file pastes continue through the attachment sheet.
enum MacPastedFiles {
    struct LoadedFile: Equatable {
        var name: String
        var mime: String
        var data: Data
    }

    struct LoadResult: Equatable {
        var files: [LoadedFile]
        var unreadable: [String]
    }

    static func areAllImageFiles(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy(isImageFile)
    }

    static func isImageFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return false
        }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }

    static func load(_ urls: [URL]) -> LoadResult {
        var loaded: [LoadedFile] = []
        var unreadable: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                unreadable.append(url.lastPathComponent)
                continue
            }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            loaded.append(LoadedFile(name: url.lastPathComponent, mime: mime, data: data))
        }
        return LoadResult(files: loaded, unreadable: unreadable)
    }
}
