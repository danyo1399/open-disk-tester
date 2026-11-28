import Foundation

/// Measures write + full-flush latency (F_FULLFSYNC on macOS, which forces the
/// drive to empty its volatile write cache) and verifies the flushed data.
///
/// Extremely long flushes point to failing or overloaded devices; flushes
/// that complete implausibly fast on a spinning disk can indicate a drive or
/// enclosure that ignores cache-flush commands (risking data loss on power
/// failure).
public struct FlushLatencyStage: TestStage {
    public var kind: StageKind { .flushLatency }
    public init() {}

    public func run(_ ctx: StageContext, result: inout StageResult) throws {
        let opts = ctx.configuration.flush
        guard let dir = ctx.scratchDirectory else {
            result.status = .skipped
            return
        }
        let block = max(PatternUnit.size, opts.blockBytes - opts.blockBytes % PatternUnit.size)
        let iterations = max(1, opts.iterations)
        let slots = min(iterations, 4096)
        let path = (dir as NSString).appendingPathComponent("flush.odt")
        defer { unlink(path) }
        let pattern = StampedPattern(seed: ctx.seed ^ 0x464C_5553)
        let buffer = AlignedBuffer(size: block)
        var generations = [UInt64](repeating: 0, count: slots)
        var writeHist = LatencyHistogram()
        var syncHist = LatencyHistogram()

        let io = try ctx.io.open(path: path, mode: .create)
        defer { io.close() }
        let start = MonotonicClock.now()
        for i in 0..<iterations {
            try ctx.checkCancelled()
            let slot = i % slots
            let offset = UInt64(slot * block)
            generations[slot] += 1
            pattern.fill(buffer.pointer, length: block, offset: offset, generation: generations[slot])
            let t0 = MonotonicClock.now()
            do {
                try io.write(from: buffer.raw, count: block, at: offset)
            } catch {
                ctx.issue(.error, .writeError, "Write failed: \(error)", offset: offset, path: path)
                continue
            }
            let t1 = MonotonicClock.now()
            do {
                try io.sync()
            } catch {
                ctx.issue(.error, .flushError, "Flush failed: \(error)", offset: offset, path: path)
            }
            let t2 = MonotonicClock.now()
            writeHist.record(t1 &- t0)
            syncHist.record(t2 &- t1)
            ctx.checkLatency(t2 &- t1, operation: "Flush", offset: offset, path: path)
            ctx.progress(phase: "Write + flush", fraction: Double(i + 1) / Double(iterations) * 0.9)
        }
        let elapsed = MonotonicClock.seconds(since: start)

        // Verify every slot holds its latest generation.
        let readIO = try ctx.io.open(path: path, mode: .readOnly)
        defer { readIO.close() }
        let scratch = AlignedBuffer(size: block)
        var mismatches = MismatchAggregator()
        for slot in 0..<slots where generations[slot] > 0 {
            try ctx.checkCancelled()
            let offset = UInt64(slot * block)
            let n = try readIO.read(into: buffer.pointer, count: block, at: offset)
            if n < block {
                ctx.issue(.error, .dataMismatch, "Flushed data missing (short read)", offset: offset, path: path)
                continue
            }
            for m in Verifier.verifyStamped(actual: buffer.raw, length: block, offset: offset, pattern: pattern,
                                            generation: generations[slot], scratch: scratch.pointer) {
                mismatches.add(m, context: ctx, path: path)
            }
            result.bytesRead += UInt64(block)
        }
        mismatches.finish(context: ctx, result: &result)
        ctx.progress(phase: "Verify", fraction: 1)

        let slow = ctx.configuration.slowIONanos
        result.writeLatency = writeHist.summary(slowThresholdNanos: slow)
        result.syncLatency = syncHist.summary(slowThresholdNanos: slow)
        result.bytesWritten = UInt64(iterations * block)
        result.bytesVerified = result.bytesRead
        let rate = elapsed > 0 ? Double(iterations) / elapsed : 0
        result.metrics = [
            Metric("Flushes", "\(syncHist.count)", numeric: Double(syncHist.count)),
            Metric("Flushes / s", String(format: "%.1f", rate), numeric: rate),
            Metric("Flush median", ByteFormat.latency(syncHist.percentile(50)), numeric: Double(syncHist.percentile(50))),
            Metric("Flush p99", ByteFormat.latency(syncHist.percentile(99)), numeric: Double(syncHist.percentile(99))),
            Metric("Flush max", ByteFormat.latency(syncHist.maxNanos), numeric: Double(syncHist.maxNanos)),
        ]
        if let d = ctx.drive, d.isSolidState == false, syncHist.count > 20, syncHist.percentile(50) < 200_000 {
            result.notes.append("Median flush on a rotational drive completed in under 0.2 ms. The drive or its enclosure may be ignoring cache-flush requests, which risks data loss on power failure.")
            ctx.issue(.warning, .flushError, "Flushes complete implausibly fast for a rotational drive; the write cache may not honour flush requests.")
        }
    }
}
