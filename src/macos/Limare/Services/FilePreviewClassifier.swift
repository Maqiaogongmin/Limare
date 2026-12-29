import Foundation
import UniformTypeIdentifiers

/// Classifies file URLs into deterministic P0 FilePreviewKind categories
/// and maps files to unified SF Symbols.
public enum FilePreviewClassifier {

    public static func classify(url: URL) -> FilePreviewKind {
        let ext = url.pathExtension.lowercased()
        let filename = url.lastPathComponent.lowercased()

        // 1. Explicit Markdown
        if ["md", "markdown"].contains(ext) {
            return .markdown
        }

        // 2. Explicit HTML
        if ["html", "htm"].contains(ext) {
            return .html
        }

        // 3. Explicit Code Extensions & Special Filenames
        if let codeKind = codeLanguage(for: ext, filename: filename) {
            return .code(language: codeKind)
        }

        // 4. Explicit Image Extensions (SVG belongs to Image, not XML Text)
        if ["png", "jpg", "jpeg", "webp", "gif", "svg"].contains(ext) {
            return .image
        }

        // 5. Explicit PDF
        if ext == "pdf" {
            return .pdf
        }

        // 6. Explicit P0 Text Extensions
        if ["txt", "log", "json", "yaml", "yml", "xml", "env", "ini", "conf", "plist", "properties", "cfg", "ndjson", "jsonl"].contains(ext) {
            return .text
        }

        // 7. Conservative Fallback
        return .unsupported(reason: String(localized: "Preview isn’t available for this file type."))
    }

    private static let structuredConfigExtensions: Set<String> = [
        "json", "yaml", "yml", "xml", "toml"
    ]

    /// Single source of truth for file SF Symbols across the file tree and file cards.
    public static func sfSymbol(for url: URL, kind: FilePreviewKind? = nil) -> String {
        let ext = url.pathExtension.lowercased()
        if structuredConfigExtensions.contains(ext) {
            return "curlybraces"
        }
        switch kind ?? classify(url: url) {
        case .markdown:
            return "doc.text"
        case .code:
            return "chevron.left.forwardslash.chevron.right"
        case .text:
            return "doc.plaintext"
        case .html:
            return "globe"
        case .image:
            return "photo"
        case .pdf:
            return "doc.richtext"
        case .unsupported:
            return "doc"
        }
    }

    private static func codeLanguage(for ext: String, filename: String) -> String? {
        if filename == "dockerfile" || ext == "dockerfile" {
            return "Dockerfile"
        }
        if filename == "makefile" || ext == "makefile" {
            return "Makefile"
        }

        switch ext {
        case "swift": return "Swift"
        case "py", "python": return "Python"
        case "js", "mjs", "cjs": return "JavaScript"
        case "ts", "mts", "cts": return "TypeScript"
        case "tsx": return "TypeScript React"
        case "jsx": return "JavaScript React"
        case "rs": return "Rust"
        case "go": return "Go"
        case "rb": return "Ruby"
        case "java": return "Java"
        case "kt", "kts": return "Kotlin"
        case "c": return "C"
        case "cpp", "cc", "cxx": return "C++"
        case "h", "hpp": return "C/C++ Header"
        case "sh", "bash", "zsh": return "Shell"
        case "css", "scss", "sass", "less": return "CSS"
        case "sql": return "SQL"
        case "graphql", "gql": return "GraphQL"
        case "proto": return "Protobuf"
        case "toml": return "TOML"
        case "lua": return "Lua"
        case "r": return "R"
        case "scala": return "Scala"
        case "php": return "PHP"
        default: return nil
        }
    }
}
