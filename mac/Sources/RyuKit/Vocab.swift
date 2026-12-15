import Foundation

/// normalize.rs: NFKC compatibility mapping, then lowercase.
public func normalize(_ text: String) -> String {
    text.precomposedStringWithCompatibilityMapping.lowercased()
}

@inline(__always) func isLatin(_ c: Unicode.Scalar) -> Bool {
    c.isASCII && ((0x30...0x39).contains(c.value) || (0x41...0x5A).contains(c.value) || (0x61...0x7A).contains(c.value))
}

@inline(__always) func isKatakana(_ c: Unicode.Scalar) -> Bool { (0x30A1...0x30FC).contains(c.value) }

@inline(__always) func isWhitespace(_ c: Unicode.Scalar) -> Bool { c.properties.isWhitespace }

/// vocab.rs `RYUVOCB1`: ids are positions in byte order. The crawdad trie in
/// the file is skipped; lookups binary-search the sorted surfaces instead.
public struct Vocab: @unchecked Sendable {
    let bytes: Bytes
    let surfaces: SortedStrings
    let costs: LEArray<UInt32>
    let flags: UnsafeRawPointer

    public static let homophone: UInt8 = 1
    public static let function: UInt8 = 2

    init(reading reader: inout Reader) throws {
        try reader.magic("RYUVOCB1")
        guard try reader.u32() == 1 else { throw FormatError.invalid("vocabulary version") }
        let count = Int(try reader.u32())
        let stringBytes = Int(try reader.u32())
        guard count > 0, count < (1 << 21) else { throw FormatError.invalid("vocabulary size") }
        let offsets = try reader.array(count + 1, of: UInt32.self)
        costs = try reader.array(count, of: UInt32.self)
        flags = reader.bytes.base + (try reader.skip(count))
        reader.align4()
        let strings = reader.bytes.base + (try reader.skip(stringBytes))
        reader.align4()
        let trie = Int(try reader.u32())
        _ = try reader.skip(trie)
        reader.align4()
        guard offsets[0] == 0, Int(offsets[count]) == stringBytes else {
            throw FormatError.invalid("vocabulary contents")
        }
        bytes = reader.bytes
        surfaces = SortedStrings(offsets: offsets, strings: strings, count: count)
    }

    public var count: Int { surfaces.count }
    public func surface(_ id: UInt32) -> String { surfaces.string(Int(id)) }
    public func cost(_ id: UInt32) -> Float { Float(bitPattern: costs[Int(id)]) }
    public func flags(_ id: UInt32) -> UInt8 { flags.load(fromByteOffset: Int(id), as: UInt8.self) }

    /// Exact lookup of an already normalised surface.
    public func get(_ surface: String) -> UInt32? { surfaces.find(surface).map(UInt32.init) }
}

/// table.rs `RYUPAIR1`: T[a, b, k] as a CSR over left words.
public final class PairTable: @unchecked Sendable {
    public let vocab: Vocab
    let bytes: Bytes
    let rows: LEArray<UInt32>
    let keys: UnsafeRawPointer
    let values: UnsafeRawPointer
    public let count: Int
    public let scale: Float

    public convenience init(contentsOf url: URL) throws {
        try self.init(bytes: try Bytes(contentsOf: url))
    }

    public init(bytes: Bytes) throws {
        let body = try bytes.unseal()
        var reader = Reader(bytes, end: body)
        try reader.magic("RYUPAIR1")
        guard try reader.u32() == 1 else { throw FormatError.invalid("table version") }
        scale = Float(bitPattern: try reader.u32())
        count = Int(try reader.u32())
        vocab = try Vocab(reading: &reader)
        rows = try reader.array(vocab.count + 1, of: UInt32.self)
        keys = bytes.base + (try reader.skip(count * 3))
        values = bytes.base + (try reader.skip(count))
        self.bytes = bytes
        guard scale.isFinite, scale > 0, rows[0] == 0, Int(rows[vocab.count]) == count else {
            throw FormatError.invalid("table contents")
        }
        for index in 0..<vocab.count where rows[index] > rows[index + 1] {
            throw FormatError.invalid("table rows")
        }
    }

    @inline(__always) func key(_ index: Int) -> UInt32 {
        let p = keys + index &* 3
        return UInt32(p.load(as: UInt8.self)) | UInt32(p.load(fromByteOffset: 1, as: UInt8.self)) << 8
            | UInt32(p.load(fromByteOffset: 2, as: UInt8.self)) << 16
    }

    /// T[a, b, k]; zero when the pair was never kept.
    public func get(_ a: UInt32, _ b: UInt32, _ k: Int) -> Float {
        var low = Int(rows[Int(a)]), high = Int(rows[Int(a) + 1])
        let target = b << 3 | UInt32(k)
        while low < high {
            let middle = (low + high) / 2
            let found = key(middle)
            if found == target {
                return Float(values.load(fromByteOffset: middle, as: Int8.self)) * scale
            }
            if found < target { low = middle + 1 } else { high = middle }
        }
        return 0
    }
}
