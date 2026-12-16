import Foundation

/// Learning from the user's corrections: when a candidate other than the
/// first is committed, the pairs behind the chosen candidate go up and those
/// behind the first go down (`ryu fit`'s rule), and the words that differ get
/// a context-free preference. Only these residuals are kept, never the
/// bundled table or the text that was typed.
public struct LearningParams: Sendable {
    /// Pair step, times the bucket multiplier m[k] (as `ryu fit --rate`).
    /// Larger than fit's: one correction should already count.
    public var rate: Float = 1
    /// Word preference step in nats (dictionary values are −cost/500) when
    /// the context also moves: the pairs then carry the decision, so the same
    /// word chosen differently elsewhere does not undo it.
    public var wordStep: Float = 0.1
    /// Word preference step when no pair with the context moves (no context,
    /// words the table lacks, or candidates of different readings).
    public var wordStepAlone: Float = 1
    /// Updates per correction, stopping once the chosen candidate is first.
    public var rounds = 6
    public var pairLimit: Float = 3.9
    public var wordLimit: Float = 15
    /// Above this many pairs, the smallest residuals are dropped.
    public var maxPairs = 100_000

    public init() {}
}

/// Residuals in table ids, as the scorer reads them.
public struct UserWeights: Sendable {
    /// `pack(a, b, k)` → correction added to T[a, b, k].
    var pairs: [UInt64: Float] = [:]
    /// `reading \t surface` → added to the word's dictionary value.
    var words: [String: Float] = [:]

    public init() {}

    public var isEmpty: Bool { pairs.isEmpty && words.isEmpty }
    public var pairCount: Int { pairs.count }
    public var wordCount: Int { words.count }

    @inline(__always) static func pack(_ a: UInt32, _ b: UInt32, _ k: Int) -> UInt64 {
        UInt64(a) << 35 | UInt64(b) << 3 | UInt64(k)
    }

    static func unpack(_ key: UInt64) -> (a: UInt32, b: UInt32, k: Int) {
        (UInt32(key >> 35), UInt32(truncatingIfNeeded: key >> 3) & 0xFFFF_FFFF, Int(key & 7))
    }

    static func key(_ reading: String, _ surface: String) -> String { reading + "\t" + surface }

    @inline(__always) func pair(_ a: UInt32, _ b: UInt32, _ k: Int) -> Float? {
        pairs[Self.pack(a, b, k)]
    }

    func bias(_ word: Word) -> Float {
        words.isEmpty ? 0 : words[Self.key(word.reading, word.surface)] ?? 0
    }

    mutating func add(pairs updates: [UInt64: Float], words changes: [String: Float], _ params: LearningParams) {
        for (key, value) in updates where value != 0 {
            let next = min(max((pairs[key] ?? 0) + value, -params.pairLimit), params.pairLimit)
            pairs[key] = abs(next) < 1e-6 ? nil : next
        }
        for (key, value) in changes where value != 0 {
            let next = min(max((words[key] ?? 0) + value, -params.wordLimit), params.wordLimit)
            words[key] = abs(next) < 1e-6 ? nil : next
        }
        if pairs.count > params.maxPairs {
            let keep = params.maxPairs * 9 / 10
            let order = pairs.sorted { abs($0.value) > abs($1.value) || (abs($0.value) == abs($1.value) && $0.key < $1.key) }
            pairs = Dictionary(uniqueKeysWithValues: order.prefix(keep).map { ($0.key, $0.value) })
        }
    }
}

/// The learned residuals of one user. Conversions read a snapshot, so the
/// lock is taken once per conversion, not per pair.
public final class UserModel: @unchecked Sendable {
    private let lock = NSLock()
    private var weights = UserWeights()
    private var changes = 0
    public let params: LearningParams

    public init(params: LearningParams = LearningParams()) {
        self.params = params
    }

    public var snapshot: UserWeights { lock.withLock { weights } }
    /// Grows with every change; a saver compares it to what it last wrote.
    public var revision: Int { lock.withLock { changes } }

    func add(pairs: [UInt64: Float], words: [String: Float]) {
        lock.withLock {
            weights.add(pairs: pairs, words: words, params)
            changes += 1
        }
    }

    public func reset() {
        lock.withLock {
            weights = UserWeights()
            changes += 1
        }
    }

    /// Replace the residuals with those of a saved file, mapped to `vocab`.
    public func load(_ bytes: Bytes, vocab: Vocab) throws {
        let loaded = try Residual(bytes).weights(vocab: vocab)
        lock.withLock {
            weights = loaded
            changes += 1
        }
    }

    public func encoded(vocab: Vocab) -> [UInt8] {
        Residual(snapshot, vocab: vocab).encoded()
    }
}

/// `RYUUSER1`: residuals keyed by word spellings instead of table ids, so a
/// rebuilt table maps them again and the file means the same to anyone.
/// Holds no text, order or time: only words, pairs of words and values.
///
///   "RYUUSER1" u32 version
///   varint n, n × (varint length, UTF-8)          spellings, sorted by bytes
///   varint p, p × (varint Δkey, i8 value/32)      pairs, key = (a·n + b)·8 + k ascending
///   varint w, w × (varint reading, varint surface, i8 value/8)
///   SHA-256 of everything before
public struct Residual: Equatable, Sendable {
    public struct Pair: Equatable, Sendable {
        public var a: String
        public var b: String
        public var bucket: Int
        public var value: Float
    }

    public struct Preference: Equatable, Sendable {
        public var reading: String
        public var surface: String
        public var value: Float
    }

    public static let pairScale: Float = 1.0 / 32
    public static let wordScale: Float = 1.0 / 8

    public var pairs: [Pair] = []
    public var preferences: [Preference] = []

    public init(pairs: [Pair] = [], preferences: [Preference] = []) {
        self.pairs = pairs
        self.preferences = preferences
    }

    public init(_ weights: UserWeights, vocab: Vocab) {
        for (key, value) in weights.pairs {
            let (a, b, k) = UserWeights.unpack(key)
            guard Int(a) < vocab.count, Int(b) < vocab.count else { continue }
            pairs.append(Pair(a: vocab.surface(a), b: vocab.surface(b), bucket: k, value: value))
        }
        for (key, value) in weights.words {
            let parts = key.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            preferences.append(Preference(reading: String(parts[0]), surface: String(parts[1]), value: value))
        }
    }

    /// Ids in `vocab`; pairs with a word the table does not have are dropped.
    public func weights(vocab: Vocab) -> UserWeights {
        var weights = UserWeights()
        for pair in pairs {
            guard let a = vocab.get(pair.a), let b = vocab.get(pair.b) else { continue }
            weights.pairs[UserWeights.pack(a, b, pair.bucket)] = pair.value
        }
        for preference in preferences {
            weights.words[UserWeights.key(preference.reading, preference.surface)] = preference.value
        }
        return weights
    }

    static func quantize(_ value: Float, _ scale: Float) -> Int8 {
        Int8(clamping: Int((value / scale).rounded()))
    }

    public func encoded() -> [UInt8] {
        let pairs = pairs.compactMap { pair -> (Pair, Int8)? in
            let q = Self.quantize(pair.value, Self.pairScale)
            return q == 0 || !(0..<Bucket.count).contains(pair.bucket) ? nil : (pair, q)
        }
        let preferences = preferences.compactMap { preference -> (Preference, Int8)? in
            let q = Self.quantize(preference.value, Self.wordScale)
            return q == 0 ? nil : (preference, q)
        }
        var strings = Set<String>()
        for (pair, _) in pairs { strings.insert(pair.a); strings.insert(pair.b) }
        for (preference, _) in preferences { strings.insert(preference.reading); strings.insert(preference.surface) }
        let sorted = strings.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let index = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1, UInt64($0)) })
        let n = UInt64(sorted.count)

        var writer = Writer()
        writer.bytes("RYUUSER1".utf8)
        writer.u32(1)
        writer.varint(n)
        for string in sorted {
            writer.varint(UInt64(string.utf8.count))
            writer.bytes(string.utf8)
        }
        let keyed = pairs.map { pair, q in ((index[pair.a]! * n + index[pair.b]!) * 8 + UInt64(pair.bucket), q) }
            .sorted { $0.0 < $1.0 }
        writer.varint(UInt64(keyed.count))
        var previous: UInt64 = 0
        for (key, q) in keyed {
            writer.varint(key - previous)
            writer.bytes([UInt8(bitPattern: q)])
            previous = key
        }
        let words = preferences.map { preference, q in (index[preference.reading]!, index[preference.surface]!, q) }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        writer.varint(UInt64(words.count))
        for (reading, surface, q) in words {
            writer.varint(reading)
            writer.varint(surface)
            writer.bytes([UInt8(bitPattern: q)])
        }
        writer.seal()
        return writer.data
    }

    public init(_ bytes: Bytes) throws {
        let body = try bytes.unseal()
        var reader = Reader(bytes, end: body)
        try reader.magic("RYUUSER1")
        guard try reader.u32() == 1 else { throw FormatError.invalid("learning version") }
        let n = try reader.varint()
        var strings: [String] = []
        for _ in 0..<n {
            let length = Int(try reader.varint())
            let start = try reader.skip(length)
            let raw = UnsafeRawBufferPointer(start: bytes.base + start, count: length)
            guard let string = String(bytes: raw, encoding: .utf8) else { throw FormatError.invalid("learning words") }
            strings.append(string)
        }
        func string(_ index: UInt64) throws -> String {
            guard index < n else { throw FormatError.invalid("learning word index") }
            return strings[Int(index)]
        }
        var key: UInt64 = 0
        for _ in 0..<(try reader.varint()) {
            let (sum, overflow) = key.addingReportingOverflow(try reader.varint())
            guard !overflow else { throw FormatError.invalid("learning pairs") }
            key = sum
            let q = try reader.i8()
            let bucket = Int(key % 8), ab = key / 8
            guard n > 0, bucket < Bucket.count else { throw FormatError.invalid("learning pairs") }
            pairs.append(Pair(a: try string(ab / n), b: try string(ab % n), bucket: bucket, value: Float(q) * Self.pairScale))
        }
        for _ in 0..<(try reader.varint()) {
            let reading = try string(try reader.varint())
            let surface = try string(try reader.varint())
            preferences.append(Preference(reading: reading, surface: surface, value: Float(try reader.i8()) * Self.wordScale))
        }
        guard reader.cursor == body else { throw FormatError.invalid("learning trailing bytes") }
    }
}

extension Writer {
    mutating func varint(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }
}

extension Reader {
    mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let byte = bytes.base.load(fromByteOffset: try skip(1), as: UInt8.self)
            guard shift < 64 else { throw FormatError.invalid("varint") }
            value |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return value }
            shift += 7
        }
    }

    mutating func i8() throws -> Int8 {
        bytes.base.load(fromByteOffset: try skip(1), as: Int8.self)
    }
}
