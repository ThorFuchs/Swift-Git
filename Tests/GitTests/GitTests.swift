import Foundation
@testable import Git
import Testing

@Test("the digests of the standard's examples", arguments: [
    ("abc", "a9993e364706816aba3e25717850c26c9cd0d89d", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
    ("", "da39a3ee5e6b4b0d3255bfef95601890afd80709", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
    (String(repeating: "a", count: 1_000), "291e9a6c66994949b57ba5e650361e98fc36b1ba", "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3"),
])
func digests(text: String, sha1: String, sha256: String) {
    // Also in two parts, so that blocks span them.
    for cut in Set([0, min(1, text.utf8.count), min(70, text.utf8.count)]) {
        let bytes = Array(text.utf8)
        bytes[..<cut].withUnsafeBytes { first in bytes[cut...].withUnsafeBytes { second in
            #expect(Digest.of([first, second], .sha1).description == sha1)
            #expect(Digest.of([first, second], .sha256).description == sha256)
        } }
    }
}

@Test("only full names are object names")
func names() {
    let name = String(repeating: "0a", count: 20)
    #expect(ObjectID(name)?.description == name)
    #expect(ObjectID(name.uppercased())?.description == name)
    #expect(ObjectID(name.dropLast()) == nil)
    #expect(ObjectID("g" + name.dropFirst()) == nil)
}

private func fixtureFolder(_ name: String) throws -> URL { try #require(Bundle.module.resourceURL).appendingPathComponent("Fixtures/\(name)") }

/// A repository that comes with the tests, so that iOS, which has no `git`, reads one as well.
@Test("reads the packed fixture", arguments: ["sha1", "sha256", "sha1-reftable", "sha256-reftable"])
func fixture(format: String) throws {
    let folder = try fixtureFolder(format)
    let repository = try GitRepository(at: folder), old = try repository.commit("v1"), new = try repository.commit("main")
    #expect(try repository.commit("HEAD") == new)
    #expect(try repository.files(of: new).map(\.path) == ["content/posts/hello.md", "numbers.txt"])
    func text(_ commit: GitCommit, _ index: Int) throws -> String { try String(decoding: repository.contents(of: repository.files(of: commit)[index]), as: UTF8.self) }
    #expect(try text(old, 0) == "one\n")
    #expect(try text(new, 0) == "two\n")
    // One of them is stored as a delta.
    let numbers = (1...2_000).map { "\($0)\n" }.joined()
    #expect(try text(old, 1) == numbers)
    #expect(try text(new, 1) == numbers + "end\n")

    #expect(try repository.commit("main~1") == old)
    #expect(try repository.commit(String(old.id.description.prefix(7))) == old)
}

@Suite struct ReftableTests {
    @Test("the newest table decides, and any name of a large table is found", arguments: ["sha1", "sha256"])
    func stack(format: String) throws {
        let repository = try GitRepository(at: fixtureFolder(format + "-reftable")), old = try repository.commit("v1"), new = try repository.commit("main")
        for number in 1_000..<1_300 where number != 1_200 {
            #expect(try repository.commit("topic/\(number)") == (number == 1_100 ? new : old))
        }
        #expect(try repository.commit("alias") == new)
        for name in ["topic/1200", "topic/0999", "topic/1300", "topic/11000", "topic/110", "topic", "a", "zzz", "ORIG_HEAD"] {
            #expect(throws: GitError.unknownRevision(name)) { try repository.commit(name) }
        }
    }

    private func table(_ format: ObjectFormat) throws -> [UInt8] {
        let folder = try fixtureFolder("\(format)-reftable/reftable")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasPrefix("0x000000000001-") })
        return try Array(Data(contentsOf: folder.appendingPathComponent(name)))
    }

    /// The other writers of this format need not align the blocks.
    @Test("blocks without padding", arguments: [ObjectFormat.sha1, .sha256])
    func unaligned(format: ObjectFormat) throws {
        let whole = try table(format), size = 4_096, header = format == .sha1 ? 24 : 28, footer = whole.count - header - 44
        var short: [UInt8] = [], names = 0
        for start in stride(from: 0, to: footer, by: size) {
            let type = start == 0 ? header : start
            guard whole[type] == UInt8(ascii: "r") else { break }
            let length = Int(whole[type + 1]) << 16 | Int(whole[type + 2]) << 8 | Int(whole[type + 3])
            #expect(length < size)
            short += whole[start..<(start + length)]
            names += 1
        }
        #expect(names > 1)
        short += whole[footer...]
        let end = short.count - header - 44
        for start in [0, end] { short.replaceSubrange((start + 5)..<(start + 8), with: [0, 0, 0]) }
        let sum = crc(short[end..<(short.count - 4)])
        short.replaceSubrange((short.count - 4)..., with: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: sum >> $0) })

        let expected = try Reftable(Data(whole), format), actual = try Reftable(Data(short), format)
        for name in ["HEAD", "refs/heads/main", "refs/tags/v1", "refs/none"] + (1_000..<1_301).map({ "refs/heads/topic/\($0)" }) {
            #expect(try actual.record(Array(name.utf8)) == expected.record(Array(name.utf8)))
        }
        #expect(try actual.record(Array("refs/heads/topic/1299".utf8)) != nil)
    }

    private func crc(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        ~bytes.reduce(~0) { sum, byte in (0..<8).reduce(sum ^ UInt32(byte)) { value, _ in value >> 1 ^ (value & 1) * 0xedb8_8320 } }
    }

    @Test("no damaged table crashes", arguments: [ObjectFormat.sha1, .sha256])
    func damage(format: ObjectFormat) throws {
        let whole = try table(format), names = ["HEAD", "refs/heads/main", "refs/heads/topic/1150", "refs/tags/v1", "refs/z"].map { Array($0.utf8) }
        let ends = (format == .sha1 ? 24 : 28) + 44
        for at in whole.indices {
            for value in [whole[at] ^ 1, 0xff] where value != whole[at] {
                var bytes = whole
                bytes[at] = value
                do {
                    let table = try Reftable(Data(bytes), format)
                    // Only the footer has a checksum. It covers the header.
                    #expect(at >= ends - 44 && at < whole.count - ends)
                    for name in names { _ = try table.record(name) }
                } catch is GitError {}
            }
        }
        for length in stride(from: 0, to: whole.count, by: 7) { #expect(throws: GitError.self) { try Reftable(Data(whole.prefix(length)), format) } }
        #expect(throws: GitError.self) { try Reftable(Data(whole), format == .sha1 ? .sha256 : .sha1) }
    }

    @Test("a list that names a missing table, or a file elsewhere")
    func list() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("swift-git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let damaged = GitError.damaged("the list of the reference tables")
        #expect(throws: damaged) { try ReftableStack.reference("HEAD", in: folder, .sha1) }
        for list in ["missing.ref\n", "../table.ref\n"] {
            try Data(list.utf8).write(to: folder.appendingPathComponent("tables.list"))
            #expect(throws: damaged) { try ReftableStack.reference("HEAD", in: folder, .sha1) }
        }
        // Every reference was deleted.
        try Data().write(to: folder.appendingPathComponent("tables.list"))
        #expect(try ReftableStack.reference("HEAD", in: folder, .sha1) == nil)
    }
}

#if os(macOS) || os(Linux)
/// A repository made with the `git` program, which the package itself never uses.
final class Fixture {
    let folder: URL
    var url: URL { folder.appendingPathComponent("repository") }

    init(_ options: String...) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("swift-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"] + options)
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Whether the installed `git` can make repositories with reference tables. The fixtures have them in any case.
    static let hasReftable = (try? Fixture("--ref-format=reftable")) != nil

    @discardableResult func git(_ arguments: [String], in directory: URL? = nil, input: String = "") throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"] + arguments
        process.currentDirectoryURL = directory ?? url
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            .merging(["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]) { $1 }
        process.standardOutput = pipe
        // As a file, so that a long input cannot wait for a full pipe.
        let file = folder.appendingPathComponent("input")
        try Data(input.utf8).write(to: file)
        process.standardInput = try FileHandle(forReadingFrom: file)
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(arguments: arguments) }
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
    struct Failure: Error { let arguments: [String] }

    func write(_ text: String, to path: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    func commit(_ message: String) throws { try git(["add", "-A"]); try git(["commit", "-q", "-m", message]) }

    /// Two commits; `v1` is an annotated tag on the first. The large file becomes a delta in a pack.
    static func sample(_ options: String...) throws -> Fixture {
        let fixture = try options.isEmpty ? Fixture() : Fixture(options[0])
        let lines = (1...20_000).map { "line \($0)\n" }
        try fixture.write(lines.joined(), to: "large.txt")
        try fixture.write("one", to: "content/posts/ä.md")
        try fixture.write("", to: "content/empty.md")
        try fixture.commit("one")
        try fixture.git(["tag", "-a", "v1", "-m", "one"])
        try fixture.write(lines.reversed().joined() + "end", to: "large.txt")
        try fixture.write("two", to: "content/posts/ä.md")
        try fixture.commit("two")
        return fixture
    }
}

/// Compares everything with what `git` says.
private func compare(_ fixture: Fixture, _ revision: String, at url: URL? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let url = url ?? fixture.url, repository = try GitRepository(at: url), commit = try repository.commit(revision)
    #expect(try commit.id.description == fixture.git(["rev-parse", revision + "^{commit}"], in: url), sourceLocation: sourceLocation)
    let expected = try fixture.git(["ls-tree", "-r", "-l", "-z", "--full-tree", revision], in: url).split(separator: "\0")
        .map { $0.split(whereSeparator: { " \t".contains($0) }).dropFirst(2).joined(separator: " ") }
    let files = try repository.files(of: commit)
    #expect(try files.map { try "\($0.id) \(repository.contents(of: $0).count) \($0.path)" } == expected, sourceLocation: sourceLocation)
    #expect(!files.isEmpty, sourceLocation: sourceLocation)
}

@Suite struct RepositoryTests {
    @Test("reads what git reads, loose and packed, with SHA-1 and SHA-256", arguments: ["sha1", "sha256"])
    func formats(format: String) throws {
        let fixture = try Fixture.sample("--object-format=\(format)")
        for packed in [false, true] {
            if packed { try fixture.git(["gc", "-q", "--aggressive"]) }
            for revision in ["HEAD", "main", "v1", "refs/heads/main", "refs/tags/v1", "heads/main"] { try compare(fixture, revision) }
            try compare(fixture, fixture.git(["rev-parse", "HEAD~1"]))
        }
        #expect(try fixture.git(["count-objects", "-v"]).contains("count: 0"))
    }

    @Test("deltas that name their base by object")
    func referenceDeltas() throws {
        let fixture = try Fixture.sample()
        try fixture.git(["-c", "repack.useDeltaBaseOffset=false", "repack", "-a", "-d", "-f", "-q"])
        try compare(fixture, "HEAD")
        try compare(fixture, "v1")
    }

    @Test("worktrees, bare, shallow and shared clones", arguments: Fixture.hasReftable ? ["files", "reftable"] : ["files"])
    func layouts(references: String) throws {
        let fixture = try references == "files" ? Fixture.sample() : Fixture.sample("--ref-format=reftable"), other = { fixture.folder.appendingPathComponent($0) }
        try fixture.git(["worktree", "add", "-q", "-b", "side", other("worktree").path, "v1"])
        try fixture.git(["clone", "-q", "--bare", ".", other("bare").path])
        try fixture.git(["clone", "-q", "--shared", ".", other("shared").path])
        try fixture.git(["clone", "-q", "--depth", "1", fixture.url.absoluteString, other("shallow").path])
        for name in ["worktree", "bare", "shared", "shallow"] { try compare(fixture, "HEAD", at: other(name)) }
        try compare(fixture, "main", at: other("worktree"))
        try compare(fixture, "origin/main", at: other("shared"))
        #expect(try GitRepository(at: other("worktree")).commit("HEAD") == GitRepository(at: fixture.url).commit("v1"))
        // Only the worktree itself has this one.
        try fixture.git(["update-ref", "refs/bisect/bad", "main"], in: other("worktree"))
        try compare(fixture, "refs/bisect/bad", at: other("worktree"))
        #expect(throws: GitError.unknownRevision("refs/bisect/bad")) { try GitRepository(at: fixture.url).commit("refs/bisect/bad") }
    }

    @Test("the files of a directory, with paths relative to it")
    func directory() throws {
        let fixture = try Fixture.sample(), repository = try GitRepository(at: fixture.url), commit = try repository.commit("v1")
        let files = try repository.files(of: commit, in: "content")
        #expect(files.map(\.path) == ["empty.md", "posts/ä.md"])
        #expect(try repository.contents(of: files[1]) == Array("one".utf8))
        #expect(try repository.files(of: commit, in: "content/posts/").map(\.path) == ["ä.md"])
        for path in ["missing", "large.txt", "content/../content"] {
            #expect(throws: GitError.directoryNotFound(path)) { try repository.files(of: commit, in: path) }
        }
    }

    @Test("uncommitted changes are not seen, and a branch leads to its newest commit")
    func moving() throws {
        let fixture = try Fixture.sample(), before = try GitRepository(at: fixture.url).commit("main")
        try fixture.write("three", to: "content/posts/ä.md")
        try fixture.git(["add", "-A"])
        #expect(try GitRepository(at: fixture.url).commit("main") == before)
        try fixture.commit("three")
        #expect(try GitRepository(at: fixture.url).commit("main") != before)
        try compare(fixture, "main")
    }

    @Test("references in tables, while Git adds and merges them", .enabled(if: Fixture.hasReftable))
    func tables() throws {
        let fixture = try Fixture.sample("--ref-format=reftable"), old = try fixture.git(["rev-parse", "main~1"]), new = try fixture.git(["rev-parse", "main"])
        let repository = try GitRepository(at: fixture.url)
        for blockSize in [512, 4_096, 70_000] {
            try fixture.git(["config", "reftable.blockSize", "\(blockSize)"])
            try fixture.git(["update-ref", "--stdin"], input: (0..<500).map { "update refs/heads/some/longer/name/\($0 * 7_919 % 1_000) \(old)\n" }.joined())
            for step in 0..<12 {
                try fixture.git(["update-ref", "refs/heads/some/longer/name/\(step * 7_919 % 1_000)", new])
                if step == 6 { try fixture.git(["update-ref", "-d", "refs/heads/some/longer/name/0"]) }
                if step == 9 { try fixture.git(["pack-refs", "--all"]) }
                let expected = Dictionary(uniqueKeysWithValues: try fixture.git(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads"])
                    .split(separator: "\n").map { line in let parts = line.split(separator: " "); return (String(parts[0]), String(parts[1])) })
                #expect(expected.count >= 500)
                for number in stride(from: step, to: 1_000, by: 5) {
                    let name = "refs/heads/some/longer/name/\(number)"
                    #expect(expected[name] == ((try? repository.commit(name))?.id.description))
                }
            }
        }
        try compare(fixture, "HEAD")
        try compare(fixture, "v1")
        try fixture.git(["checkout", "-q", "--detach", "v1"])
        try compare(fixture, "HEAD")
        try fixture.git(["fetch", "-q", ".", "main"])
        try compare(fixture, "FETCH_HEAD")
    }

    @Test("what comes before a commit")
    func ancestors() throws {
        let fixture = try Fixture.sample()
        try fixture.git(["checkout", "-q", "-b", "side", "v1"])
        for text in ["a", "b"] { try fixture.write(text, to: "side.txt"); try fixture.commit(text) }
        try fixture.git(["checkout", "-q", "main"])
        try fixture.git(["merge", "-q", "--no-ff", "-m", "merge", "side"])
        try fixture.git(["tag", "-a", "v2", "-m", "two"])
        try fixture.git(["tag", "-a", "again", "-m", "a tag of a tag", "v2"])
        let repository = try GitRepository(at: fixture.url), short = try String(fixture.git(["rev-parse", "main"]).prefix(9))
        for end in ["", "~", "~0", "~1", "~2", "^", "^0", "^1", "^2", "^^", "^2^", "^2~1", "^2~2", "^2~", "~1^1", "^{commit}", "^{}", "^{commit}~1", "^2^{}^", "~~", "~01"] {
            for start in ["main", "HEAD", "@", "v2", "again", "refs/heads/main", short] {
                #expect(try repository.commit(start + end).id.description == fixture.git(["rev-parse", start + end + "^{commit}"]), "\(start + end)")
            }
        }
        for end in ["~3", "^3", "~1^2", "^2~3", "~4294967297", "~99999999999999999999", "^{tree}", "^{/two}", "^-", "^!", "^@", "@{0}", "~1:large.txt", "~x"] {
            #expect(throws: GitError.unknownRevision("main" + end)) { try repository.commit("main" + end) }
        }
        let shallow = fixture.folder.appendingPathComponent("shallow")
        try fixture.git(["clone", "-q", "--depth", "1", fixture.url.absoluteString, shallow.path])
        #expect(throws: GitError.missingObject(try repository.commit("main~1").id)) { try GitRepository(at: shallow).commit("main~1") }
    }

    @Test("shortened names", arguments: ["sha1", "sha256"])
    func abbreviations(format: String) throws {
        let fixture = try Fixture("--object-format=\(format)")
        // Enough commits that some share their first digits, with trees and files between them.
        try fixture.git(["fast-import", "--quiet"], input: (0..<2_000).map { "commit refs/heads/main\ncommitter Test <test@example.com> \($0) +0000\ndata 0\nM 644 inline file\ndata <<END\n\($0)\nEND\n\n" }.joined())
        let names = try fixture.git(["rev-list", "main"]).split(separator: "\n").map(String.init)
        func check() throws -> Int {
            let repository = try GitRepository(at: fixture.url)
            var ambiguous = 0
            for length in [4, 5] {
                for (short, same) in Dictionary(grouping: names, by: { String($0.prefix(length)) }).sorted(by: { $0.key < $1.key }) where same.count > 1 || same[0] < "3" {
                    if same.count == 1 { #expect(try repository.commit(short).id.description == same[0]); continue }
                    ambiguous += 1
                    #expect(throws: GitError.ambiguousName(short)) { try repository.commit(short) }
                }
            }
            #expect(try repository.commit(names[7].prefix(12).uppercased() + "~2").id.description == names[9])
            #expect(try repository.commit(String(names[7].dropLast())).id.description == names[7])
            #expect(throws: GitError.unknownRevision(String(names[7].prefix(3)))) { try repository.commit(String(names[7].prefix(3))) }
            #expect(throws: GitError.unknownRevision(names[7] + "0")) { try repository.commit(names[7] + "0") }
            return ambiguous
        }
        let packed = try check()
        #expect(packed > 0)
        // The same as loose objects.
        let folder = fixture.url.appendingPathComponent(".git/objects/pack"), packs = fixture.folder.appendingPathComponent("packs")
        try FileManager.default.moveItem(at: folder, to: packs)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for pack in try FileManager.default.contentsOfDirectory(atPath: packs.path) where pack.hasSuffix(".pack") {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git", "unpack-objects", "-q"]
            process.currentDirectoryURL = fixture.url
            process.standardInput = try FileHandle(forReadingFrom: packs.appendingPathComponent(pack))
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        #expect(try GitRepository(at: fixture.url).commit("main").id.description == names[0])
        #expect(try check() == packed)
        // A reference wins.
        let short = String(names[0].prefix(6))
        try fixture.git(["branch", short, "main~5"])
        #expect(try GitRepository(at: fixture.url).commit(short).id.description == names[5])
        // Files and directories have names as well.
        for object in ["main:file", "main^{tree}"] {
            let name = try String(fixture.git(["rev-parse", object]).prefix(16))
            #expect(throws: GitError.unknownRevision(name)) { try GitRepository(at: fixture.url).commit(name) }
        }
    }

    @Test("a tag wins over a branch of the same name")
    func precedence() throws {
        let fixture = try Fixture.sample()
        try fixture.git(["branch", "v1", "main"])
        #expect(try GitRepository(at: fixture.url).commit("v1").id.description == fixture.git(["rev-parse", "refs/tags/v1^{commit}"]))
    }

    @Test("kinds of files")
    func kinds() throws {
        let fixture = try Fixture()
        try fixture.write("run", to: "run.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.url.appendingPathComponent("run.sh").path)
        try FileManager.default.createSymbolicLink(atPath: fixture.url.appendingPathComponent("link").path, withDestinationPath: "run.sh")
        try fixture.git(["add", "-A"])
        try fixture.git(["update-index", "--add", "--cacheinfo", "160000,\(String(repeating: "1", count: 40)),module"])
        try fixture.git(["commit", "-q", "-m", "kinds"])
        let repository = try GitRepository(at: fixture.url), files = try repository.files(of: repository.commit("HEAD"))
        #expect(files.map(\.path) == ["link", "module", "run.sh"])
        #expect(files.map(\.kind) == [.symbolicLink, .submodule, .executable])
        #expect(try repository.contents(of: files[0]) == Array("run.sh".utf8))
        #expect(throws: GitError.missingObject(files[1].id)) { try repository.contents(of: files[1]) }
    }

    @Test("names that are no revision", arguments: ["", "missing", "HEAD~2", "~1", "^", "@@", "../config", "refs/../HEAD", "config", "refs/heads", "/etc/passwd", "main\0"])
    func unknown(name: String) throws {
        let fixture = try Fixture.sample()
        #expect(throws: GitError.unknownRevision(name)) { try GitRepository(at: fixture.url).commit(name) }
    }

    @Test("limits")
    func limits() throws {
        let fixture = try Fixture.sample()
        for packed in [false, true] {
            if packed { try fixture.git(["gc", "-q"]) }
            let repository = try GitRepository(at: fixture.url), commit = try repository.commit("HEAD")
            let large = try #require(try repository.files(of: commit).last)
            #expect(throws: GitError.tooLarge("an object")) { try repository.contents(of: large, maximum: 1_000) }
            #expect(throws: GitError.tooLarge("the number of files")) { try repository.files(of: commit, maximum: 4) }
            #expect(try repository.files(of: commit, maximum: 5).count == 3)
        }
    }

    @Test("what isn't a readable repository")
    func refused() throws {
        let fixture = try Fixture.sample(), plain = fixture.folder
        #expect(throws: GitError.notARepository) { try GitRepository(at: plain) }
        #expect(throws: GitError.notARepository) { try GitRepository(at: plain.appendingPathComponent("missing")) }
        // As text, because Git itself refuses to work with such a configuration.
        let config = fixture.url.appendingPathComponent(".git/config"), original = try String(contentsOf: config, encoding: .utf8)
        for (value, message) in [("new", "the reference format \"new\""), ("reftable:///home/me/references", "references in another directory")] {
            try (original + "[extensions]\n\trefStorage = \(value)\n").write(to: config, atomically: true, encoding: .utf8)
            #expect(throws: GitError.unsupported(message)) { try GitRepository(at: fixture.url) }
        }
        try (original + "[core]\n\trepositoryFormatVersion = 2\n").write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: GitError.unsupported("the format version \"2\"")) { try GitRepository(at: fixture.url) }
        try original.write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: Never.self) { try GitRepository(at: fixture.url) }
    }

    @Test("no permission doesn't look like a missing file", .disabled(if: getuid() == 0, "root may read everything"), arguments: ["HEAD", "config", "packed-refs"])
    func permission(name: String) throws {
        let fixture = try Fixture.sample()
        try fixture.git(["gc", "-q"])
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: fixture.url.appendingPathComponent(".git/\(name)").path)
        #expect(throws: GitError.unreadable("a file of the repository")) { try GitRepository(at: fixture.url).commit("main") }
    }

    @Test("an object that a partial clone lacks is named")
    func partial() throws {
        let fixture = try Fixture.sample(), clone = fixture.folder.appendingPathComponent("partial")
        try fixture.git(["config", "uploadpack.allowFilter", "true"])
        try fixture.git(["clone", "-q", "--no-checkout", "--filter=blob:none", fixture.url.absoluteString, clone.path])
        let repository = try GitRepository(at: clone), files = try repository.files(of: repository.commit("HEAD"))
        #expect(throws: GitError.missingObject(files[0].id)) { try repository.contents(of: files[0]) }
    }

    @Test("no damaged byte goes unnoticed or crashes", arguments: ["pack", "idx"])
    func damage(suffix: String) throws {
        let fixture = try Fixture.sample()
        try fixture.git(["gc", "-q", "--aggressive"])
        let folder = fixture.url.appendingPathComponent(".git/objects/pack")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(suffix) })
        let file = folder.appendingPathComponent(name), whole = try Data(contentsOf: file)
        func read() throws -> [[UInt8]] {
            let repository = try GitRepository(at: fixture.url)
            return try ["HEAD", "v1"].flatMap { try repository.files(of: repository.commit($0)).map { try repository.contents(of: $0) } }
        }
        let expected = try read()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        var refused = 0
        for step in 0..<200 {
            var bytes = whole
            // Spread over the file, with the dense start covered.
            let at = step < 40 ? step : (step * 7_919) % whole.count
            bytes[at] ^= UInt8(1 << (step % 8))
            try bytes.write(to: file)
            // An error, or the right bytes if the place doesn't matter, but never other ones.
            do { #expect(try read() == expected) } catch is GitError { refused += 1 }
        }
        #expect(refused > 0)
        for length in [0, 11, 40, whole.count / 2, whole.count - 1] {
            try whole.prefix(length).write(to: file)
            do { #expect(try read() == expected) } catch is GitError {}
        }
    }
}
#endif
