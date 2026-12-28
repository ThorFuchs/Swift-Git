import Foundation

/// A pack with its version 2 index. Both files are mapped, not read.
struct Pack: Sendable {
    private let index: Data, data: Data, count: Int, format: ObjectFormat

    init(index url: URL, _ format: ObjectFormat) throws {
        let size = format.size
        self.format = format
        // The original error would contain the path.
        guard let index = try? Data(contentsOf: url, options: .alwaysMapped),
              let data = try? Data(contentsOf: url.deletingPathExtension().appendingPathExtension("pack"), options: .alwaysMapped)
        else { throw GitError.unreadable("a pack") }
        self.index = index; self.data = data
        count = try index.withUnsafeBytes { p in
            guard p.count >= 1032 + 2 * size, Self.u32(p, 0) == 0xff744f63, Self.u32(p, 4) == 2 else { throw GitError.unsupported("an old pack index") }
            var last = 0
            for i in 0..<256 { let n = Int(Self.u32(p, 8 + i * 4)); guard n >= last else { throw GitError.damaged("a pack index") }; last = n }
            guard p.count >= 1032 + 2 * size + last * (size + 8) else { throw GitError.damaged("a pack index") }
            return last
        }
        try data.withUnsafeBytes { p in
            guard p.count >= 12 + size, Self.u32(p, 0) == 0x5041434b, [2, 3].contains(Self.u32(p, 4)), Int(Self.u32(p, 8)) == count else { throw GitError.damaged("a pack") }
        }
    }
    static func u32(_ p: UnsafeRawBufferPointer, _ at: Int) -> UInt32 { UInt32(bigEndian: p.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }

    /// The place of `id` in the sorted names, or where it would be.
    private func place(of id: ObjectID, in p: UnsafeRawBufferPointer) -> (Int, isExact: Bool) {
        let size = format.size, first = id.withBytes { Int($0[0]) }
        var low = first == 0 ? 0 : Int(Self.u32(p, 8 + (first - 1) * 4)), high = Int(Self.u32(p, 8 + first * 4))
        while low < high {
            let mid = (low + high) / 2, order = id.withBytes { memcmp($0.baseAddress!, p.baseAddress! + 1032 + mid * size, size) }
            if order == 0 { return (mid, true) }
            if order > 0 { low = mid + 1 } else { high = mid }
        }
        return (low, false)
    }

    func offset(of id: ObjectID) throws -> Int? {
        try index.withUnsafeBytes { p in
            let size = format.size, (place, isExact) = place(of: id, in: p)
            guard isExact else { return nil }
            let small = Self.u32(p, 1032 + count * (size + 4) + place * 4)
            guard small & 0x8000_0000 != 0 else { return Int(small) }
            let at = 1032 + count * (size + 8) + Int(small & 0x7fff_ffff) * 8
            guard at + 8 <= p.count - 2 * size else { throw GitError.damaged("a pack index") }
            return Int(clamping: UInt64(bigEndian: p.loadUnaligned(fromByteOffset: at, as: UInt64.self)))
        }
    }

    func objects(startingWith prefix: ObjectPrefix) -> [ObjectID] {
        index.withUnsafeBytes { p in
            (place(of: prefix.first, in: p).0..<count).lazy.map { ObjectID(p.baseAddress! + 1032 + $0 * format.size, format) }.prefix(while: prefix.matches).map { $0 }
        }
    }

    enum Entry { case whole(ObjectKind, [UInt8]), delta(base: Base, [UInt8]) }
    enum Base { case offset(Int), id(ObjectID) }

    func entry(at start: Int, limit: Int) throws -> Entry {
        try data.withUnsafeBytes { p in
            let head = try head(at: start, in: p)
            guard head.size <= limit else { throw GitError.tooLarge("an object") }
            let bytes = try inflate(UnsafeRawBufferPointer(rebasing: p[head.body..<(p.count - format.size)]), size: head.size)
            switch head.source {
            case .kind(let kind): return .whole(kind, bytes)
            case .base(let base): return .delta(base: base, bytes)
            }
        }
    }

    /// A delta has the kind of the object that it starts from.
    func kind(at start: Int) throws -> ObjectKind {
        try data.withUnsafeBytes { p in
            var offset = start
            for _ in 0...4_096 {
                switch try head(at: offset, in: p).source {
                case .kind(let kind): return kind
                case .base(let base): offset = try self.offset(of: base)
                }
            }
            throw GitError.damaged("a pack")
        }
    }

    func offset(of base: Base) throws -> Int {
        switch base {
        case .offset(let offset): return offset
        case .id(let id):
            guard let offset = try offset(of: id) else { throw GitError.damaged("a pack") }
            return offset
        }
    }

    private enum Source { case kind(ObjectKind), base(Base) }

    /// What precedes the compressed bytes of an entry, and where these begin.
    private func head(at start: Int, in p: UnsafeRawBufferPointer) throws -> (source: Source, size: Int, body: Int) {
        let end = p.count - format.size
        var at = start
        func byte() throws -> Int { guard at >= 12, at < end else { throw GitError.damaged("a pack") }; at += 1; return Int(p[at - 1]) }
        var b = try byte()
        let type = b >> 4 & 7
        var size = b & 15, shift = 4
        while b & 0x80 != 0 { b = try byte(); guard shift < 50 else { throw GitError.damaged("a pack") }; size |= (b & 0x7f) << shift; shift += 7 }
        switch type {
        case 6:
            b = try byte()
            var back = b & 0x7f
            while b & 0x80 != 0 { b = try byte(); guard back < 1 << 50 else { throw GitError.damaged("a pack") }; back = (back + 1) << 7 | b & 0x7f }
            guard back > 0, back < start else { throw GitError.damaged("a pack") }
            return (.base(.offset(start - back)), size, at)
        case 7:
            guard at + format.size < end else { throw GitError.damaged("a pack") }
            return (.base(.id(ObjectID(p.baseAddress! + at, format))), size, at + format.size)
        default:
            guard let kind = ObjectKind(rawValue: type) else { throw GitError.damaged("a pack") }
            return (.kind(kind), size, at)
        }
    }
}

/// Rebuilds an object from its base and the instructions of a delta.
func apply(_ delta: [UInt8], to base: [UInt8], limit: Int) throws -> [UInt8] {
    let bad = GitError.damaged("a delta")
    return try delta.withUnsafeBufferPointer { d in try base.withUnsafeBytes { src in
        var at = 0
        func byte() throws -> Int { guard at < d.count else { throw bad }; at += 1; return Int(d[at - 1]) }
        func size() throws -> Int {
            var value = 0, shift = 0, b = 0
            repeat { b = try byte(); guard shift < 50 else { throw bad }; value |= (b & 0x7f) << shift; shift += 7 } while b & 0x80 != 0
            return value
        }
        guard try size() == base.count else { throw bad }
        let total = try size()
        guard total <= limit else { throw GitError.tooLarge("an object") }
        return try [UInt8](unsafeUninitializedCapacity: total) { out, filled in
            while at < d.count {
                let op = try byte()
                if op & 0x80 != 0 {
                    var from = 0, count = 0
                    for i in 0..<4 where op >> i & 1 != 0 { from |= try byte() << (8 * i) }
                    for i in 0..<3 where op >> (4 + i) & 1 != 0 { count |= try byte() << (8 * i) }
                    if count == 0 { count = 0x10000 }
                    guard from + count <= src.count, filled + count <= total else { throw bad }
                    UnsafeMutableRawPointer(out.baseAddress! + filled).copyMemory(from: src.baseAddress! + from, byteCount: count)
                    filled += count
                } else {
                    guard op > 0, at + op <= d.count, filled + op <= total else { throw bad }
                    (out.baseAddress! + filled).initialize(from: d.baseAddress! + at, count: op)
                    at += op; filled += op
                }
            }
            guard filled == total else { throw bad }
        }
    } }
}
