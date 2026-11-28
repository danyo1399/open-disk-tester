import Foundation

/// Multi-threaded random read/write stress test with continuous verification.
///
/// Each block of the test file carries a write *generation*. Writers bump the
/// generation and stamp it into the data; readers verify that they get back
/// exactly the latest generation. A final sequential pass after a full flush
/// verifies every block again, which exposes lost or reordered writes and
/// controller/cache bugs that only appear under concurrent random load.
public struct RandomIOStage: TestStage {
    public var kind: StageKind { .randomIO }
    public init() {}

    private final class Shared: @unchecked Sendable {
        let generations: UnsafeMutablePointer<UInt32>
        let count: Int
        let lock = Mutex()
        var readHist = LatencyHistogram()
        var writeHist = LatencyHistogram()
        var reads: UInt64 = 0
        var writes: UInt64 = 0
        var errors = 0
        var mismatches = MismatchAggregator()

        init(count: Int) {
            self.count = count
            generations = UnsafeMutablePointer<UInt32>.allocate(capacity: count)
            generations.initialize(repeating: 0, count: count)
        }

        deinit { generations.deallocate() }
    }

    public func run(_ ctx: StageContext, result: inout StageResult) throws {
        let opts = ctx.configuration.randomIO
        guard let dir = ctx.scratchDirectory else {
            result.status = .skipped
            return
        }
        let block = opts.blockBytes
        let threads = max(1, opts.threads)
        let space = try FileSystemSpace.of(path: dir)
        let reserve = ctx.configuration.fill.reserveBytes
        let maxBySpace = space.availableBytes > reserve ? (space.availableBytes - reserve) / 2 : 0
        let size = min(opts.fileBytes, maxBySpace).roundedDown(to: UInt64(block * threads))
        guard size >= UInt64(block * threads * 16) else {
            ctx.issue(.warning, .capacity, "Not enough free space for the random I/O test.")
            result.status = .skipped
            return
        }
        let blocks = Int(size / UInt64(block))
        let path = (dir as NSString).appendingPathComponent("random.odt")
        let pattern = StampedPattern(seed: ctx.seed)
        defer { unlink(path) }

        // ---- Prefill ---------------------------------------------------------
        ctx.log(.info, "Preparing a \(ByteFormat.string(size)) test file")
        let prefillChunk = 4 << 20
        let buf = AlignedBuffer(size: prefillChunk)
        do {
            let io = try ctx.io.open(path: path, mode: .create)
            defer { io.close() }
            var off: UInt64 = 0
            while off < size {
                try ctx.checkCancelled()
                let n = Int(min(UInt64(prefillChunk), size - off))
                pattern.fill(buf.pointer, length: n, offset: off, generation: 0)
                try io.write(from: buf.raw, count: n, at: off)
                off += UInt64(n)
                ctx.progress(phase: "Preparing", fraction: Double(off) / Double(size) * 0.1, bytesDone: off, bytesTotal: size)
            }
            try io.sync()
        }
        result.bytesWritten += size

        // ---- Random phase ----------------------------------------------------
        let shared = Shared(count: blocks)
        let deadline = MonotonicClock.now() + UInt64(opts.durationSeconds * 1e9)
        let started = MonotonicClock.now()
        let maxOpsPerThread = opts.maxOperations.map { max(1, $0 / threads) }
        let readPercent = opts.readPercent
        let slow = ctx.configuration.slowIONanos
        let group = DispatchGroup()
        let openError = Locked<Error?>(nil)
        let blocksPerThread = blocks / threads

        for t in 0..<threads {
            group.enter()
            let thread = Thread {
                defer { group.leave() }
                let io: BlockIO
                do {
                    io = try ctx.io.open(path: path, mode: .readWrite)
                } catch {
                    openError.set(error)
                    return
                }
                defer { io.close() }
                let data = AlignedBuffer(size: block)
                let expected = AlignedBuffer(size: block)
                var rng = SystemRandomNumberGenerator()
                var local = LatencyHistogram()
                var localW = LatencyHistogram()
                var reads: UInt64 = 0, writes: UInt64 = 0
                var ops = 0
                while !ctx.isCancelled && MonotonicClock.now() < deadline {
                    if let cap = maxOpsPerThread, ops >= cap { break }
                    ops += 1
                    // Thread t owns blocks t, t+threads, t+2*threads … so generations never race.
                    let idx = t + threads * Int.random(in: 0..<blocksPerThread, using: &rng)
                    let offset = UInt64(idx) * UInt64(block)
                    let isRead = Int.random(in: 0..<100, using: &rng) < readPercent
                    let gen = UInt64(shared.generations[idx])
                    if isRead {
                        let t0 = MonotonicClock.now()
                        do {
                            let n = try io.read(into: data.pointer, count: block, at: offset)
                            let dt = MonotonicClock.now() &- t0
                            local.record(dt)
                            if dt >= slow { ctx.checkLatency(dt, operation: "Random read", offset: offset, path: path) }
                            reads += 1
                            if n < block {
                                ctx.issue(.error, .dataMismatch, "Short read (\(n) of \(block) bytes)", offset: offset, path: path)
                                continue
                            }
                            let bad = Verifier.verifyStamped(actual: data.raw, length: block, offset: offset, pattern: pattern,
                                                             generation: gen, scratch: expected.pointer)
                            if !bad.isEmpty {
                                shared.lock.withLock { for m in bad { shared.mismatches.add(m, context: ctx, path: path) } }
                            }
                        } catch {
                            shared.lock.withLock { shared.errors += 1 }
                            ctx.issue(.error, .readError, "Random read failed: \(error)", offset: offset, path: path)
                        }
                    } else {
                        let newGen = gen + 1
                        pattern.fill(data.pointer, length: block, offset: offset, generation: newGen)
                        let t0 = MonotonicClock.now()
                        do {
                            try io.write(from: data.raw, count: block, at: offset)
                            let dt = MonotonicClock.now() &- t0
                            localW.record(dt)
                            if dt >= slow { ctx.checkLatency(dt, operation: "Random write", offset: offset, path: path) }
                            shared.generations[idx] = UInt32(truncatingIfNeeded: newGen)
                            writes += 1
                        } catch {
                            shared.lock.withLock { shared.errors += 1 }
                            ctx.issue(.error, .writeError, "Random write failed: \(error)", offset: offset, path: path)
                        }
                    }
                    if shared.lock.withLock({ shared.errors }) > 64 { break }
                    if t == 0 && ops % 64 == 0 {
                        let elapsed = Double(MonotonicClock.now() &- started) / 1e9
                        // Estimate from thread 0's share of the work.
                        let total = (reads + writes) * UInt64(threads)
                        let fraction: Double
                        if let cap = maxOpsPerThread {
                            fraction = Double(ops) / Double(cap)
                        } else {
                            fraction = elapsed / max(opts.durationSeconds, 0.001)
                        }
                        ctx.progress(phase: "Random I/O", fraction: 0.1 + fraction.clamped(0, 1) * 0.7,
                                     bytesDone: total * UInt64(block), bytesTotal: 0,
                                     bytesPerSecond: elapsed > 0 ? Double(total * UInt64(block)) / elapsed : 0)
                    }
                }
                shared.lock.withLock {
                    shared.readHist.merge(local)
                    shared.writeHist.merge(localW)
                    shared.reads += reads
                    shared.writes += writes
                }
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
        group.wait()
        if let e = openError.get() { throw e }
        try ctx.checkCancelled()
        let elapsed = Double(MonotonicClock.now() &- started) / 1e9
        if shared.errors > 64 { throw DriveTesterError("Too many I/O errors during random I/O – aborting.") }

        // ---- Final verification after a full flush ----------------------------
        ctx.log(.info, "Flushing and re-verifying every block")
        do {
            let io = try ctx.io.open(path: path, mode: .readWrite)
            try io.sync()
            io.close()
        } catch {
            ctx.issue(.error, .flushError, "Flush failed: \(error)", path: path)
        }
        do {
            let io = try ctx.io.open(path: path, mode: .readOnly)
            defer { io.close() }
            let chunk = prefillChunk - prefillChunk % block
            let expected = AlignedBuffer(size: chunk)
            var off: UInt64 = 0
            var finalMismatches = MismatchAggregator()
            while off < size {
                try ctx.checkCancelled()
                let n = Int(min(UInt64(chunk), size - off))
                let got = try io.read(into: buf.pointer, count: n, at: off)
                if got < n {
                    ctx.issue(.error, .dataMismatch, "Test file shorter than expected", offset: off + UInt64(got), path: path)
                    break
                }
                let firstBlock = Int(off / UInt64(block))
                let unitsPerBlock = block / PatternUnit.size
                pattern.fill(expected.pointer, length: n, offset: off) { u in
                    UInt64(shared.generations[firstBlock + u / unitsPerBlock])
                }
                if memcmp(buf.raw, expected.raw, n) != 0 {
                    for u in 0..<(n / PatternUnit.size) {
                        let a = buf.raw + u * PatternUnit.size
                        let e = expected.raw + u * PatternUnit.size
                        if memcmp(a, e, PatternUnit.size) != 0 {
                            let gen = UInt64(shared.generations[firstBlock + u / unitsPerBlock])
                            let m = Verifier.classifyStamped(actual: a, expected: e, offset: off + UInt64(u * PatternUnit.size),
                                                             seed: pattern.seed, generation: gen)
                            finalMismatches.add(m, context: ctx, path: path)
                        }
                    }
                }
                off += UInt64(n)
                result.bytesRead += UInt64(n)
                ctx.progress(phase: "Final verify", fraction: 0.8 + Double(off) / Double(size) * 0.2, bytesDone: off, bytesTotal: size)
            }
            finalMismatches.finish(context: ctx, result: &result)
            result.metrics.append(Metric("Blocks wrong after flush", "\(finalMismatches.total)", numeric: Double(finalMismatches.total)))
        } catch let e as CancelledError {
            throw e
        } catch {
            ctx.issue(.error, .readError, "Final verification failed: \(error)", path: path)
        }

        shared.mismatches.finish(context: ctx, result: &result)
        let slowNs = ctx.configuration.slowIONanos
        result.readLatency = shared.readHist.summary(slowThresholdNanos: slowNs)
        result.writeLatency = shared.writeHist.summary(slowThresholdNanos: slowNs)
        result.bytesRead += shared.reads * UInt64(block)
        result.bytesWritten += shared.writes * UInt64(block)
        result.bytesVerified = result.bytesRead
        let readIOPS = elapsed > 0 ? Double(shared.reads) / elapsed : 0
        let writeIOPS = elapsed > 0 ? Double(shared.writes) / elapsed : 0
        result.metrics.insert(contentsOf: [
            Metric("Test file", ByteFormat.string(size), numeric: Double(size)),
            Metric("Threads × block", "\(threads) × \(ByteFormat.string(UInt64(block)))"),
            Metric("Random read IOPS", String(format: "%.0f", readIOPS), numeric: readIOPS),
            Metric("Random write IOPS", String(format: "%.0f", writeIOPS), numeric: writeIOPS),
            Metric("Operations", "\(shared.reads) reads, \(shared.writes) writes", numeric: Double(shared.reads + shared.writes)),
            Metric("Verification mismatches (live)", "\(shared.mismatches.total)", numeric: Double(shared.mismatches.total)),
        ], at: 0)
    }
}
