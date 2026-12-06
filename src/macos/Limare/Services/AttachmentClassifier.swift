import Foundation
import UniformTypeIdentifiers

public struct AttachmentClassification: Sendable, Equatable {
    public let kind: ChatAttachmentKind
    public let mimeType: String
    public let contentTypeIdentifier: String?
}

public enum AttachmentClassifier {
    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "json", "yaml", "yml", "xml", "csv", "log",
        "swift", "js", "ts", "tsx", "jsx", "py", "rb", "go", "rs", "java",
        "kt", "c", "cpp", "h", "hpp", "css", "html", "sh"
    ]

    public static func classify(url: URL) -> AttachmentClassification {
        let ext = url.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        let kind: ChatAttachmentKind
        if type?.conforms(to: .image) == true { kind = .image }
        else if type?.conforms(to: .pdf) == true { kind = .pdf }
        else if type?.conforms(to: .audio) == true { kind = .audio }
        else if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true { kind = .video }
        else if type?.conforms(to: .archive) == true { kind = .archive }
        else if type?.conforms(to: .text) == true || textExtensions.contains(ext) { kind = .text }
        else { kind = .other }
        return AttachmentClassification(
            kind: kind,
            mimeType: type?.preferredMIMEType ?? fallbackMIME(kind: kind),
            contentTypeIdentifier: type?.identifier
        )
    }

    public static func isTextClipping(attachment: ChatAttachment) -> Bool {
        if attachment.contentTypeIdentifier == "com.apple.finder.textclipping" {
            return true
        }
        let nameExt = (attachment.filename as NSString).pathExtension.lowercased()
        let pathExt = (attachment.relativePath as NSString).pathExtension.lowercased()
        return nameExt == "textclipping" || pathExt == "textclipping"
    }

    public static func isTextClipping(url: URL, classification: AttachmentClassification? = nil) -> Bool {
        let resolved = classification ?? classify(url: url)
        return resolved.contentTypeIdentifier == "com.apple.finder.textclipping"
            || url.pathExtension.lowercased() == "textclipping"
    }

    /// Extracts plain text from an Apple `.textClipping` property list (`UTI-Data`),
    /// returning `nil` if the file exceeds `maxBytes` or does not contain a readable text entry.
    public static func extractTextClippingText(from url: URL, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1),
              data.count <= maxBytes else {
            return nil
        }
        return extractTextClippingText(from: data)
    }

    /// Extracts plain text from Apple `.textClipping` property list bytes (`UTI-Data`).
    public static func extractTextClippingText(from data: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let utiData = plist["UTI-Data"] as? [String: Any] else {
            return nil
        }

        let keysAndEncodings: [(String, String.Encoding)] = [
            ("public.utf8-plain-text", .utf8),
            ("public.utf16-plain-text", .utf16),
            ("public.plain-text", .utf8)
        ]
        for (key, encoding) in keysAndEncodings {
            guard let raw = utiData[key] else { continue }
            if let str = raw as? String, !str.isEmpty {
                return str
            }
            if let rawData = raw as? Data,
               let str = String(data: rawData, encoding: encoding),
               !str.isEmpty {
                return str
            }
        }
        return nil
    }

    private static func fallbackMIME(kind: ChatAttachmentKind) -> String {
        switch kind {
        case .image: "image/*"
        case .text: "text/plain"
        case .pdf: "application/pdf"
        case .audio: "audio/*"
        case .video: "video/*"
        case .archive: "application/octet-stream"
        case .other: "application/octet-stream"
        }
    }
}
