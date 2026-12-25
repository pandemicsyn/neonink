import Darwin
import Foundation
#if canImport(UniformTypeIdentifiers)
    import UniformTypeIdentifiers
#endif

enum DocumentPathUtilities {
    /// Check the pinned directory itself. A path lookup can race with a rename.
    static func isFinderVisible(directoryFD: Int32) -> Bool {
        var info = stat()
        return fstat(directoryFD, &info) == 0 && info.st_flags & UInt32(UF_HIDDEN) == 0
    }

    /// Returns `true` when `component` uses a macOS package directory extension (such as `.bundle`,
    /// `.app`, `.rtfd`, `.xcodeproj`, `.xcworkspace`, `.pages`), matching `FileManager`'s
    /// `.skipsPackageDescendants` behavior even before the directory exists on disk.
    static func isPackageDirectoryName(_ component: String) -> Bool {
        let ext = (component as NSString).pathExtension
        guard !ext.isEmpty else { return false }
        #if canImport(UniformTypeIdentifiers)
            if let type = UTType(filenameExtension: ext, conformingTo: .package), !type.isDynamic {
                return true
            }
        #endif
        return false
    }

    static func hasPackageAncestorComponent(_ components: [String], includeLeaf: Bool = false) -> Bool {
        let dirs = includeLeaf ? components[...] : components.dropLast()
        return dirs.contains(where: isPackageDirectoryName)
    }

    /// Returns `true` when the directory at `path` is treated as a macOS package by `FileManager`
    /// (either via a registered package UTI extension or the Finder bundle bit `isPackageKey`).
    static func isPackageDirectory(atRealPath path: String) -> Bool {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if let values = try? url.resourceValues(forKeys: [.isPackageKey]),
           values.isPackage == true {
            return true
        }
        return isPackageDirectoryName(url.lastPathComponent)
    }

    static func hasPackageAncestorOnDisk(
        realRelativePath: String,
        pinnedRootRealPath: String,
        includeLeaf: Bool = false
    ) -> Bool {
        let components = realRelativePath.unicodeScalars.split(separator: "/").map(String.init)
        let dirs = includeLeaf ? components[...] : components.dropLast()
        guard !dirs.isEmpty else { return false }

        let baseRoot = pinnedRootRealPath == "/"
            ? ""
            : (pinnedRootRealPath.hasSuffix("/") ? String(pinnedRootRealPath.dropLast()) : pinnedRootRealPath)

        var currentPath = baseRoot
        for component in dirs {
            if isPackageDirectoryName(component) {
                return true
            }
            currentPath = "\(currentPath)/\(component)"
            if isPackageDirectory(atRealPath: currentPath) {
                return true
            }
        }
        return false
    }

    static func realPathForFD(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let baseAddress = ptr.baseAddress else { return -1 }
            return Darwin.fcntl(fd, F_GETPATH, baseAddress)
        }
        guard result != -1 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr -> String? in
            guard let baseAddress = ptr.baseAddress else { return nil }
            let path = String(cString: baseAddress)
            return path.isEmpty ? nil : path
        }
    }

    static func relativePath(
        fromRootRealPath root: String,
        toFileRealPath file: String,
        isCaseSensitive: Bool = true
    ) -> String? {
        let normRoot = root.precomposedStringWithCanonicalMapping
        let normFile = file.precomposedStringWithCanonicalMapping
        guard normRoot.unicodeScalars.first == "/", normFile.unicodeScalars.first == "/" else {
            return nil
        }

        let rootComponents = normRoot.unicodeScalars
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String(String.UnicodeScalarView($0)) }
        let fileComponents = normFile.unicodeScalars
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String(String.UnicodeScalarView($0)) }

        guard fileComponents.count > rootComponents.count else {
            return nil
        }

        for index in 0..<rootComponents.count {
            let rootPart = rootComponents[index]
            let filePart = fileComponents[index]
            if isCaseSensitive {
                guard filePart == rootPart else { return nil }
            } else {
                guard filePart.caseInsensitiveCompare(rootPart) == .orderedSame else { return nil }
            }
        }

        let rel = fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
        return rel.isEmpty ? nil : rel
    }
}
