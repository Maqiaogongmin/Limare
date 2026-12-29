import Foundation
#if canImport(MarkdownParser) && canImport(JSONRenderCore) && canImport(JSONRenderSwiftUI) && canImport(JSONRenderCatalog)
import JSONRenderCore
#endif

/// Validates top-level ```spec blocks against the same parser, compiler, and component
/// registry used by GenerativeMessageView so broken UI specs can be caught before reaching the user.
enum GenerativeSpecValidator {
    @MainActor
    static func validationError(in source: String) -> String? {
        #if canImport(MarkdownParser) && canImport(JSONRenderCore) && canImport(JSONRenderSwiftUI) && canImport(JSONRenderCatalog)
        guard source.contains("spec"), let parts = GenerativeMessageSegments.split(source) else {
            return nil
        }

        let allowedComponents = Set(GenerativeRegistries.animated.components.keys)
        var issues: [String] = []
        var blockIndex = 0

        for part in parts {
            guard case .block(let block) = part else { continue }
            blockIndex += 1
            let blockIssues = validateBlock(block, allowedComponents: allowedComponents)
            for issue in blockIssues {
                issues.append("Block \(blockIndex): \(issue)")
            }
        }

        guard !issues.isEmpty else { return nil }
        return issues.prefix(8).joined(separator: "\n")
        #else
        return nil
        #endif
    }

    #if canImport(MarkdownParser) && canImport(JSONRenderCore) && canImport(JSONRenderSwiftUI) && canImport(JSONRenderCatalog)
    private static func validateBlock(
        _ block: GenerativeMessageSegments.Block,
        allowedComponents: Set<String>
    ) -> [String] {
        var issues: [String] = []
        var lines = block.input.components(separatedBy: .newlines)
        if block.closed {
            while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.removeLast()
            }
            if let last = lines.last {
                let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 3,
                   let first = trimmed.first,
                   (first == "`" || first == "~"),
                   trimmed.allSatisfy({ $0 == first }) {
                    lines.removeLast()
                }
            }
        }

        for (offset, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let data = line.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                issues.append("line \(offset + 1) is not a valid JSON object")
                continue
            }
            guard let path = parsed["path"] as? String, parsed["op"] is String else {
                issues.append("line \(offset + 1) is missing string 'op' or 'path'")
                continue
            }
            if path == "/root", !(parsed["value"] is String) {
                issues.append("line \(offset + 1) sets /root to a non-string value; /root must be an element key string (e.g. \"main\")")
            }
        }

        let compiler = SpecStreamCompiler()
        _ = compiler.push(block.input)
        let spec = Spec.decodePartial(compiler.getResult())

        if spec.root.isEmpty {
            if !issues.contains(where: { $0.contains("/root") }) {
                issues.append("missing non-empty string /root key")
            }
        } else if let rootElement = spec.elements[spec.root] {
            if !allowedComponents.contains(rootElement.type) {
                issues.append("root element '\(spec.root)' uses unsupported component '\(rootElement.type)'")
            }
        } else {
            issues.append("/root key '\(spec.root)' is not defined under /elements/\(spec.root)")
        }

        for key in spec.elements.keys.sorted() {
            guard let element = spec.elements[key] else { continue }
            if !allowedComponents.contains(element.type) {
                issues.append("element '\(key)' uses unsupported component '\(element.type)'")
            }
            for childKey in element.children ?? [] where spec.elements[childKey] == nil {
                issues.append("element '\(key)' references missing child '\(childKey)'")
            }
        }

        return issues
    }
    #endif
}
