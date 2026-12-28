import Foundation
import Synchronization

/// A local Git repository, read without the `git` program.
///
/// ```swift
/// let repository = try GitRepository(at: folder)
/// let commit = try repository.commit("main")
/// for file in try repository.files(of: commit, in: "content") {
///     let bytes = try repository.contents(of: file)
/// }
/// ```
///
/// Nothing is ever written, and nothing that a repository configures is run: no hooks, filters or helpers. So the bytes
/// of a file are those of the commit, without the line endings or Git LFS content that a checkout can have.
///
/// Every object is compared with its name. A repository can name other directories for its objects and references, as
/// linked worktrees and shared clones do. They are followed.
///
/// Replacements from `git replace` are ignored: a commit is read as it was made.
///
/// An instance sees the packs that existed when it was made. After a fetch or `git gc`, make a new one.
public final class GitRepository: Sendable {
    private let gitDirectory: URL, commonDirectory: URL
    private let objectDirectories: [URL], packs: [Pack], format: ObjectFormat
    private let bases = Mutex(Bases())

    /// Opens the repository of a working directory, a linked worktree or a bare repository. `directory` has to be its
    /// top level; the directories above it are not searched.
    public init(at directory: URL) throws {
        let files = FileManager.default
        var git = directory.appendingPathComponent(".git"), isDirectory: ObjCBool = false
        if !files.fileExists(atPath: git.path, isDirectory: &isDirectory) {
            git = directory
        } else if !isDirectory.boolValue {
            // A linked worktree or a submodule.
            guard let line = try Self.text(git)?.split(separator: "\n").first, line.hasPrefix("gitdir: ") else { throw GitError.notARepository }
            git = Self.resolve(line.dropFirst(8), in: directory)
        }
        guard try Self.text(git.appendingPathComponent("HEAD")) != nil else { throw GitError.notARepository }
        let common = try Self.text(git.appendingPathComponent("commondir")).map { Self.resolve($0.trimmingCharacters(in: .newlines), in: git) } ?? git
        guard let config = try Self.text(common.appendingPathComponent("config")) else { throw GitError.notARepository }
        format = try Self.format(config)
        gitDirectory = git; commonDirectory = common

        var directories = [common.appendingPathComponent("objects")], next = 0
        while next < directories.count {
            let alternates = try Self.text(directories[next].appendingPathComponent("info/alternates")) ?? ""
            for line in alternates.split(separator: "\n") where !line.hasPrefix("#") {
                let other = Self.resolve(line, in: directories[next])
                if !directories.contains(other) { directories.append(other) }
            }
            next += 1
            guard directories.count <= 32 else { throw GitError.unsupported("more than 32 object directories") }
        }
        objectDirectories = directories
        packs = try directories.flatMap { [format] directory -> [Pack] in
            let folder = directory.appendingPathComponent("pack")
            guard files.fileExists(atPath: folder.path) else { return [] }
            guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { throw GitError.unreadable("the directory of the packs") }
            return try names.filter { $0.hasPrefix("pack-") && $0.hasSuffix(".idx") }.sorted().map { try Pack(index: folder.appendingPathComponent($0), format) }
        }
    }

    /// Nil if there is no such file. A file that the app may not read is an error and doesn't look like a missing one.
    private static func data(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url, options: .mappedIfSafe) } catch CocoaError.fileReadNoPermission {
            throw GitError.unreadable("a file of the repository")
        } catch { return nil }
    }

    private static func text(_ url: URL) throws -> String? { try data(url).map { String(decoding: $0, as: UTF8.self) } }

    private static func resolve(_ path: some StringProtocol, in directory: URL) -> URL {
        (path.hasPrefix("/") ? URL(fileURLWithPath: String(path)) : directory.appendingPathComponent(String(path))).standardizedFileURL
    }

    /// Like Git, refuses a repository with an extension that it doesn't know.
    private static func format(_ config: String) throws -> ObjectFormat {
        var format = ObjectFormat.sha1, section = ""
        for line in config.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) {
            if line.hasPrefix("[") { section = String(line.prefix { $0 != "]" }.dropFirst()); continue }
            guard let first = line.first, first != "#", first != ";" else { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces.union(["\""])) }
            let value = parts.count > 1 ? parts[1] : "true"
            if section == "core", parts[0] == "repositoryformatversion", !["0", "1"].contains(value) {
                throw GitError.unsupported("the format version \(value.debugDescription)")
            }
            guard section == "extensions" else { continue }
            switch (parts[0], value) {
            case ("objectformat", "sha1"), ("refstorage", "files"): break
            case ("objectformat", "sha256"): format = .sha256
            case ("noop", _), ("partialclone", _), ("preciousobjects", _), ("worktreeconfig", _), ("relativeworktrees", _), ("compatobjectformat", _): break
            case ("refstorage", let value): throw GitError.unsupported("the reference format \(value.debugDescription)")
            case (let name, _): throw GitError.unsupported("the extension \(name.debugDescription)")
            }
        }
        return format
    }

    // MARK: Commits

    /// The commit behind `HEAD`, a branch, a tag, a full reference name or a full object name.
    ///
    /// If a tag and a branch have the same name, the tag wins, as in Git. Abbreviated object names and expressions such
    /// as `main~1` are not supported.
    public func commit(_ name: String) throws -> GitCommit {
        var id = ObjectID(name)
        for candidate in [name, "refs/" + name, "refs/tags/" + name, "refs/heads/" + name, "refs/remotes/" + name] where id == nil {
            id = try reference(candidate)
        }
        guard var id, id.format == format else { throw GitError.unknownRevision(name) }
        // A tag can point to another tag.
        for _ in 0..<10 {
            let (kind, bytes) = try object(id, atMost: 1 << 20)
            switch kind {
            case .commit:
                guard let tree = header("tree", of: bytes) else { throw GitError.damaged("the object \(id)") }
                return GitCommit(id: id, tree: tree)
            case .tag:
                guard let target = header("object", of: bytes) else { throw GitError.damaged("the object \(id)") }
                id = target
            case .tree, .blob: throw GitError.unknownRevision(name)
            }
        }
        throw GitError.unknownRevision(name)
    }

    private func reference(_ name: String, depth: Int = 0) throws -> ObjectID? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard depth <= 5, !name.utf8.contains(0), !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }),
              name.hasPrefix("refs/") || name.utf8.allSatisfy({ (65...90).contains($0) || $0 == 95 }) else { return nil }
        for directory in [gitDirectory, commonDirectory] {
            guard let text = try Self.text(directory.appendingPathComponent(name))?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            if text.hasPrefix("ref: ") { return try reference(String(text.dropFirst(5)), depth: depth + 1) }
            guard let id = ObjectID(text.prefix { !$0.isWhitespace }) else { throw GitError.damaged("the reference \(name.debugDescription)") }
            return id
        }
        let length = format.size * 2
        for line in try (Self.text(commonDirectory.appendingPathComponent("packed-refs")) ?? "").split(separator: "\n")
        where line.utf8.count > length + 1 && line.utf8.dropFirst(length + 1).elementsEqual(name.utf8) {
            return ObjectID(line.prefix(length))
        }
        return nil
    }

    private func header(_ key: String, of bytes: [UInt8]) -> ObjectID? {
        for line in bytes.split(separator: 10, omittingEmptySubsequences: false) {
            if line.isEmpty { return nil }
            if line.starts(with: Array("\(key) ".utf8)) { return ObjectID(String(decoding: line.dropFirst(key.utf8.count + 1), as: UTF8.self)) }
        }
        return nil
    }

    // MARK: Files

    /// All files of a commit below `directory`, in Git's order and without their contents.
    ///
    /// The paths are relative to `directory`. Symbolic links and submodules are part of the list, so that a caller can
    /// decide about them. Throws `CancellationError` if the task is cancelled.
    ///
    /// - Parameters:
    ///   - commit: A commit of this repository.
    ///   - directory: A path inside the commit, or empty for all files.
    ///   - maximum: The most entries, directories included, before it throws ``GitError/tooLarge(_:)``.
    public func files(of commit: GitCommit, in directory: String = "", maximum: Int = 100_000) throws -> [GitFile] {
        var root = commit.tree
        for name in directory.utf8.split(separator: UInt8(ascii: "/")) {
            guard let entry = try tree(root).first(where: { $0.name.elementsEqual(name) }), entry.kind == nil else { throw GitError.directoryNotFound(directory) }
            root = entry.id
        }
        var files: [GitFile] = [], count = 0
        func walk(_ id: ObjectID, _ prefix: String, _ depth: Int) throws {
            try Task.checkCancellation()
            guard depth < 256 else { throw GitError.tooLarge("the depth of the directories") }
            for entry in try tree(id) {
                count += 1
                guard count <= maximum else { throw GitError.tooLarge("the number of files") }
                guard let name = String(validating: entry.name, as: UTF8.self) else { throw GitError.unsupported("a file name that is not UTF-8") }
                if let kind = entry.kind { files.append(GitFile(path: prefix + name, kind: kind, id: entry.id)) }
                else { try walk(entry.id, prefix + name + "/", depth + 1) }
            }
        }
        try walk(root, "", 0)
        return files
    }

    /// The bytes of a file, or the target of a symbolic link.
    ///
    /// - Parameters:
    ///   - file: A file from ``files(of:in:maximum:)``.
    ///   - maximum: The most bytes before it throws ``GitError/tooLarge(_:)``.
    public func contents(of file: GitFile, maximum: Int = 100 << 20) throws -> [UInt8] {
        guard file.kind != .submodule else { throw GitError.missingObject(file.id) }
        let (kind, bytes) = try object(file.id, atMost: maximum)
        guard kind == .blob else { throw GitError.damaged("the object \(file.id)") }
        return bytes
    }

    /// `kind` is nil for a directory.
    private func tree(_ id: ObjectID) throws -> [(name: ArraySlice<UInt8>, kind: GitFile.Kind?, id: ObjectID)] {
        let (kind, bytes) = try object(id, atMost: 64 << 20)
        let damaged = GitError.damaged("the object \(id)")
        guard kind == .tree else { throw damaged }
        var entries: [(name: ArraySlice<UInt8>, kind: GitFile.Kind?, id: ObjectID)] = [], at = 0
        while at < bytes.count {
            guard let space = bytes[at...].firstIndex(of: 32), let zero = bytes[space...].firstIndex(of: 0), zero + format.size < bytes.count else { throw damaged }
            let name = bytes[(space + 1)..<zero]
            guard !name.isEmpty, !name.contains(47), !name.elementsEqual(".".utf8), !name.elementsEqual("..".utf8) else { throw damaged }
            let kind: GitFile.Kind?
            switch String(decoding: bytes[at..<space], as: UTF8.self) {
            case "40000", "040000": kind = nil
            case "120000": kind = .symbolicLink
            case "160000": kind = .submodule
            case "100755": kind = .executable
            case "100644", "100664": kind = .regular
            default: throw damaged
            }
            entries.append((name, kind, bytes.withUnsafeBytes { ObjectID($0.baseAddress! + zero + 1, format) }))
            at = zero + 1 + format.size
        }
        return entries
    }

    // MARK: Objects

    func object(_ id: ObjectID, atMost maximum: Int) throws -> (ObjectKind, [UInt8]) {
        guard let (kind, bytes) = try find(id, atMost: maximum) else { throw GitError.missingObject(id) }
        let head = Array("\(kind) \(bytes.count)\0".utf8)
        guard head.withUnsafeBytes({ head in bytes.withUnsafeBytes { Digest.of([head, $0], format) } }) == id else { throw GitError.damaged("the object \(id)") }
        return (kind, bytes)
    }

    private func find(_ id: ObjectID, atMost maximum: Int) throws -> (ObjectKind, [UInt8])? {
        for (number, pack) in packs.enumerated() {
            if let offset = try pack.offset(of: id) { return try unpack(number, offset, atMost: maximum) }
        }
        let name = id.description, damaged = GitError.damaged("the object \(id)")
        for directory in objectDirectories {
            guard let data = try Self.data(directory.appendingPathComponent("\(name.prefix(2))/\(name.dropFirst(2))")) else { continue }
            return try data.withUnsafeBytes { packed in
                let head = try inflatePrefix(packed, atMost: 64)
                guard let end = head.firstIndex(of: 0) else { throw damaged }
                let parts = String(decoding: head[..<end], as: UTF8.self).split(separator: " ")
                guard parts.count == 2, let kind = ObjectKind(name: parts[0]), let size = Int(parts[1]), size >= 0 else { throw damaged }
                guard size <= min(maximum, Int(UInt32.max) / 2) else { throw GitError.tooLarge("an object") }
                return (kind, Array(try inflate(packed, size: end + 1 + size)[(end + 1)...]))
            }
        }
        return nil
    }

    /// A pack stores many objects as a difference to another one, often over many steps.
    private func unpack(_ number: Int, _ start: Int, atMost maximum: Int) throws -> (ObjectKind, [UInt8]) {
        // An object can be smaller than the ones it is built from.
        let bound = max(maximum, 128 << 20), pack = packs[number]
        var deltas: [(offset: Int, bytes: [UInt8])] = [], offset = start
        var object: (ObjectKind, [UInt8])
        walk: while true {
            let place = Bases.Place(pack: number, offset: offset)
            if let known = bases.withLock({ $0[place] }) { object = known; break }
            switch try pack.entry(at: offset, limit: offset == start ? maximum : bound) {
            case .whole(let kind, let bytes):
                object = (kind, bytes)
                bases.withLock { $0.keep(object, at: place) }
                break walk
            case .delta(let base, let bytes):
                deltas.append((offset, bytes))
                guard deltas.count <= 4_096 else { throw GitError.damaged("a pack") }
                switch base {
                case .offset(let other): offset = other
                case .id(let id):
                    guard let other = try pack.offset(of: id) else { throw GitError.damaged("a pack") }
                    offset = other
                }
            }
        }
        for delta in deltas.reversed() {
            object.1 = try apply(delta.bytes, to: object.1, limit: bound)
            bases.withLock { [object] in $0.keep(object, at: .init(pack: number, offset: delta.offset)) }
        }
        guard object.1.count <= maximum else { throw GitError.tooLarge("an object") }
        return object
    }
}

/// Unpacked objects that the next ones are probably built from. Bounded, and emptied as a whole when full.
private struct Bases {
    struct Place: Hashable { let pack: Int, offset: Int }
    private var objects: [Place: (ObjectKind, [UInt8])] = [:], bytes = 0
    subscript(place: Place) -> (ObjectKind, [UInt8])? { objects[place] }
    mutating func keep(_ object: (ObjectKind, [UInt8]), at place: Place) {
        guard object.1.count <= 4 << 20, objects[place] == nil else { return }
        if bytes + object.1.count > 32 << 20 { objects = [:]; bytes = 0 }
        objects[place] = object
        bytes += object.1.count
    }
}

enum ObjectKind: Int, Sendable, CustomStringConvertible {
    case commit = 1, tree, blob, tag
    var description: String { switch self { case .commit: "commit"; case .tree: "tree"; case .blob: "blob"; case .tag: "tag" } }
    init?(name: some StringProtocol) {
        switch name { case "commit": self = .commit; case "tree": self = .tree; case "blob": self = .blob; case "tag": self = .tag; default: return nil }
    }
}

/// One commit. It never changes, and its ``id`` names exactly this state of all files.
public struct GitCommit: Hashable, Sendable {
    public let id: ObjectID
    let tree: ObjectID
}

/// A file as a commit records it.
public struct GitFile: Hashable, Sendable {
    @nonexhaustive
    public enum Kind: Hashable, Sendable { case regular, executable, symbolicLink, submodule }
    /// Relative to the directory that was asked for, separated by `/`.
    public let path: String
    public let kind: Kind
    /// The name of the content. Two files with the same bytes have the same.
    public let id: ObjectID
}
