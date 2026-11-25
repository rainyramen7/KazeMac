import Foundation

public enum FileSafety {
    public static let maxAutoAcceptBytes: Int64 = 100 * 1024 * 1024 // 100 MB

    /// Executable / installer extensions that require explicit user confirmation before saving.
    public static let dangerousExtensions: Set<String> = [
        "app", "dmg", "pkg", "mpkg", "command", "sh", "zsh", "bash",
        "scpt", "applescript", "workflow", "apk", "exe", "bat", "msi",
        "jar", "py", "rb", "pl", "dylib", "so"
    ]

    /// Strips path traversal, control characters, path separators, and leading dots.
    public static func sanitizeFileName(_ raw: String) -> String {
        // Take last path component only across both Unix and Windows separators
        let split = raw.split { $0 == "/" || $0 == "\\" }
        var name = split.last.map(String.init) ?? "kaze_file"

        // Remove control characters and null bytes
        name = String(name.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        })

        // Strip leading dots/spaces to prevent hidden dotfiles or ".."
        while name.hasPrefix(".") || name.hasPrefix(" ") {
            name.removeFirst()
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        // Replace remaining hazardous characters
        let forbidden = CharacterSet(charactersIn: ":/\\?%*|\"<>")
        name = name.components(separatedBy: forbidden).joined(separator: "_")

        if name.isEmpty || name == "." || name == ".." {
            return "kaze_file"
        }

        // Cap length while preserving extension
        if name.count > 140 {
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            if !ext.isEmpty && ext.count <= 16 {
                let clipped = String(base.prefix(140 - ext.count - 1))
                return "\(clipped).\(ext)"
            }
            return String(name.prefix(140))
        }
        return name
    }

    public static func requiresConfirmation(fileName: String, sizeBytes: Int64) -> Bool {
        let clean = sanitizeFileName(fileName)
        let ext = (clean as NSString).pathExtension.lowercased()
        if dangerousExtensions.contains(ext) {
            return true
        }
        if sizeBytes > maxAutoAcceptBytes {
            return true
        }
        return false
    }

    public static func downloadsKazeDirectory() -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        return downloads.appendingPathComponent("Kaze", isDirectory: true)
    }

    /// Generates a collision-safe URL inside `directory` without ever escaping it.
    public static func uniqueDestinationURL(in directory: URL, sanitizedName: String) -> URL {
        let safe = sanitizeFileName(sanitizedName)
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(safe)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let ext = (safe as NSString).pathExtension
        let stem = (safe as NSString).deletingPathExtension
        for idx in 2...9999 {
            let numbered = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            candidate = directory.appendingPathComponent(numbered)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(UUID().uuidString)_\(safe)")
    }
}
