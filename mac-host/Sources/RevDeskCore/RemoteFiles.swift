import Foundation

/// A failed file operation; `message` is shown on the tablet as is.
public struct RemoteFileError: Error, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

/// The tablet's view of the Mac's files: everything under one root folder (the user's home), and
/// nothing outside it. Paths on the wire are relative to the root, "/"-separated, "" for the root
/// itself. A path that leaves the root, by "..", or by a symbolic link that points elsewhere, is
/// refused.
///
/// Not thread-safe; the host uses it from one serial queue.
public final class RemoteFiles {
    public let root: URL
    private let rootPath: String
    private let fileManager = FileManager.default
    /// Moves an item to the Trash; replaceable so tests do not fill the user's Trash.
    private let trash: (URL) throws -> Void

    public init(root: URL, trash: ((URL) throws -> Void)? = nil) {
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        self.root = resolved
        self.rootPath = resolved.path
        let fileManager = self.fileManager
        self.trash = trash ?? { url in try fileManager.trashItem(at: url, resultingItemURL: nil) }
    }

    // MARK: - Paths

    /// Checks a single file or folder name that the tablet chose.
    public static func validName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return validComponent(name) ? name : nil
    }

    /// One path component as it is on disk (spaces kept): not empty, ".", "..", and no "/" or NUL.
    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
            && name.utf8.count <= 255
    }

    /// The URL for a relative path, which must stay inside the root once links are resolved.
    public func resolve(_ relative: String) throws -> URL {
        var url = root
        for part in relative.split(separator: "/", omittingEmptySubsequences: true) {
            let name = String(part)
            guard Self.validComponent(name) else { throw RemoteFileError("Invalid path.") }
            url.appendPathComponent(name)
        }
        let real = url.resolvingSymlinksInPath().standardizedFileURL
        guard contains(real) else { throw RemoteFileError("Outside the Home folder: not allowed.") }
        return url
    }

    /// The wire path of a URL inside the root.
    public func relativePath(of url: URL) -> String {
        let path = url.standardizedFileURL.path
        guard path.count > rootPath.count, path.hasPrefix(rootPath + "/") else { return "" }
        return String(path.dropFirst(rootPath.count + 1))
    }

    private func contains(_ real: URL) -> Bool {
        let path = real.path
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    private func existing(_ relative: String) throws -> URL {
        let url = try resolve(relative)
        guard fileManager.fileExists(atPath: url.path) else { throw RemoteFileError("Not found: \(url.lastPathComponent)") }
        return url
    }

    private func isDirectory(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    // MARK: - Operations

    /// Bytes of entries one list response may carry, well under the 64 KiB control frame.
    public static let listPageBudget = 48 * 1024

    /// `{"path", "entries": [{"name", "dir", "size", "mtime" (ms), "link"}], "total", "next"?}`; folders
    /// first, then by name. A big folder comes in pages: entries from `from` up to `budget` bytes of
    /// JSON, and `next` is where the following page starts.
    public func list(_ relative: String, showHidden: Bool, from: Int = 0,
                     budget: Int = RemoteFiles.listPageBudget) throws -> [String: Any] {
        let dir = try existing(relative)
        guard isDirectory(dir) else { throw RemoteFileError("Not a folder: \(dir.lastPathComponent)") }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey, .isPackageKey]
        let items: [URL]
        do {
            items = try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                        options: showHidden ? [] : [.skipsHiddenFiles])
        } catch {
            throw RemoteFileError("Folder could not be read (macOS permissions ?): \(dir.lastPathComponent)")
        }
        var entries: [[String: Any]] = []
        for item in items {
            let values = try? item.resourceValues(forKeys: Set(keys))
            let link = values?.isSymbolicLink ?? false
            // A link counts as what it points to, and only if that stays inside the root.
            var folder = values?.isDirectory ?? false
            if link {
                let target = item.resolvingSymlinksInPath().standardizedFileURL
                guard contains(target) else { continue }
                folder = isDirectory(target)
            }
            let mtime = values?.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1_000) } ?? 0
            entries.append([
                "name": item.lastPathComponent,
                "dir": folder && !(values?.isPackage ?? false),
                "size": Int64(values?.fileSize ?? 0),
                "mtime": mtime,
                "link": link,
            ])
        }
        entries.sort { a, b in
            let ad = a["dir"] as? Bool ?? false, bd = b["dir"] as? Bool ?? false
            if ad != bd { return ad }
            return (a["name"] as? String ?? "").localizedStandardCompare(b["name"] as? String ?? "") == .orderedAscending
        }
        let start = min(max(from, 0), entries.count)
        var page: [[String: Any]] = []
        var used = 0
        var index = start
        while index < entries.count {
            let size = RemoteJSON.encode(entries[index]).count + 1
            if used + size > budget && !page.isEmpty { break }
            page.append(entries[index])
            used += size
            index += 1
        }
        var result: [String: Any] = ["path": relativePath(of: dir), "entries": page, "total": entries.count]
        if index < entries.count { result["next"] = index }
        return result
    }

    public func makeFolder(in parent: String, name rawName: String) throws -> String {
        guard let name = Self.validName(rawName) else { throw RemoteFileError("Invalid folder name.") }
        let dir = try existing(parent)
        let target = dir.appendingPathComponent(name)
        guard !fileManager.fileExists(atPath: target.path) else { throw RemoteFileError("\(name) already exists") }
        do {
            try fileManager.createDirectory(at: target, withIntermediateDirectories: false)
        } catch {
            throw RemoteFileError("Folder could not be created: \(error.localizedDescription)")
        }
        return relativePath(of: target)
    }

    public func rename(_ relative: String, to rawName: String) throws -> String {
        guard !relative.isEmpty else { throw RemoteFileError("The Home folder cannot be renamed.") }
        guard let name = Self.validName(rawName) else { throw RemoteFileError("Invalid name.") }
        let item = try existing(relative)
        let target = item.deletingLastPathComponent().appendingPathComponent(name)
        if target.path == item.path { return relative }
        // A change of case only ("a.txt" → "A.txt") is the same file on APFS' default volume.
        let caseOnly = target.path.lowercased() == item.path.lowercased()
        guard caseOnly || !fileManager.fileExists(atPath: target.path) else { throw RemoteFileError("\(name) already exists") }
        do {
            try fileManager.moveItem(at: item, to: target)
        } catch {
            throw RemoteFileError("Cannot rename: \(error.localizedDescription)")
        }
        return relativePath(of: target)
    }

    /// Moves each item to the Mac's Trash (so it can be put back). Returns how many went.
    public func moveToTrash(_ relatives: [String]) throws -> Int {
        var moved = 0
        for relative in relatives {
            guard !relative.isEmpty else { throw RemoteFileError("The Home folder could not be deleted.") }
            let item = try existing(relative)
            do {
                try trash(item)
                moved += 1
            } catch {
                throw RemoteFileError("Cannot be moved to Trash: \(item.lastPathComponent)")
            }
        }
        return moved
    }

    /// A file inside the root to read for a download.
    public func fileForDownload(_ relative: String) throws -> (url: URL, size: UInt64) {
        let item = try existing(relative)
        guard !isDirectory(item) else { throw RemoteFileError("The folder could not be downloaded yet; downloading the files.") }
        let size = (try? fileManager.attributesOfItem(atPath: item.path)[.size] as? NSNumber)?.uint64Value ?? 0
        return (item, size)
    }

    /// Where an upload named `rawName` lands in `parent`: the name itself, or "name 2.ext", "name 3.ext"…
    /// when it is taken (an upload never replaces a file).
    public func uploadTarget(in parent: String, name rawName: String) throws -> URL {
        guard let name = Self.validName(rawName) else { throw RemoteFileError("Invalid file name.") }
        let dir = try existing(parent)
        guard isDirectory(dir) else { throw RemoteFileError("Not a folder: \(dir.lastPathComponent)") }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = dir.appendingPathComponent(name)
        var n = 2
        while fileManager.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = dir.appendingPathComponent(numbered)
            n += 1
        }
        return candidate
    }
}
