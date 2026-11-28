import Foundation

/// Log-scale latency histogram (≈ 9% bucket resolution from 1 µs to ~1 hour).
public struct LatencyHistogram: Sendable {
    private static let bucketsPerOctave = 8
    private static let octaves = 32 // 1 µs * 2^32 ≈ 71 minutes
    private var buckets = [UInt64](repeating: 0, count: LatencyHistogram.bucketsPerOctave * LatencyHistogram.octaves + 1)
    public private(set) var count: UInt64 = 0
    public private(set) var totalNanos: UInt64 = 0
    public private(set) var minNanos: UInt64 = .max
    public private(set) var maxNanos: UInt64 = 0

    public init() {}

    @inline(__always)
    private static func bucket(for nanos: UInt64) -> Int {
        let micros = Double(max(nanos, 1000)) / 1000
        let idx = Int(log2(micros) * Double(bucketsPerOctave))
        return min(max(idx, 0), bucketsPerOctave * octaves)
    }

    private static func upperBound(of bucket: Int) -> UInt64 {
        UInt64(pow(2, Double(bucket + 1) / Double(bucketsPerOctave)) * 1000)
    }

    public mutating func record(_ nanos: UInt64) {
        buckets[LatencyHistogram.bucket(for: nanos)] += 1
        count += 1
        totalNanos &+= nanos
        if nanos < minNanos { minNanos = nanos }
        if nanos > maxNanos { maxNanos = nanos }
    }

    public mutating func merge(_ other: LatencyHistogram) {
        for i in 0..<buckets.count { buckets[i] += other.buckets[i] }
        count += other.count
        totalNanos &+= other.totalNanos
        minNanos = min(minNanos, other.minNanos)
        maxNanos = max(maxNanos, other.maxNanos)
    }

    public func percentile(_ p: Double) -> UInt64 {
        guard count > 0 else { return 0 }
        let target = UInt64((Double(count) * p / 100).rounded(.up))
        var seen: UInt64 = 0
        for (i, c) in buckets.enumerated() where c > 0 {
            seen += c
            if seen >= max(target, 1) {
                return min(max(LatencyHistogram.upperBound(of: i), minNanos), maxNanos)
            }
        }
        return maxNanos
    }

    public func countAbove(_ nanos: UInt64) -> UInt64 {
        let b = LatencyHistogram.bucket(for: nanos)
        var total: UInt64 = 0
        for i in (b + 1)..<buckets.count { total += buckets[i] }
        return total
    }

    public func summary(slowThresholdNanos: UInt64) -> LatencySummary {
        LatencySummary(count: count,
                       minNanos: count > 0 ? minNanos : 0,
                       maxNanos: maxNanos,
                       meanNanos: count > 0 ? totalNanos / count : 0,
                       p50Nanos: percentile(50),
                       p90Nanos: percentile(90),
                       p99Nanos: percentile(99),
                       p999Nanos: percentile(99.9),
                       slowCount: countAbove(slowThresholdNanos))
    }
}

public struct LatencySummary: Codable, Sendable, Equatable {
    public var count: UInt64
    public var minNanos: UInt64
    public var maxNanos: UInt64
    public var meanNanos: UInt64
    public var p50Nanos: UInt64
    public var p90Nanos: UInt64
    public var p99Nanos: UInt64
    public var p999Nanos: UInt64
    public var slowCount: UInt64

    public var oneLine: String {
        "n=\(count) min \(ByteFormat.latency(minNanos)) · p50 \(ByteFormat.latency(p50Nanos)) · p99 \(ByteFormat.latency(p99Nanos)) · max \(ByteFormat.latency(maxNanos))"
    }
}

/// Throughput measured over a region of the test.
public struct ThroughputSample: Codable, Sendable, Equatable {
    public var stage: StageKind
    public var phase: String
    /// Position within the phase, 0...1.
    public var position: Double
    public var offset: UInt64
    public var bytesPerSecond: Double
}

/// Collects throughput samples at a fixed byte granularity.
public struct ThroughputSampler {
    public let stage: StageKind
    public let phase: String
    public let total: UInt64
    private let interval: UInt64
    private var windowBytes: UInt64 = 0
    private var windowStart: UInt64 = MonotonicClock.now()
    private var done: UInt64 = 0
    public private(set) var samples: [ThroughputSample] = []
    private let phaseStart = MonotonicClock.now()

    public init(stage: StageKind, phase: String, total: UInt64, samples: Int = 300, minInterval: UInt64 = 8 << 20) {
        self.stage = stage
        self.phase = phase
        self.total = max(total, 1)
        self.interval = max(total / UInt64(max(samples, 1)), minInterval)
    }

    /// Adds processed bytes; returns a sample when a window completes.
    public mutating func add(_ bytes: UInt64) -> ThroughputSample? {
        windowBytes += bytes
        done += bytes
        guard windowBytes >= interval || done >= total else { return nil }
        let now = MonotonicClock.now()
        let secs = Double(now &- windowStart) / 1e9
        let s = ThroughputSample(stage: stage, phase: phase, position: min(1, Double(done) / Double(total)), offset: done,
                                 bytesPerSecond: secs > 0 ? Double(windowBytes) / secs : 0)
        samples.append(s)
        windowBytes = 0
        windowStart = now
        return s
    }

    public var averageBytesPerSecond: Double {
        let secs = MonotonicClock.seconds(since: phaseStart)
        return secs > 0 ? Double(done) / secs : 0
    }

    public var minimumSampleRate: Double? { samples.map(\.bytesPerSecond).filter { $0 > 0 }.min() }
    public var bytesDone: UInt64 { done }
}

/// Status of a region of the device for the surface map.
public enum SegmentStatus: String, Codable, Sendable, Comparable {
    case untested, ok, slow, verySlow, error

    private var rank: Int {
        switch self {
        case .untested: return 0
        case .ok: return 1
        case .slow: return 2
        case .verySlow: return 3
        case .error: return 4
        }
    }

    public static func < (lhs: SegmentStatus, rhs: SegmentStatus) -> Bool { lhs.rank < rhs.rank }
}

public struct SurfaceSegment: Codable, Sendable, Equatable {
    public var index: Int
    public var startOffset: UInt64
    public var length: UInt64
    public var bytesPerSecond: Double
    public var maxLatencyNanos: UInt64
    public var status: SegmentStatus
    public var errorCount: Int
}

/// Accumulates per-region statistics while a device is scanned sequentially.
public struct SurfaceMapBuilder {
    public let start: UInt64
    public let length: UInt64
    public let segmentCount: Int
    public let slowNanos: UInt64
    public let verySlowNanos: UInt64
    public private(set) var segments: [SurfaceSegment]
    private var timeNanos: [UInt64]
    private var bytes: [UInt64]

    public init(start: UInt64, length: UInt64, segmentCount: Int, slowNanos: UInt64, verySlowNanos: UInt64) {
        self.start = start
        self.length = max(length, 1)
        let n = max(1, min(segmentCount, Int(max(length / (1 << 20), 1))))
        self.segmentCount = n
        self.slowNanos = slowNanos
        self.verySlowNanos = verySlowNanos
        let segLen = (self.length + UInt64(n) - 1) / UInt64(n)
        segments = (0..<n).map { i in
            let s = start + UInt64(i) * segLen
            let l = min(segLen, (start + length) > s ? (start + length) - s : 0)
            return SurfaceSegment(index: i, startOffset: s, length: l, bytesPerSecond: 0, maxLatencyNanos: 0, status: .untested, errorCount: 0)
        }
        timeNanos = Array(repeating: 0, count: n)
        bytes = Array(repeating: 0, count: n)
    }

    public func segmentIndex(for offset: UInt64) -> Int {
        let segLen = (length + UInt64(segmentCount) - 1) / UInt64(segmentCount)
        return min(segmentCount - 1, Int((offset - start) / max(segLen, 1)))
    }

    /// Records an operation. Returns the index of a segment that has just been
    /// completed (so callers can publish it), if any.
    public mutating func record(offset: UInt64, length len: UInt64, nanos: UInt64, failed: Bool) -> Int? {
        let i = segmentIndex(for: offset)
        timeNanos[i] += nanos
        bytes[i] += len
        var seg = segments[i]
        seg.maxLatencyNanos = max(seg.maxLatencyNanos, nanos)
        if failed { seg.errorCount += 1 }
        let latencyStatus: SegmentStatus = nanos >= verySlowNanos ? .verySlow : (nanos >= slowNanos ? .slow : .ok)
        let newStatus: SegmentStatus = failed ? .error : latencyStatus
        seg.status = max(seg.status == .untested ? .ok : seg.status, newStatus)
        seg.bytesPerSecond = timeNanos[i] > 0 ? Double(bytes[i]) / (Double(timeNanos[i]) / 1e9) : 0
        segments[i] = seg
        if offset + len >= seg.startOffset + seg.length { return i }
        return nil
    }
}
