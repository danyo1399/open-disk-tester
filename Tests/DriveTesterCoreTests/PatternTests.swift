@testable import DriveTesterCore
import Foundation
import XCTest

final class PatternTests: XCTestCase {
    func testPatternIsDeterministicAndOffsetDependent() {
        let a = AlignedBuffer(size: 8192), b = AlignedBuffer(size: 8192)
        let p = StampedPattern(seed: 42)
        p.fill(a.pointer, length: 8192, offset: 4096, generation: 1)
        p.fill(b.pointer, length: 8192, offset: 4096, generation: 1)
        XCTAssertEqual(memcmp(a.raw, b.raw, 8192), 0)
        p.fill(b.pointer, length: 8192, offset: 8192, generation: 1)
        XCTAssertNotEqual(memcmp(a.raw, b.raw, 4096), 0)
        XCTAssertTrue(Verifier.isValidStampedUnit(a.raw))
    }

    func testParallelFillMatchesSerialFill() {
        let size = 4 << 20
        let a = AlignedBuffer(size: size)
        let p = StampedPattern(seed: 7)
        p.fill(a.pointer, length: size, offset: 1 << 30, generation: 3)
        let unit = AlignedBuffer(size: PatternUnit.size)
        for u in stride(from: 0, to: size / PatternUnit.size, by: 97) {
            p.fillUnit(unit.pointer, offset: (1 << 30) + UInt64(u * PatternUnit.size), generation: 3)
            XCTAssertEqual(memcmp(unit.raw, a.raw + u * PatternUnit.size, PatternUnit.size), 0, "unit \(u)")
        }
    }

    func testVerifyCleanDataHasNoMismatch() {
        let size = 64 * 1024
        let data = AlignedBuffer(size: size), scratch = AlignedBuffer(size: size)
        let p = StampedPattern(seed: 99)
        p.fill(data.pointer, length: size, offset: 0, generation: 0)
        XCTAssertTrue(Verifier.verifyStamped(actual: data.raw, length: size, offset: 0, pattern: p, generation: 0, scratch: scratch.pointer).isEmpty)
    }

    func testDetectsBitFlip() {
        let size = 16 * 1024
        let data = AlignedBuffer(size: size), scratch = AlignedBuffer(size: size)
        let p = StampedPattern(seed: 99)
        p.fill(data.pointer, length: size, offset: 0, generation: 0)
        data.pointer.storeBytes(of: data.pointer.load(fromByteOffset: 5000, as: UInt8.self) ^ 0x10, toByteOffset: 5000, as: UInt8.self)
        let m = Verifier.verifyStamped(actual: data.raw, length: size, offset: 0, pattern: p, generation: 0, scratch: scratch.pointer)
        XCTAssertEqual(m.count, 1)
        XCTAssertEqual(m.first?.offset, 4096)
        XCTAssertEqual(m.first?.kind, .bitFlips)
        XCTAssertEqual(m.first?.bitErrors, 1)
    }

    func testDetectsMisplacedData() {
        let data = AlignedBuffer(size: 4096), scratch = AlignedBuffer(size: 4096)
        let p = StampedPattern(seed: 5)
        // The device returns the block that was written to 1 GiB when 0 is read (wrap-around).
        p.fill(data.pointer, length: 4096, offset: 1 << 30, generation: 0)
        let m = Verifier.verifyStamped(actual: data.raw, length: 4096, offset: 0, pattern: p, generation: 0, scratch: scratch.pointer)
        XCTAssertEqual(m.first?.kind, .misplacedData)
        XCTAssertEqual(m.first?.foundOffset, 1 << 30)
    }

    func testDetectsStaleGenerationAndPreviousPass() {
        let data = AlignedBuffer(size: 4096), scratch = AlignedBuffer(size: 4096)
        let p = StampedPattern(seed: 5)
        p.fill(data.pointer, length: 4096, offset: 8192, generation: 2)
        var m = Verifier.verifyStamped(actual: data.raw, length: 4096, offset: 8192, pattern: p, generation: 3, scratch: scratch.pointer)
        XCTAssertEqual(m.first?.kind, .staleData)
        XCTAssertEqual(m.first?.foundGeneration, 2)

        StampedPattern(seed: 4).fill(data.pointer, length: 4096, offset: 8192, generation: 3)
        m = Verifier.verifyStamped(actual: data.raw, length: 4096, offset: 8192, pattern: p, generation: 3, scratch: scratch.pointer)
        XCTAssertEqual(m.first?.kind, .previousPassData)
    }

    func testDetectsZeroAndOneFill() {
        let data = AlignedBuffer(size: 4096), scratch = AlignedBuffer(size: 4096)
        let p = StampedPattern(seed: 5)
        memset(data.pointer, 0, 4096)
        XCTAssertEqual(Verifier.verifyStamped(actual: data.raw, length: 4096, offset: 0, pattern: p, generation: 0, scratch: scratch.pointer).first?.kind, .zeroFilled)
        memset(data.pointer, 0xFF, 4096)
        XCTAssertEqual(Verifier.verifyStamped(actual: data.raw, length: 4096, offset: 0, pattern: p, generation: 0, scratch: scratch.pointer).first?.kind, .oneFilled)
        // Random garbage.
        var rng = SplitMixRNG(seed: 1)
        for i in stride(from: 0, to: 4096, by: 8) { data.pointer.storeBytes(of: rng.next(), toByteOffset: i, as: UInt64.self) }
        XCTAssertEqual(Verifier.verifyStamped(actual: data.raw, length: 4096, offset: 0, pattern: p, generation: 0, scratch: scratch.pointer).first?.kind, .corrupted)
    }

    func testCorruptedHeaderIsNotTrusted() {
        let data = AlignedBuffer(size: 4096), scratch = AlignedBuffer(size: 4096)
        let p = StampedPattern(seed: 5)
        p.fill(data.pointer, length: 4096, offset: 0, generation: 0)
        // Flip a bit in the offset field: must not be reported as misplaced data.
        data.pointer.storeBytes(of: UInt64(1 << 20), toByteOffset: 16, as: UInt64.self)
        let m = Verifier.verifyStamped(actual: data.raw, length: 4096, offset: 0, pattern: p, generation: 0, scratch: scratch.pointer)
        XCTAssertEqual(m.first?.kind, .bitFlips)
    }

    func testFixedPatternClassification() {
        let a = AlignedBuffer(size: 4096), e = AlignedBuffer(size: 4096)
        FixedPattern.fill(e.pointer, length: 4096, byte: 0xAA)
        FixedPattern.fill(a.pointer, length: 4096, byte: 0xAA)
        a.pointer.storeBytes(of: UInt8(0xAB), toByteOffset: 10, as: UInt8.self)
        let m = Verifier.classifyFixed(actual: a.raw, expected: e.raw, length: 4096, offset: 0)
        XCTAssertEqual(m.kind, .bitFlips)
        XCTAssertEqual(m.bitErrors, 1)
    }
}

final class StatisticsTests: XCTestCase {
    func testHistogramPercentiles() {
        var h = LatencyHistogram()
        for i in 1...1000 { h.record(UInt64(i) * 1_000_000) } // 1 ms … 1000 ms
        XCTAssertEqual(h.count, 1000)
        XCTAssertEqual(h.minNanos, 1_000_000)
        XCTAssertEqual(h.maxNanos, 1_000_000_000)
        let p50 = Double(h.percentile(50)) / 1e6
        let p99 = Double(h.percentile(99)) / 1e6
        XCTAssertEqual(p50, 500, accuracy: 60)
        XCTAssertEqual(p99, 990, accuracy: 100)
        let above = h.countAbove(900_000_000)
        XCTAssertTrue((30...110).contains(above), "countAbove = \(above)")
        var other = LatencyHistogram()
        other.record(5_000_000_000)
        h.merge(other)
        XCTAssertEqual(h.maxNanos, 5_000_000_000)
        XCTAssertEqual(h.count, 1001)
    }

    func testSurfaceMapMarksErrorsAndSlowSegments() {
        var map = SurfaceMapBuilder(start: 0, length: 100 << 20, segmentCount: 10, slowNanos: 100_000_000, verySlowNanos: 1_000_000_000)
        XCTAssertEqual(map.segments.count, 10)
        _ = map.record(offset: 0, length: 1 << 20, nanos: 1_000_000, failed: false)
        _ = map.record(offset: 20 << 20, length: 1 << 20, nanos: 200_000_000, failed: false)
        _ = map.record(offset: 50 << 20, length: 1 << 20, nanos: 1_000_000, failed: true)
        XCTAssertEqual(map.segments[0].status, .ok)
        XCTAssertEqual(map.segments[2].status, .slow)
        XCTAssertEqual(map.segments[5].status, .error)
        XCTAssertEqual(map.segments[9].status, .untested)
    }

    func testThroughputSampler() {
        var s = ThroughputSampler(stage: .fillVerify, phase: "Write", total: 100 << 20, samples: 10, minInterval: 1 << 20)
        var produced = 0
        for _ in 0..<100 { if s.add(1 << 20) != nil { produced += 1 } }
        XCTAssertEqual(produced, 10)
        XCTAssertEqual(s.samples.last?.position ?? 0, 1, accuracy: 0.001)
    }
}
