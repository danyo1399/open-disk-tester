import Foundation

/// Fills free space with address-stamped data in large files, flushes every
/// file to stable storage, then reads everything back and verifies it.
///
/// This is the most important file-level test: it catches counterfeit
/// capacity (writes that wrap around and overwrite earlier data), bit
/// corruption, lost writes, controller faults that only appear when the
/// drive is full, and it profiles sequential throughput across the drive
/// (revealing SLC-cache exhaustion and thermal throttling).
public struct FillVerifyStage: TestStage {
    public var kind: StageKind { .fillVerify }
    public init() {}

    struct WrittenFile {
        var path: String
        var logicalBase: UInt64
        var bytes: UInt64
    }

    public func run(_ ctx: StageContext, result: inout StageResult) throws {
        let opts = ctx.configuration.fill
        guard let dir = ctx.scratchDirectory else {
            result.status = .skipped
            result.notes.append("No test directory configured.")
            return
        }
        let chunk = opts.chunkBytes
        let space = try FileSystemSpace.of(path: dir)
        let usable = space.availableBytes > opts.reserveBytes ? space.availableBytes - opts.reserveBytes : 0
        var target = UInt64(Double(usable) * opts.fraction)
        if let maxBytes = opts.maxBytes { target = min(target, maxBytes) }
        target = target.roundedDown(to: UInt64(chunk))
        guard target >= UInt64(chunk) else {
            ctx.issue(.warning, .capacity, "Not enough free space for the fill test (available \(ByteFormat.string(space.availableBytes)), reserve \(ByteFormat.string(opts.reserveBytes))).")
            result.status = .skipped
            return
        }
        let fileBytes = max(UInt64(chunk), min(opts.fileBytes, target).roundedDown(to: UInt64(chunk)))
        let fileCount = Int((target + fileBytes - 1) / fileBytes)
        ctx.log(.info, "Writing \(ByteFormat.string(target)) in \(fileCount) files (available \(ByteFormat.string(space.availableBytes)))")
        result.metrics.append(Metric("Free space before test", ByteFormat.string(space.availableBytes), numeric: Double(space.availableBytes)))

        let pattern = StampedPattern(seed: ctx.seed)
        let buffer = AlignedBuffer(size: chunk)
        let scratch = AlignedBuffer(size: chunk)
        var writeHist = LatencyHistogram()
        var readHist = LatencyHistogram()
        var syncHist = LatencyHistogram()
        var files: [WrittenFile] = []
        var writeSampler = ThroughputSampler(stage: kind, phase: "Write", total: target)
        var written: UInt64 = 0
        var writeErrors = 0
        var volumeFull = false
        var warnedCache = false
        defer {
            if !opts.keepFiles { for f in files { unlink(f.path) } }
        }

        // ---- Write phase -------------------------------------------------
        writeLoop: for index in 0..<fileCount {
            try ctx.checkCancelled()
            let base = UInt64(index) * fileBytes
            let thisFile = min(fileBytes, target - base)
            let path = (dir as NSString).appendingPathComponent(String(format: "fill-%05d.odt", index))
            let io: BlockIO
            do {
                io = try ctx.io.open(path: path, mode: .create)
            } catch let e as POSIXErrorInfo where e.isNoSpace {
                volumeFull = true
                break writeLoop
            }
            if !io.isUncached && !warnedCache {
                warnedCache = true
                ctx.issue(.warning, .environment, "The OS cache could not be bypassed on this volume; read-back verification may partly come from memory.")
            }
            files.append(WrittenFile(path: path, logicalBase: base, bytes: 0))
            var off: UInt64 = 0
            while off < thisFile {
                try ctx.checkCancelled()
                let n = Int(min(UInt64(chunk), thisFile - off))
                pattern.fill(buffer.pointer, length: n, offset: base + off, generation: 0)
                let t0 = MonotonicClock.now()
                do {
                    try io.write(from: buffer.raw, count: n, at: off)
                } catch let e as POSIXErrorInfo {
                    if e.isNoSpace {
                        volumeFull = true
                        io.close()
                        break writeLoop
                    }
                    writeErrors += 1
                    ctx.issue(.error, .writeError, "Write failed: \(e)", offset: base + off, path: path)
                    if writeErrors >= 16 {
                        io.close()
                        throw DriveTesterError("Too many write errors – aborting the fill test.")
                    }
                    off += UInt64(n)
                    continue
                }
                let dt = MonotonicClock.now() &- t0
                writeHist.record(dt)
                ctx.checkLatency(dt, operation: "Write of \(ByteFormat.string(UInt64(n)))", offset: base + off, path: path)
                off += UInt64(n)
                written += UInt64(n)
                files[files.count - 1].bytes = off
                if let s = writeSampler.add(UInt64(n)) {
                    result.throughput.append(s)
                    ctx.sample(s)
                }
                ctx.progress(phase: "Writing", fraction: Double(written) / Double(target) * 0.5, bytesDone: written,
                             bytesTotal: target, bytesPerSecond: writeSampler.samples.last?.bytesPerSecond ?? 0)
            }
            let t0 = MonotonicClock.now()
            do {
                try io.sync()
            } catch {
                ctx.issue(.error, .flushError, "Flushing \(path) failed: \(error)", path: path)
            }
            syncHist.record(MonotonicClock.now() &- t0)
            io.close()
        }
        result.bytesWritten = written
        let writeRate = writeSampler.averageBytesPerSecond

        if volumeFull {
            let expected = target
            ctx.log(.info, "Volume became full after \(ByteFormat.string(written))")
            if Double(written) < Double(expected) * 0.9 {
                ctx.issue(.warning, .capacity,
                          "The volume reported \(ByteFormat.string(space.availableBytes)) available but became full after \(ByteFormat.string(written)).")
            }
        }

        // ---- Verify phase ------------------------------------------------
        var mismatches = MismatchAggregator()
        var readSampler = ThroughputSampler(stage: kind, phase: "Read", total: max(written, 1))
        var verified: UInt64 = 0
        var readErrors = 0
        for file in files where file.bytes > 0 {
            try ctx.checkCancelled()
            let io: BlockIO
            do {
                io = try ctx.io.open(path: file.path, mode: .readOnly)
            } catch {
                ctx.issue(.error, .fileSystem, "Test file disappeared or cannot be opened: \(error)", path: file.path)
                continue
            }
            defer { io.close() }
            var off: UInt64 = 0
            while off < file.bytes {
                try ctx.checkCancelled()
                let n = Int(min(UInt64(chunk), file.bytes - off))
                let t0 = MonotonicClock.now()
                let got: Int
                do {
                    got = try io.read(into: buffer.pointer, count: n, at: off)
                } catch {
                    readErrors += 1
                    ctx.issue(.error, .readError, "Read failed: \(error)", offset: file.logicalBase + off, path: file.path)
                    if readErrors >= 64 { throw DriveTesterError("Too many read errors – aborting verification.") }
                    off += UInt64(n)
                    continue
                }
                let dt = MonotonicClock.now() &- t0
                readHist.record(dt)
                ctx.checkLatency(dt, operation: "Read of \(ByteFormat.string(UInt64(n)))", offset: file.logicalBase + off, path: file.path)
                if got < n {
                    ctx.issue(.error, .dataMismatch, "File is shorter than written: expected \(file.bytes) bytes, read ended at \(off + UInt64(got)).",
                              offset: file.logicalBase + off + UInt64(got), path: file.path)
                    break
                }
                for m in Verifier.verifyStamped(actual: buffer.raw, length: n, offset: file.logicalBase + off, pattern: pattern,
                                                generation: 0, scratch: scratch.pointer) {
                    mismatches.add(m, context: ctx, path: file.path)
                }
                off += UInt64(n)
                verified += UInt64(n)
                if let s = readSampler.add(UInt64(n)) {
                    result.throughput.append(s)
                    ctx.sample(s)
                }
                ctx.progress(phase: "Verifying", fraction: 0.5 + Double(verified) / Double(max(written, 1)) * 0.5,
                             bytesDone: verified, bytesTotal: written,
                             bytesPerSecond: readSampler.samples.last?.bytesPerSecond ?? 0)
            }
        }
        result.bytesRead = verified
        result.bytesVerified = verified - UInt64(mismatches.total) * UInt64(PatternUnit.size)
        mismatches.finish(context: ctx, result: &result)

        let slow = ctx.configuration.slowIONanos
        result.writeLatency = writeHist.summary(slowThresholdNanos: slow)
        result.readLatency = readHist.summary(slowThresholdNanos: slow)
        result.syncLatency = syncHist.summary(slowThresholdNanos: slow)
        result.metrics.append(Metric("Data written", ByteFormat.string(written), numeric: Double(written)))
        result.metrics.append(Metric("Data verified", ByteFormat.string(verified), numeric: Double(verified)))
        result.metrics.append(Metric("Sequential write", ByteFormat.rate(writeRate), numeric: writeRate))
        result.metrics.append(Metric("Sequential read", ByteFormat.rate(readSampler.averageBytesPerSecond), numeric: readSampler.averageBytesPerSecond))
        if let minW = writeSampler.minimumSampleRate {
            result.metrics.append(Metric("Slowest write region", ByteFormat.rate(minW), numeric: minW))
            if writeRate > 0 && minW < writeRate * 0.1 && written > 1 << 30 {
                result.notes.append("Write speed dropped below 10% of the average in some regions (cache exhaustion, throttling or weak areas).")
            }
        }
        if let minR = readSampler.minimumSampleRate {
            result.metrics.append(Metric("Slowest read region", ByteFormat.rate(minR), numeric: minR))
        }
        result.metrics.append(Metric("Corrupted blocks", "\(mismatches.total)", numeric: Double(mismatches.total)))
        result.metrics.append(Metric("Cache bypass", warnedCache ? "not available" : "yes"))
    }
}
