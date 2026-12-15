import CryptoKit
import Foundation

public enum FormatError: Error, CustomStringConvertible {
    case magic(String)
    case checksum
    case invalid(String)
    case io(String)

    public var description: String {
        switch self {
        case .magic(let expected): "bad magic: expected \(expected)"
        case .checksum: "checksum mismatch"
        case .invalid(let what): "truncated or inconsistent file: \(what)"
        case .io(let what): what
        }
    }
}

/// Read-only bytes of a whole file, memory-mapped (or owned, for tests).
public final class Bytes: @unchecked Sendable {
    public let base: UnsafeRawPointer
    public let count: Int
    private let release: () -> Void

    public init(contentsOf url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw FormatError.io("cannot open \(url.path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { throw FormatError.io("cannot stat \(url.path)") }
        let size = Int(info.st_size)
        guard let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else {
            throw FormatError.io("cannot map \(url.path)")
        }
        base = UnsafeRawPointer(mapped)
        count = size
        release = { munmap(mapped, size) }
    }

    public init(_ bytes: [UInt8]) {
        let memory = UnsafeMutableRawPointer.allocate(byteCount: max(bytes.count, 1), alignment: 16)
        bytes.withUnsafeBytes { memory.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
        base = UnsafeRawPointer(memory)
        count = bytes.count
        release = { memory.deallocate() }
    }

    deinit { release() }

    /// Verify the SHA-256 trailer; returns the body length.
    public func unseal() throws -> Int {
        guard count >= 32 else { throw FormatError.invalid("shorter than digest") }
        let body = UnsafeRawBufferPointer(start: base, count: count - 32)
        let digest = SHA256.hash(data: body)
        let stored = UnsafeRawBufferPointer(start: base + (count - 32), count: 32)
        guard digest.elementsEqual(stored) else { throw FormatError.checksum }
        return count - 32
    }
}

/// Little-endian view of a fixed-width array inside `Bytes`.
@usableFromInline
struct LEArray<T: FixedWidthInteger> {
    @usableFromInline let base: UnsafeRawPointer
    @usableFromInline let count: Int

    @inlinable subscript(index: Int) -> T {
        T(littleEndian: base.loadUnaligned(fromByteOffset: index &* MemoryLayout<T>.size, as: T.self))
    }
}

/// Sequential reader that mirrors binio.rs (offsets relative to the file start).
struct Reader {
    let bytes: Bytes
    let end: Int
    var cursor = 0

    init(_ bytes: Bytes, end: Int) {
        self.bytes = bytes
        self.end = end
    }

    mutating func skip(_ count: Int) throws -> Int {
        guard count >= 0, cursor + count <= end else { throw FormatError.invalid("section exceeds file") }
        let start = cursor
        cursor += count
        return start
    }

    mutating func magic(_ expected: String) throws {
        let start = try skip(8)
        let found = String(decoding: UnsafeRawBufferPointer(start: bytes.base + start, count: 8), as: UTF8.self)
        guard found == expected else { throw FormatError.magic(expected) }
    }

    mutating func u32() throws -> UInt32 {
        let start = try skip(4)
        return UInt32(littleEndian: bytes.base.loadUnaligned(fromByteOffset: start, as: UInt32.self))
    }

    mutating func array<T: FixedWidthInteger>(_ count: Int, of: T.Type) throws -> LEArray<T> {
        let start = try skip(count * MemoryLayout<T>.size)
        return LEArray(base: bytes.base + start, count: count)
    }

    mutating func align4() { cursor = (cursor + 3) / 4 * 4 }
}

/// Writer for the formats this package creates.
struct Writer {
    var data: [UInt8] = []

    mutating func bytes<S: Sequence>(_ values: S) where S.Element == UInt8 { data.append(contentsOf: values) }
    mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func pad4() { while data.count % 4 != 0 { data.append(0) } }
    mutating func seal() { data.append(contentsOf: SHA256.hash(data: data)) }
}

/// Strings sorted by UTF-8 bytes (offsets[count] == total bytes).
/// Supports exact lookups and incremental prefix narrowing, which replaces
/// the tries of the Rust side.
@usableFromInline
struct SortedStrings {
    @usableFromInline let offsets: LEArray<UInt32>
    @usableFromInline let strings: UnsafeRawPointer
    @usableFromInline let count: Int

    @inlinable func length(_ index: Int) -> Int { Int(offsets[index + 1]) - Int(offsets[index]) }
    @inlinable func start(_ index: Int) -> UnsafeRawPointer { strings + Int(offsets[index]) }

    func string(_ index: Int) -> String {
        String(decoding: UnsafeRawBufferPointer(start: start(index), count: length(index)), as: UTF8.self)
    }

    /// Compare entry against `key`, looking at most `key.count` bytes of the entry:
    /// < 0 entry before every string with this prefix, 0 has the prefix, > 0 after.
    @inlinable func comparePrefix(_ index: Int, _ key: UnsafeRawBufferPointer) -> Int {
        let length = length(index)
        let shared = min(length, key.count)
        let order = shared == 0 ? 0 : memcmp(start(index), key.baseAddress!, shared)
        if order != 0 { return Int(order) }
        return length < key.count ? -1 : 0
    }

    /// Narrow `range` (all entries starting with key minus its last bytes) to
    /// entries starting with `key`.
    @inlinable func narrow(_ range: Range<Int>, _ key: UnsafeRawBufferPointer) -> Range<Int> {
        var low = range.lowerBound, high = range.upperBound
        while low < high {
            let middle = (low + high) / 2
            if comparePrefix(middle, key) < 0 { low = middle + 1 } else { high = middle }
        }
        var upper = low, top = range.upperBound
        while upper < top {
            let middle = (upper + top) / 2
            if comparePrefix(middle, key) <= 0 { upper = middle + 1 } else { top = middle }
        }
        return low..<upper
    }

    /// Index of exactly `key`, given the range of entries with that prefix.
    @inlinable func exact(in range: Range<Int>, length: Int) -> Int? {
        guard let first = range.first, self.length(first) == length else { return nil }
        return first
    }

    func find(_ key: String) -> Int? {
        var utf8 = Array(key.utf8)
        guard !utf8.isEmpty else { return nil }
        return utf8.withUnsafeMutableBytes { buffer in
            let key = UnsafeRawBufferPointer(buffer)
            return exact(in: narrow(0..<count, key), length: key.count)
        }
    }

    /// Calls `body(scalarCount, index)` for every entry equal to a prefix of
    /// `scalars` (at most `limit` scalars), shortest first.
    func prefixes(of scalars: ArraySlice<Unicode.Scalar>, limit: Int, _ body: (Int, Int) -> Void) {
        var key = [UInt8]()
        key.reserveCapacity(limit * 4)
        var range = 0..<count
        var taken = 0
        for scalar in scalars {
            guard taken < limit else { break }
            taken += 1
            key.append(contentsOf: UTF8.encode(scalar)!)
            range = key.withUnsafeBytes { narrow(range, $0) }
            if range.isEmpty { break }
            if let index = exact(in: range, length: key.count) { body(taken, index) }
        }
    }
}
