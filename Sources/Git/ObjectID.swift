/// The name of an object: the digest of its content, 20 bytes with SHA-1 or 32 bytes with SHA-256.
public struct ObjectID: Hashable, Sendable, CustomStringConvertible {
    // Unused bytes are zero.
    private let words: InlineWords
    let format: ObjectFormat

    private struct InlineWords: Hashable { var a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0, d: UInt64 = 0 }

    /// Reads `format.size` bytes.
    init(_ bytes: UnsafeRawPointer, _ format: ObjectFormat) {
        var words = InlineWords()
        withUnsafeMutableBytes(of: &words) { $0.baseAddress!.copyMemory(from: bytes, byteCount: format.size) }
        self.words = words; self.format = format
    }

    /// Nil unless `hex` is a full name of 40 or 64 hexadecimal digits.
    public init?(_ hex: some StringProtocol) {
        let digits = Array(hex.utf8)
        guard let format = ObjectFormat.allCases.first(where: { $0.size * 2 == digits.count }) else { return nil }
        var bytes = [UInt8](repeating: 0, count: format.size)
        for (i, digit) in digits.enumerated() {
            guard let value = Character(UnicodeScalar(digit)).hexDigitValue else { return nil }
            bytes[i / 2] = bytes[i / 2] << 4 | UInt8(value)
        }
        self = bytes.withUnsafeBytes { ObjectID($0.baseAddress!, format) }
    }

    func withBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try withUnsafeBytes(of: words) { try body(UnsafeRawBufferPointer(rebasing: $0[..<format.size])) }
    }

    /// The full name in lower-case hexadecimal.
    public var description: String {
        let digits = Array("0123456789abcdef".utf8)
        return withBytes { String(decoding: $0.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self) }
    }
}

/// The first digits of a name.
struct ObjectPrefix {
    /// In lower case.
    let digits: String
    /// The smallest name that starts with them.
    let first: ObjectID

    /// Like Git, accepts no less than four digits.
    init?(_ digits: some StringProtocol, _ format: ObjectFormat) {
        guard digits.utf8.count >= 4, digits.utf8.count <= format.size * 2,
              let first = ObjectID(digits + String(repeating: "0", count: format.size * 2 - digits.utf8.count)) else { return nil }
        self.digits = digits.lowercased(); self.first = first
    }

    func matches(_ id: ObjectID) -> Bool { id.description.hasPrefix(digits) }
}

/// How a repository names its objects.
enum ObjectFormat: Hashable, Sendable, CaseIterable {
    case sha1, sha256
    var size: Int { self == .sha1 ? 20 : 32 }
}
