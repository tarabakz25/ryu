import Foundation

/// The Mozc OSS dictionary as one memory-mapped file (`RYUDICT1`), built from
/// `dictionary00..09.txt`, `connection_single_column.txt` and `id.def` with
/// exactly the rules of lattice.rs `Dictionary::load`.
///
/// Layout (little-endian, sections 4-aligned, SHA-256 trailer):
///   "RYUDICT1" version=1 readings entries readingBytes surfaceBytes size unknownID posBytes
///   readingOffsets u32[readings+1]   (readings sorted by UTF-8 bytes)
///   entryStarts    u32[readings+1]
///   entries        (lid u16, rid u16, cost i16, surfaceLength u16, surfaceOffset u32)[entries]
///   readingStrings, surfaceStrings, matrix i16[size*size] (row = rid, column = lid)
///   posOffsets u32[2*size+1], posStrings (pos1 then pos2 of each id)
public final class MozcDictionary: @unchecked Sendable {
    public struct Entry: Equatable, Sendable {
        public let surface: String
        public let lid: UInt16
        public let rid: UInt16
        public let cost: Int16
    }

    let bytes: Bytes
    let readings: SortedStrings
    let entryStarts: LEArray<UInt32>
    let entries: UnsafeRawPointer
    let surfaces: UnsafeRawPointer
    let matrix: LEArray<Int16>
    let pos: SortedStringsUnsorted
    public let size: Int
    public let unknownID: UInt16
    public let entryCount: Int

    static let magic = "RYUDICT1"
    static let entryBytes = 12

    public convenience init(contentsOf url: URL) throws {
        try self.init(bytes: try Bytes(contentsOf: url))
    }

    public init(bytes: Bytes) throws {
        let body = try bytes.unseal()
        var reader = Reader(bytes, end: body)
        try reader.magic(Self.magic)
        guard try reader.u32() == 1 else { throw FormatError.invalid("dictionary version") }
        let readingCount = Int(try reader.u32())
        entryCount = Int(try reader.u32())
        let readingBytes = Int(try reader.u32())
        let surfaceBytes = Int(try reader.u32())
        size = Int(try reader.u32())
        unknownID = UInt16(try reader.u32())
        let posBytes = Int(try reader.u32())
        let readingOffsets = try reader.array(readingCount + 1, of: UInt32.self)
        entryStarts = try reader.array(readingCount + 1, of: UInt32.self)
        entries = bytes.base + (try reader.skip(entryCount * Self.entryBytes))
        let readingStrings = bytes.base + (try reader.skip(readingBytes))
        reader.align4()
        surfaces = bytes.base + (try reader.skip(surfaceBytes))
        reader.align4()
        matrix = try reader.array(size * size, of: Int16.self)
        reader.align4()
        let posOffsets = try reader.array(2 * size + 1, of: UInt32.self)
        let posStrings = bytes.base + (try reader.skip(posBytes))
        guard Int(readingOffsets[readingCount]) == readingBytes, Int(entryStarts[readingCount]) == entryCount,
              Int(posOffsets[2 * size]) == posBytes, Int(unknownID) < size else {
            throw FormatError.invalid("dictionary contents")
        }
        readings = SortedStrings(offsets: readingOffsets, strings: readingStrings, count: readingCount)
        pos = SortedStringsUnsorted(offsets: posOffsets, strings: posStrings)
        self.bytes = bytes
    }

    @inline(__always) public func connection(_ rid: UInt16, _ lid: UInt16) -> Int32 {
        Int32(matrix[Int(rid) &* size &+ Int(lid)])
    }

    /// First and second id.def fields (名詞, 一般).
    public func pos(_ id: UInt16) -> (String, String) {
        (pos.string(2 * Int(id)), pos.string(2 * Int(id) + 1))
    }

    @inline(__always) func lid(_ entry: Int) -> UInt16 { entries.loadUnaligned(fromByteOffset: entry &* 12, as: UInt16.self) }
    @inline(__always) func rid(_ entry: Int) -> UInt16 { entries.loadUnaligned(fromByteOffset: entry &* 12 &+ 2, as: UInt16.self) }
    @inline(__always) func cost(_ entry: Int) -> Int16 { entries.loadUnaligned(fromByteOffset: entry &* 12 &+ 4, as: Int16.self) }
    func surface(_ entry: Int) -> String {
        let length = Int(entries.loadUnaligned(fromByteOffset: entry * 12 + 6, as: UInt16.self))
        let offset = Int(entries.loadUnaligned(fromByteOffset: entry * 12 + 8, as: UInt32.self))
        return String(decoding: UnsafeRawBufferPointer(start: surfaces + offset, count: length), as: UTF8.self)
    }

    public func entry(_ index: Int) -> Entry {
        Entry(surface: surface(index), lid: lid(index), rid: rid(index), cost: cost(index))
    }

    func entryRange(reading index: Int) -> Range<Int> { Int(entryStarts[index])..<Int(entryStarts[index + 1]) }

    /// Entries with this reading, cheapest first.
    public func lookup(_ reading: String) -> [Entry] {
        guard let index = readings.find(reading) else { return [] }
        return entryRange(reading: index).map(entry)
    }

    /// Entry ranges of every reading that is a prefix of `scalars`, shortest first.
    func prefixes(of scalars: ArraySlice<Unicode.Scalar>, limit: Int, _ body: (Int, Range<Int>) -> Void) {
        readings.prefixes(of: scalars, limit: limit) { length, index in body(length, entryRange(reading: index)) }
    }
}

/// Offsets + bytes without ordering (id.def fields).
struct SortedStringsUnsorted {
    let offsets: LEArray<UInt32>
    let strings: UnsafeRawPointer

    func string(_ index: Int) -> String {
        let start = Int(offsets[index]), end = Int(offsets[index + 1])
        return String(decoding: UnsafeRawBufferPointer(start: strings + start, count: end - start), as: UTF8.self)
    }
}

extension MozcDictionary {
    struct SourceEntry {
        let surface: String
        let lid: UInt16
        let rid: UInt16
        let cost: Int16
    }

    static func clampI16(_ value: Int) -> Int16 { Int16(clamping: value) }

    /// Read text lines the way Rust's `str::lines` does (\n, optional \r).
    static func lines(_ url: URL) throws -> [Substring] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw FormatError.io("cannot read \(url.path)")
        }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.hasSuffix("\r") ? $0.dropLast() : $0
        }
    }

    /// Build the binary dictionary from a Mozc `dictionary_oss` directory.
    public static func build(mozc directory: URL) throws -> [UInt8] {
        var words: [String: [SourceEntry]] = [:]
        for index in 0..<10 {
            let url = directory.appendingPathComponent(String(format: "dictionary%02d.txt", index))
            for line in try lines(url) {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count >= 5 else { continue }
                guard let lid = Int(fields[1]), let rid = Int(fields[2]), let cost = Int(fields[3]) else {
                    throw FormatError.invalid("\(url.lastPathComponent): \(line)")
                }
                words[String(fields[0]), default: []].append(SourceEntry(
                    surface: String(fields[4]), lid: UInt16(truncatingIfNeeded: lid),
                    rid: UInt16(truncatingIfNeeded: rid), cost: clampI16(cost)))
            }
        }
        // Stable sort by cost within each reading (file order breaks ties).
        for (reading, entries) in words {
            words[reading] = entries.enumerated().sorted {
                $0.element.cost != $1.element.cost ? $0.element.cost < $1.element.cost : $0.offset < $1.offset
            }.map(\.element)
        }
        let connection = try lines(directory.appendingPathComponent("connection_single_column.txt"))
        guard let first = connection.first, let size = Int(first.trimmingCharacters(in: .whitespaces)) else {
            throw FormatError.invalid("connection size")
        }
        var matrix: [Int16] = []
        matrix.reserveCapacity(size * size)
        for line in connection.dropFirst() {
            // `lines()` yields no final empty line after a trailing newline.
            if line.isEmpty && matrix.count == size * size { continue }
            guard let value = Int(line.trimmingCharacters(in: .whitespaces)) else {
                throw FormatError.invalid("connection: \(line)")
            }
            matrix.append(clampI16(value))
        }
        guard matrix.count == size * size else {
            throw FormatError.invalid("connection has \(matrix.count) costs, expected \(size * size)")
        }
        var pos1 = [String](repeating: "", count: size), pos2 = [String](repeating: "", count: size)
        for line in try lines(directory.appendingPathComponent("id.def")) {
            guard let space = line.firstIndex(of: " "), let id = Int(line[..<space]), id < size else { continue }
            let parts = line[line.index(after: space)...].split(separator: ",", omittingEmptySubsequences: false)
            pos1[id] = parts.first.map(String.init) ?? ""
            pos2[id] = parts.count > 1 ? String(parts[1]) : ""
        }
        guard let unknown = (0..<size).first(where: { pos1[$0] == "名詞" && pos2[$0] == "一般" }) else {
            throw FormatError.invalid("id.def has no 名詞,一般")
        }

        let sortedReadings = words.keys.map { Array($0.utf8) }.sorted { $0.lexicographicallyPrecedes($1) }
        var readingOffsets: [UInt32] = [0], entryStarts: [UInt32] = [0]
        var readingBytes: [UInt8] = [], surfaceBytes: [UInt8] = []
        var entryData = Writer()
        var surfaceOffsets: [String: UInt32] = [:]
        for utf8 in sortedReadings {
            readingBytes.append(contentsOf: utf8)
            readingOffsets.append(UInt32(readingBytes.count))
            for entry in words[String(decoding: utf8, as: UTF8.self)]! {
                let surface = Array(entry.surface.utf8)
                let offset: UInt32
                if let known = surfaceOffsets[entry.surface] {
                    offset = known
                } else {
                    offset = UInt32(surfaceBytes.count)
                    surfaceBytes.append(contentsOf: surface)
                    surfaceOffsets[entry.surface] = offset
                }
                entryData.u16(entry.lid)
                entryData.u16(entry.rid)
                entryData.u16(UInt16(bitPattern: entry.cost))
                entryData.u16(UInt16(surface.count))
                entryData.u32(offset)
            }
            entryStarts.append(UInt32(entryData.data.count / entryBytes))
        }
        var posOffsets: [UInt32] = [0], posBytes: [UInt8] = []
        for id in 0..<size {
            for field in [pos1[id], pos2[id]] {
                posBytes.append(contentsOf: field.utf8)
                posOffsets.append(UInt32(posBytes.count))
            }
        }

        var out = Writer()
        out.bytes(magic.utf8)
        for value in [1, sortedReadings.count, entryStarts.last.map(Int.init)!, readingBytes.count,
                      surfaceBytes.count, size, unknown, posBytes.count] {
            out.u32(UInt32(value))
        }
        readingOffsets.forEach { out.u32($0) }
        entryStarts.forEach { out.u32($0) }
        out.bytes(entryData.data)
        out.bytes(readingBytes)
        out.pad4()
        out.bytes(surfaceBytes)
        out.pad4()
        matrix.forEach { out.u16(UInt16(bitPattern: $0)) }
        out.pad4()
        posOffsets.forEach { out.u32($0) }
        out.bytes(posBytes)
        out.seal()
        return out.data
    }
}
