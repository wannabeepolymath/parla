import Foundation

public enum ProjectWords {
    private static let skippedDirectories: Set<String> = [
        "node_modules", ".build", "build", "dist", "DerivedData", "Pods", "vendor", "target", ".git"
    ]
    private static let maxFileBytes = 512 * 1024
    private static let maxFiles = 2_000

    private static let declarations: [String: NSRegularExpression] = {
        var patterns: [String: NSRegularExpression] = [:]
        func register(_ extensions: [String], _ keywords: String) {
            let pattern = try! NSRegularExpression(pattern: #"\b(?:\#(keywords))\s+([\p{L}_][\p{L}\p{N}_]*)\b"#)
            for ext in extensions { patterns[ext] = pattern }
        }
        register(["swift", "kt"], "class|struct|enum|protocol|actor|func|fun|object|interface|typealias")
        register(["ts", "tsx", "js", "jsx"], "class|interface|type|enum|function|const")
        register(["py"], "class|def")
        register(["go"], "func|type")
        register(["rs"], "fn|struct|enum|trait|type|mod")
        return patterns
    }()

    public static func scan(_ folder: URL) -> [String] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        guard folder.isFileURL, (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                          options: [.skipsHiddenFiles]) else { return [] }

        var sources: [URL] = []
        for case let url as URL in entries {
            if Task.isCancelled { return [] }
            guard let info = try? url.resourceValues(forKeys: keys), info.isSymbolicLink == false else {
                entries.skipDescendants()
                continue
            }
            if info.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) { entries.skipDescendants() }
                continue
            }
            guard info.isRegularFile == true, declarations[url.pathExtension.lowercased()] != nil,
                  let size = info.fileSize, size <= maxFileBytes else { continue }
            sources.append(url)
            if sources.count == maxFiles { break }
        }

        // Read one source at a time, even for a project full of large files.
        return names(in: sources.lazy.compactMap { url in
            guard !Task.isCancelled, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return (url.lastPathComponent, text)
        })
    }

    private static let identifier = try! NSRegularExpression(pattern: #"[\p{L}_][\p{L}\p{N}_]*"#)

    static func names(in files: some Sequence<(String, String)>) -> [String] {
        var candidates: Set<String> = []
        var uses: [String: Int] = [:]
        func admit(_ name: String) {
            guard (4...40).contains(name.count), !name.hasPrefix("_"),
                  name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                  name.contains(where: \.isLetter), name.utf8.count <= VocabularyHints.maxHintBytes else { return }
            let mixedCase = name.contains(where: \.isLowercase) && name.dropFirst().contains(where: \.isUppercase)
            if mixedCase || name.contains("_") || name.contains(where: \.isNumber) { candidates.insert(name) }
        }
        for (fileName, text) in files {
            let file = fileName as NSString
            guard let pattern = declarations[file.pathExtension.lowercased()] else { continue }
            admit(file.deletingPathExtension)
            uses[file.deletingPathExtension, default: 0] += 1
            autoreleasepool {
                let source = text as NSString
                let whole = NSRange(location: 0, length: source.length)
                for match in pattern.matches(in: text, range: whole) { admit(source.substring(with: match.range(at: 1))) }
                // ponytail: counts every identifier-shaped word, comments and strings included. Enough to rank by how much a name is used.
                for match in identifier.matches(in: text, range: whole) { uses[source.substring(with: match.range), default: 0] += 1 }
            }
        }
        let ranked = candidates.sorted { a, b in
            let (x, y) = (uses[a] ?? 0, uses[b] ?? 0)
            return x == y ? a < b : x > y
        }
        return Array(ranked.prefix(40))
    }
}
