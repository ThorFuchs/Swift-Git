import CGitZlib

/// Unpacks one zlib stream whose size is known. Throws if it is longer, shorter or damaged.
func inflate(_ input: UnsafeRawBufferPointer, size: Int) throws -> [UInt8] {
    // zlib counts with 32 bits.
    guard size < Int(uInt.max) else { throw GitError.tooLarge("an object") }
    var stream = z_stream()
    guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw GitError.unsupported("zlib, which cannot be started") }
    defer { inflateEnd(&stream) }
    // One byte more shows a stream that is too long.
    var status = Z_OK, produced = 0
    let bytes = [UInt8](unsafeUninitializedCapacity: size + 1) { out, count in
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress?.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(min(input.count, Int(uInt.max)))
        stream.next_out = out.baseAddress
        stream.avail_out = uInt(size + 1)
        status = CGitZlib.inflate(&stream, Z_FINISH)
        produced = size + 1 - Int(stream.avail_out)
        count = min(produced, size)
    }
    guard status == Z_STREAM_END, produced == size else { throw GitError.damaged("a compressed object") }
    return bytes
}

/// Unpacks the start of a stream, for the header of a loose object.
func inflatePrefix(_ input: UnsafeRawBufferPointer, atMost size: Int) throws -> [UInt8] {
    var stream = z_stream()
    guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw GitError.unsupported("zlib, which cannot be started") }
    defer { inflateEnd(&stream) }
    return [UInt8](unsafeUninitializedCapacity: size) { out, count in
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress?.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(min(input.count, Int(uInt.max)))
        stream.next_out = out.baseAddress; stream.avail_out = uInt(size)
        _ = CGitZlib.inflate(&stream, Z_SYNC_FLUSH)
        count = size - Int(stream.avail_out)
    }
}
