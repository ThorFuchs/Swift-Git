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

/// A repository that comes with the tests, so that iOS, which has no `git`, reads one as well.
@Test("reads the packed fixture", arguments: ["sha1", "sha256"])
func fixture(format: String) throws {
    let folder = try #require(Bundle.module.resourceURL).appendingPathComponent("Fixtures/\(format)")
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

    @discardableResult func git(_ arguments: [String], in directory: URL? = nil) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "protocol.file.allow=always"] + arguments
        process.currentDirectoryURL = directory ?? url
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
            .merging(["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]) { $1 }
        process.standardOutput = pipe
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

    @Test("worktrees, bare, shallow and shared clones")
    func layouts() throws {
        let fixture = try Fixture.sample(), other = { fixture.folder.appendingPathComponent($0) }
        try fixture.git(["worktree", "add", "-q", "-b", "side", other("worktree").path, "v1"])
        try fixture.git(["clone", "-q", "--bare", ".", other("bare").path])
        try fixture.git(["clone", "-q", "--shared", ".", other("shared").path])
        try fixture.git(["clone", "-q", "--depth", "1", fixture.url.absoluteString, other("shallow").path])
        for name in ["worktree", "bare", "shared", "shallow"] { try compare(fixture, "HEAD", at: other(name)) }
        try compare(fixture, "main", at: other("worktree"))
        try compare(fixture, "origin/main", at: other("shared"))
        #expect(try GitRepository(at: other("worktree")).commit("HEAD") == GitRepository(at: fixture.url).commit("v1"))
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

    @Test("names that are no revision", arguments: ["", "missing", "HEAD~1", "../config", "refs/../HEAD", "config", "refs/heads", "/etc/passwd", "main\0"])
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
        try (original + "[extensions]\n\trefStorage = reftable\n").write(to: config, atomically: true, encoding: .utf8)
        #expect(throws: GitError.unsupported("the reference format \"reftable\"")) { try GitRepository(at: fixture.url) }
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
