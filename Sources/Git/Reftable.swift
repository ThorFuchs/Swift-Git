import CGitZlib
import Foundation

/// What a reference leads to.
enum Reference: Hashable { case id(ObjectID), symbolic(String) }

/// The references of a repository with `extensions.refStorage = reftable`: a stack of sorted tables that never change.
/// The format is described in `Documentation/technical/reftable.adoc` of Git.
enum ReftableStack {
    /// The newest table that knows the name decides, also when it says that the reference was deleted.
    static func reference(_ name: String, in directory: URL, _ format: ObjectFormat) throws -> Reference? {
        let damaged = GitError.damaged("the list of the reference tables")
        var previous: Data?
        retry: for _ in 0..<100 {
            guard let list = try GitRepository.data(directory.appendingPathComponent("tables.list")), list != previous else { throw damaged }
            for file in String(decoding: list, as: UTF8.self).split(separator: "\n").reversed() {
                guard !file.contains("/") else { throw damaged }
                // Git merges tables and removes the old ones at any time. Then the list is a new one, too.
                guard let table = try GitRepository.data(directory.appendingPathComponent(String(file))) else { previous = list; continue retry }
                switch try Reftable(table, format).record(Array(name.utf8)) {
                case .reference(let reference): return reference
                case .deleted: return nil
                case nil: continue
                }
            }
            return nil
        }
        throw GitError.unreadable("the references, which change all the time,")
    }
}

private let damaged = GitError.damaged("a reference table")

/// One table.
struct Reftable {
    enum Record: Hashable { case reference(Reference), deleted }

    private let data: Data, format: ObjectFormat
    /// `end` is the start of the footer. The first block begins with the header of the file.
    private let blockSize: Int, headerSize: Int, end: Int

    init(_ data: Data, _ format: ObjectFormat) throws {
        self.data = data; self.format = format
        (blockSize, headerSize, end) = try data.withUnsafeBytes { p in
            guard p.count >= 5, p[0..<4].elementsEqual("REFT".utf8) else { throw damaged }
            guard p[4] == 1 || p[4] == 2 else { throw GitError.unsupported("version \(p[4]) of the reference tables") }
            // Version 2 adds the kind of object names. The footer repeats the header and adds five positions and a checksum.
            let header = p[4] == 1 ? 24 : 28, footer = header + 44, end = p.count - footer
            guard end >= header, p[..<header].elementsEqual(p[end..<(end + header)]),
                  crc32(0, p.baseAddress! + end, UInt32(footer - 4)) == UInt(Pack.u32(p, p.count - 4)),
                  (p[4] == 1 ? 0x73686131 : Pack.u32(p, 24)) == (format == .sha1 ? 0x73686131 : 0x73323536) else { throw damaged }
            return (Self.u24(p, 5), header, end)
        }
    }

    private static func u24(_ p: UnsafeRawBufferPointer, _ at: Int) -> Int { Int(p[at]) << 16 | Int(p[at + 1]) << 8 | Int(p[at + 2]) }

    /// Nil if this table doesn't know the name.
    func record(_ name: [UInt8]) throws -> Record? {
        try data.withUnsafeBytes { p in
            // The names are sorted, so only the last block that starts at or before the name can contain it. The tables
            // are small enough to look at the start of each block instead of using the index.
            var candidate: Block?, start = 0
            while let block = try block(p, at: start) {
                var records = block
                guard let first = try records.next(), !name.lexicographicallyPrecedes(first.name) else { break }
                candidate = block
                start = block.end
            }
            while let record = try candidate?.next() {
                if record.name == name { return record.value }
                if name.lexicographicallyPrecedes(record.name) { break }
            }
            return nil
        }
    }

    /// Nil after the last block with references.
    private func block(_ p: UnsafeRawBufferPointer, at start: Int) throws -> Block? {
        let type = start == 0 ? headerSize : start
        // An empty table has no blocks.
        guard type < end else { return nil }
        // Indexes and logs follow.
        if "gio".utf8.contains(p[type]) { return nil }
        guard p[type] == UInt8(ascii: "r"), type + 6 <= end else { throw damaged }
        let length = Self.u24(p, type + 1), stop = start + length
        guard stop <= end, stop >= type + 6 else { throw damaged }
        let records = stop - 2 - 3 * (Int(p[stop - 2]) << 8 | Int(p[stop - 1]))
        guard records >= type + 4 else { throw damaged }
        // Blocks are filled up with zeros to the block size, except where a writer doesn't align them.
        let padded = length < blockSize && (stop == end || p[stop] == 0)
        return Block(bytes: UnsafeRawBufferPointer(rebasing: p[(type + 4)..<records]), format: format, end: padded ? start + blockSize : stop)
    }

    private struct Block {
        /// The records. `end` is where the next block starts.
        let bytes: UnsafeRawBufferPointer, format: ObjectFormat, end: Int
        private var at = 0, name: [UInt8] = []

        init(bytes: UnsafeRawBufferPointer, format: ObjectFormat, end: Int) { self.bytes = bytes; self.format = format; self.end = end }

        mutating func next() throws -> (name: [UInt8], value: Record)? {
            guard at < bytes.count else { return nil }
            // A name repeats the start of the one before it.
            let prefix = try number(), rest = try number()
            guard prefix <= name.count else { throw damaged }
            name.removeLast(name.count - prefix)
            name += try take(rest >> 3)
            _ = try number()
            switch rest & 7 {
            case 0: return (name, .deleted)
            case 1: return (name, .reference(.id(try id())))
            case 2:
                // A tag, followed by the object that it leads to.
                let tag = try id()
                _ = try id()
                return (name, .reference(.id(tag)))
            case 3: return (name, .reference(.symbolic(String(decoding: try take(number()), as: UTF8.self))))
            default: throw damaged
            }
        }

        private mutating func take(_ count: Int) throws -> UnsafeRawBufferPointer {
            guard count <= bytes.count - at else { throw damaged }
            defer { at += count }
            return UnsafeRawBufferPointer(rebasing: bytes[at..<(at + count)])
        }
        private mutating func id() throws -> ObjectID { try ObjectID(take(format.size).baseAddress!, format) }
        private mutating func number() throws -> Int {
            var byte = try take(1)[0], value = Int(byte & 0x7f)
            while byte & 0x80 != 0 {
                guard value < 1 << 50 else { throw damaged }
                byte = try take(1)[0]
                value = (value + 1) << 7 | Int(byte & 0x7f)
            }
            return value
        }
    }
}
