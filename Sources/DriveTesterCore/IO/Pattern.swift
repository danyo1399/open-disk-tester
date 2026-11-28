import Foundation

/// Data patterns written by the test stages.
///
/// The primary pattern is an *address-stamped* pseudo-random pattern: every
/// 4 KiB unit begins with a header holding a magic number, the run seed, the
/// unit's absolute logical offset and a write generation, followed by
/// pseudo-random payload derived from those values. This lets verification
/// distinguish between:
///
/// * bit flips / media corruption,
/// * data written to the wrong place (address aliasing, the signature of
///   counterfeit "fake capacity" flash drives),
/// * stale data (lost writes – the device acknowledged a write but returned
///   older content),
/// * data from an earlier test pass, and
/// * erased (all-zero / all-one) blocks.
public enum PatternUnit {
    public static let size = 4096
    public static let words = size / 8
    public static let magic: UInt64 = 0x504D_4154_5354_444F // "ODTSTAMP" (little endian)
}

public enum SurfacePattern: Codable, Hashable, Sendable, CustomStringConvertible {
    case fixed(UInt8)
    case stamped

    public var description: String {
        switch self {
        case .fixed(let b): return String(format: "0x%02X", b)
        case .stamped: return "address-stamped random"
        }
    }

    /// Classic badblocks-style sequence followed by a stamped random pattern.
    public static let exhaustiveSequence: [SurfacePattern] = [.fixed(0xAA), .fixed(0x55), .fixed(0xFF), .fixed(0x00), .stamped]
}

@inline(__always)
func splitmix(_ x: UInt64) -> UInt64 {
    var z = x &+ 0x9E37_79B9_7F4A_7C15
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
}

public struct StampedPattern: Sendable {
    public let seed: UInt64

    public init(seed: UInt64) { self.seed = seed }

    /// Fills one 4 KiB unit.
    @inline(__always)
    public func fillUnit(_ p: UnsafeMutableRawPointer, offset: UInt64, generation: UInt64) {
        p.storeBytes(of: PatternUnit.magic, toByteOffset: 0, as: UInt64.self)
        p.storeBytes(of: seed, toByteOffset: 8, as: UInt64.self)
        p.storeBytes(of: offset, toByteOffset: 16, as: UInt64.self)
        p.storeBytes(of: generation, toByteOffset: 24, as: UInt64.self)
        var state = splitmix(seed ^ splitmix(offset ^ 0x632B_E59B_D9B4_E019) ^ splitmix(generation &+ 0xD1B5_4A32_D192_ED03))
        var i = 4
        while i < PatternUnit.words {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            p.storeBytes(of: z ^ (z >> 31), toByteOffset: i &* 8, as: UInt64.self)
            i &+= 1
        }
    }

    /// Fills `length` bytes (a multiple of the unit size) starting at logical `offset`.
    public func fill(_ p: UnsafeMutableRawPointer, length: Int, offset: UInt64, generation: UInt64) {
        precondition(length % PatternUnit.size == 0, "pattern length must be a multiple of \(PatternUnit.size)")
        let units = length / PatternUnit.size
        Parallel.forEachSlice(units: units) { start, end in
            for u in start..<end {
                fillUnit(p + u * PatternUnit.size, offset: offset + UInt64(u * PatternUnit.size), generation: generation)
            }
        }
    }

    /// Fills a buffer where each unit may have its own generation (random I/O stage).
    public func fill(_ p: UnsafeMutableRawPointer, length: Int, offset: UInt64, generations: (Int) -> UInt64) {
        let units = length / PatternUnit.size
        for u in 0..<units {
            fillUnit(p + u * PatternUnit.size, offset: offset + UInt64(u * PatternUnit.size), generation: generations(u))
        }
    }
}

public enum FixedPattern {
    public static func fill(_ p: UnsafeMutableRawPointer, length: Int, byte: UInt8) {
        memset(p, Int32(byte), length)
    }
}

// MARK: - Verification

public enum MismatchKind: String, Codable, Sendable, CaseIterable {
    /// The unit holds valid test data that belongs to a different offset.
    case misplacedData
    /// The unit holds data from an older write generation (lost write).
    case staleData
    /// The unit holds valid test data from an earlier pass or run.
    case previousPassData
    case zeroFilled
    case oneFilled
    /// A small number of bit errors.
    case bitFlips
    /// Unrecognisable content.
    case corrupted

    public var explanation: String {
        switch self {
        case .misplacedData: return "data for a different address was returned (address aliasing / fake capacity)"
        case .staleData: return "an older version of the data was returned (lost or unflushed write)"
        case .previousPassData: return "data from an earlier pass was returned (write was not persisted)"
        case .zeroFilled: return "block reads back as all zeros (data lost)"
        case .oneFilled: return "block reads back as all ones (erased / unwritten flash)"
        case .bitFlips: return "isolated bit errors (media or transfer corruption)"
        case .corrupted: return "unrecognisable data (corruption)"
        }
    }
}

public struct UnitMismatch: Codable, Sendable, Equatable {
    public var offset: UInt64
    public var kind: MismatchKind
    public var bitErrors: Int
    public var foundOffset: UInt64?
    public var foundGeneration: UInt64?

    public var description: String {
        var s = "offset \(offset): \(kind.explanation)"
        if let fo = foundOffset, kind == .misplacedData { s += " – content belongs to offset \(fo)" }
        if let g = foundGeneration, kind == .staleData { s += " – found generation \(g)" }
        if kind == .bitFlips || kind == .corrupted { s += " (\(bitErrors) bit errors)" }
        return s
    }
}

public enum Verifier {
    /// Compares a stamped unit with the expected content and explains any difference.
    public static func classifyStamped(actual: UnsafeRawPointer, expected: UnsafeRawPointer, offset: UInt64,
                                       seed: UInt64, generation: UInt64) -> UnitMismatch {
        let magic = actual.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
        let foundSeed = actual.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
        let foundOffset = actual.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
        let foundGen = actual.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
        let bits = bitErrors(actual, expected, count: PatternUnit.size)

        if magic == PatternUnit.magic {
            // Only trust the header if the rest of the unit is self-consistent.
            let selfConsistent = isValidStampedUnit(actual)
            if selfConsistent {
                if foundSeed != seed {
                    return UnitMismatch(offset: offset, kind: .previousPassData, bitErrors: bits, foundOffset: foundOffset, foundGeneration: foundGen)
                }
                if foundOffset != offset {
                    return UnitMismatch(offset: offset, kind: .misplacedData, bitErrors: bits, foundOffset: foundOffset, foundGeneration: foundGen)
                }
                if foundGen != generation {
                    return UnitMismatch(offset: offset, kind: .staleData, bitErrors: bits, foundOffset: foundOffset, foundGeneration: foundGen)
                }
            }
        }
        return classifyGeneric(actual: actual, offset: offset, bitErrors: bits, length: PatternUnit.size)
    }

    /// Classification for fixed-byte patterns.
    public static func classifyFixed(actual: UnsafeRawPointer, expected: UnsafeRawPointer, length: Int, offset: UInt64) -> UnitMismatch {
        let bits = bitErrors(actual, expected, count: length)
        if isValidStampedUnit(actual) && length >= PatternUnit.size {
            return UnitMismatch(offset: offset, kind: .previousPassData, bitErrors: bits,
                                foundOffset: actual.loadUnaligned(fromByteOffset: 16, as: UInt64.self), foundGeneration: nil)
        }
        return classifyGeneric(actual: actual, offset: offset, bitErrors: bits, length: length)
    }

    private static func classifyGeneric(actual: UnsafeRawPointer, offset: UInt64, bitErrors bits: Int, length: Int) -> UnitMismatch {
        if isUniform(actual, length: length, byte: 0x00) {
            return UnitMismatch(offset: offset, kind: .zeroFilled, bitErrors: bits, foundOffset: nil, foundGeneration: nil)
        }
        if isUniform(actual, length: length, byte: 0xFF) {
            return UnitMismatch(offset: offset, kind: .oneFilled, bitErrors: bits, foundOffset: nil, foundGeneration: nil)
        }
        // Fewer than ~0.5% of bits wrong: treat as bit flips rather than garbage.
        let kind: MismatchKind = bits <= max(8, length * 8 / 200) ? .bitFlips : .corrupted
        return UnitMismatch(offset: offset, kind: kind, bitErrors: bits, foundOffset: nil, foundGeneration: nil)
    }

    /// Checks whether a unit is a complete, uncorrupted stamped unit for the
    /// seed/offset/generation in its own header.
    public static func isValidStampedUnit(_ p: UnsafeRawPointer) -> Bool {
        guard p.loadUnaligned(fromByteOffset: 0, as: UInt64.self) == PatternUnit.magic else { return false }
        let seed = p.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
        let off = p.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
        let gen = p.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
        return withUnsafeTemporaryAllocation(byteCount: PatternUnit.size, alignment: 16) { tmp -> Bool in
            let base = tmp.baseAddress!
            StampedPattern(seed: seed).fillUnit(base, offset: off, generation: gen)
            return memcmp(base, p, PatternUnit.size) == 0
        }
    }

    public static func bitErrors(_ a: UnsafeRawPointer, _ b: UnsafeRawPointer, count: Int) -> Int {
        var total = 0
        var i = 0
        while i + 8 <= count {
            let x = a.loadUnaligned(fromByteOffset: i, as: UInt64.self) ^ b.loadUnaligned(fromByteOffset: i, as: UInt64.self)
            total += x.nonzeroBitCount
            i += 8
        }
        while i < count {
            total += (a.load(fromByteOffset: i, as: UInt8.self) ^ b.load(fromByteOffset: i, as: UInt8.self)).nonzeroBitCount
            i += 1
        }
        return total
    }

    public static func isUniform(_ p: UnsafeRawPointer, length: Int, byte: UInt8) -> Bool {
        let word = UInt64(byte) &* 0x0101_0101_0101_0101
        var i = 0
        while i + 8 <= length {
            if p.loadUnaligned(fromByteOffset: i, as: UInt64.self) != word { return false }
            i += 8
        }
        while i < length {
            if p.load(fromByteOffset: i, as: UInt8.self) != byte { return false }
            i += 1
        }
        return true
    }

    /// Compares `length` bytes of stamped data starting at logical `offset`.
    /// `scratch` must be at least `length` bytes. Returns mismatching units.
    public static func verifyStamped(actual: UnsafeRawPointer, length: Int, offset: UInt64, pattern: StampedPattern,
                                     generation: UInt64, scratch: UnsafeMutableRawPointer) -> [UnitMismatch] {
        pattern.fill(scratch, length: length, offset: offset, generation: generation)
        if memcmp(actual, scratch, length) == 0 { return [] }
        var result: [UnitMismatch] = []
        let units = length / PatternUnit.size
        for u in 0..<units {
            let a = actual + u * PatternUnit.size
            let e = UnsafeRawPointer(scratch + u * PatternUnit.size)
            if memcmp(a, e, PatternUnit.size) != 0 {
                result.append(classifyStamped(actual: a, expected: e, offset: offset + UInt64(u * PatternUnit.size),
                                              seed: pattern.seed, generation: generation))
            }
        }
        return result
    }
}

// MARK: - Parallel helper

public enum Parallel {
    /// Splits `units` work items into slices processed concurrently when the
    /// amount of work justifies it.
    public static func forEachSlice(units: Int, minUnitsForParallel: Int = 256, _ body: (Int, Int) -> Void) {
        if units < minUnitsForParallel {
            body(0, units)
            return
        }
        let slices = min(8, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let per = (units + slices - 1) / slices
        DispatchQueue.concurrentPerform(iterations: slices) { s in
            let start = s * per
            let end = min(units, start + per)
            if start < end { body(start, end) }
        }
    }
}
