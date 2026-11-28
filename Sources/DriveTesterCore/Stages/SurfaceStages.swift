import Foundation

/// Shared helpers for raw-device stages.
enum RawDevice {
    struct Target {
        var io: BlockIO
        var geometry: DeviceGeometry
        var start: UInt64
        var length: UInt64
        var chunk: Int
    }

    static func open(_ ctx: StageContext, mode: OpenMode) throws -> Target {
        guard let path = ctx.configuration.rawDevicePath else { throw DriveTesterError("No raw device configured.") }
        let io: BlockIO
        do {
            io = try ctx.io.open(path: path, mode: mode)
        } catch let e as POSIXErrorInfo where e.code == EACCES || e.code == EPERM {
            throw DriveTesterError("Permission denied opening \(path). Surface tests need administrator rights.")
        } catch let e as POSIXErrorInfo where e.code == EBUSY {
            throw DriveTesterError("\(path) is busy. Unmount all volumes on the disk before running a destructive test.")
        }
        let geometry = try io.geometry()
        let bs = UInt64(max(geometry.blockSize, 1))
        let opts = ctx.configuration.surface
        let start = opts.startOffset.roundedDown(to: bs)
        guard start < geometry.totalBytes else { throw DriveTesterError("Start offset is beyond the end of the device.") }
        var length = geometry.totalBytes - start
        if let l = opts.length { length = min(length, l) }
        length = length.roundedDown(to: bs)
        // Chunk must be a multiple of both the device block size and the pattern unit.
        let unit = max(Int(bs), PatternUnit.size)
        let chunk = max(unit, opts.chunkBytes - opts.chunkBytes % unit)
        return Target(io: io, geometry: geometry, start: start, length: length, chunk: chunk)
    }
}

/// Reads every block of the raw device. Read errors are retried and then
/// narrowed down block-by-block so that each unreadable sector is reported
/// by its LBA; slow regions are flagged and summarised in a surface map.
public struct SurfaceReadStage: TestStage {
    public var kind: StageKind { .surfaceRead }
    public init() {}

    public func run(_ ctx: StageContext, result: inout StageResult) throws {
        let target = try RawDevice.open(ctx, mode: .readOnly)
        defer { target.io.close() }
        let opts = ctx.configuration.surface
        let bs = Int(target.geometry.blockSize)
        ctx.log(.info, "Scanning \(ByteFormat.string(target.length)) of \(target.io.path) (block size \(bs) bytes)")
        result.metrics.append(Metric("Device size", ByteFormat.string(target.geometry.totalBytes), numeric: Double(target.geometry.totalBytes)))
        result.metrics.append(Metric("Block size", "\(bs) bytes", numeric: Double(bs)))

        let buffer = AlignedBuffer(size: target.chunk)
        var map = SurfaceMapBuilder(start: target.start, length: target.length, segmentCount: opts.mapSegments,
                                    slowNanos: ctx.configuration.slowIONanos / 4, verySlowNanos: ctx.configuration.slowIONanos)
        var sampler = ThroughputSampler(stage: kind, phase: "Read", total: target.length)
        var hist = LatencyHistogram()
        var bad: [UInt64] = []
        var off = target.start
        let end = target.start + target.length

        while off < end {
            try ctx.checkCancelled()
            let n = Int(min(UInt64(target.chunk), end - off))
            let t0 = MonotonicClock.now()
            var failed = false
            do {
                let got = try target.io.read(into: buffer.pointer, count: n, at: off)
                if got < n {
                    ctx.issue(.error, .capacity, "Device ended early: read returned \(got) of \(n) bytes at offset \(off)", offset: off)
                    break
                }
            } catch {
                failed = true
            }
            let dt = MonotonicClock.now() &- t0
            hist.record(dt)
            if failed {
                ctx.log(.warning, "Read error in chunk at offset \(off); rescanning block by block")
                let unreadable = try rescan(ctx, io: target.io, from: off, length: n, blockSize: bs, buffer: buffer,
                                            retries: opts.retries)
                for lba in unreadable {
                    if bad.count < opts.maxBadSectors { bad.append(lba) }
                    if bad.count <= 100 {
                        ctx.issue(.error, .readError, "Unreadable sector at LBA \(lba) (offset \(lba * UInt64(bs)))", offset: lba * UInt64(bs))
                    }
                }
                if unreadable.isEmpty {
                    ctx.issue(.warning, .readError, "Transient read error at offset \(off): the chunk failed but every block succeeded on retry", offset: off)
                }
                if bad.count >= opts.maxBadSectors {
                    throw DriveTesterError("More than \(opts.maxBadSectors) unreadable sectors – aborting the scan.")
                }
            } else {
                ctx.checkLatency(dt, operation: "Read of \(ByteFormat.string(UInt64(n)))", offset: off)
            }
            if let done = map.record(offset: off, length: UInt64(n), nanos: dt, failed: failed) {
                ctx.segment(map.segments[done])
            }
            off += UInt64(n)
            result.bytesRead += UInt64(n)
            if let s = sampler.add(UInt64(n)) {
                result.throughput.append(s)
                ctx.sample(s)
            }
            ctx.progress(phase: "Reading", fraction: Double(off - target.start) / Double(max(target.length, 1)),
                         bytesDone: off - target.start, bytesTotal: target.length,
                         bytesPerSecond: sampler.samples.last?.bytesPerSecond ?? 0)
        }

        result.surfaceMap = map.segments
        result.badSectors = bad
        result.readLatency = hist.summary(slowThresholdNanos: ctx.configuration.slowIONanos)
        let slowSegments = map.segments.filter { $0.status == .slow || $0.status == .verySlow }.count
        result.metrics.append(Metric("Average read speed", ByteFormat.rate(sampler.averageBytesPerSecond), numeric: sampler.averageBytesPerSecond))
        if let m = sampler.minimumSampleRate { result.metrics.append(Metric("Slowest region", ByteFormat.rate(m), numeric: m)) }
        result.metrics.append(Metric("Unreadable sectors", "\(bad.count)", numeric: Double(bad.count)))
        result.metrics.append(Metric("Slow regions", "\(slowSegments) of \(map.segments.count)", numeric: Double(slowSegments)))
        if slowSegments > max(3, map.segments.count / 100) {
            ctx.issue(.warning, .slowIO, "\(slowSegments) regions of the surface responded slowly – the drive may be retrying weak sectors.")
        }
    }

    /// Re-reads a failed chunk one block at a time; returns LBAs that stay unreadable.
    func rescan(_ ctx: StageContext, io: BlockIO, from: UInt64, length: Int, blockSize: Int, buffer: AlignedBuffer,
                retries: Int) throws -> [UInt64] {
        var bad: [UInt64] = []
        var o = 0
        while o < length {
            try ctx.checkCancelled()
            let offset = from + UInt64(o)
            var ok = false
            for _ in 0...max(0, retries) {
                if (try? io.read(into: buffer.pointer, count: blockSize, at: offset)) != nil {
                    ok = true
                    break
                }
            }
            if !ok { bad.append(offset / UInt64(blockSize)) }
            o += blockSize
        }
        return bad
    }
}

/// DESTRUCTIVE: writes patterns over the whole device and verifies them
/// (badblocks -w style). The final pattern is address-stamped so that
/// aliasing (fake capacity) and misdirected writes are detected as well.
public struct SurfaceWriteStage: TestStage {
    public var kind: StageKind { .surfaceWrite }
    public init() {}

    public func run(_ ctx: StageContext, result: inout StageResult) throws {
        let config = ctx.configuration
        guard config.isDestructive, config.destructiveConfirmation != nil else {
            throw DriveTesterError("Destructive test was not confirmed.")
        }
        if let d = ctx.drive, d.isBootDrive {
            throw DriveTesterError("Refusing to overwrite the boot drive.")
        }
        let target = try RawDevice.open(ctx, mode: .readWrite)
        defer { target.io.close() }
        let patterns = config.surface.writePatterns.isEmpty ? [SurfacePattern.stamped] : config.surface.writePatterns
        let bs = Int(target.geometry.blockSize)
        ctx.log(.warning, "Overwriting \(ByteFormat.string(target.length)) on \(target.io.path) with \(patterns.count) pattern(s)")

        let buffer = AlignedBuffer(size: target.chunk)
        let expected = AlignedBuffer(size: target.chunk)
        var map = SurfaceMapBuilder(start: target.start, length: target.length, segmentCount: config.surface.mapSegments,
                                    slowNanos: config.slowIONanos / 4, verySlowNanos: config.slowIONanos)
        var writeHist = LatencyHistogram(), readHist = LatencyHistogram()
        var badWrite = Set<UInt64>(), badRead = Set<UInt64>()
        let phases = Double(patterns.count * 2)
        let end = target.start + target.length

        for (pi, pattern) in patterns.enumerated() {
            let stamped = StampedPattern(seed: ctx.seed &+ UInt64(pi))
            func fill(_ p: UnsafeMutableRawPointer, _ n: Int, _ offset: UInt64) {
                switch pattern {
                case .fixed(let b): FixedPattern.fill(p, length: n, byte: b)
                case .stamped: stamped.fill(p, length: n, offset: offset, generation: UInt64(pi))
                }
            }
            if case .fixed(let b) = pattern { FixedPattern.fill(buffer.pointer, length: target.chunk, byte: b) }

            // Write
            var sampler = ThroughputSampler(stage: kind, phase: "Write \(pattern)", total: target.length)
            var off = target.start
            while off < end {
                try ctx.checkCancelled()
                let n = Int(min(UInt64(target.chunk), end - off))
                if case .stamped = pattern { fill(buffer.pointer, n, off) }
                let t0 = MonotonicClock.now()
                do {
                    try target.io.write(from: buffer.raw, count: n, at: off)
                } catch {
                    // Narrow down to individual blocks.
                    var o = 0
                    while o < n {
                        if (try? target.io.write(from: buffer.raw + o, count: bs, at: off + UInt64(o))) == nil {
                            let lba = (off + UInt64(o)) / UInt64(bs)
                            if badWrite.insert(lba).inserted && badWrite.count <= 100 {
                                ctx.issue(.error, .writeError, "Write failed at LBA \(lba)", offset: off + UInt64(o))
                            }
                        }
                        o += bs
                    }
                    if badWrite.count > config.surface.maxBadSectors { throw DriveTesterError("Too many write errors – aborting.") }
                }
                let dt = MonotonicClock.now() &- t0
                writeHist.record(dt)
                ctx.checkLatency(dt, operation: "Write", offset: off)
                off += UInt64(n)
                result.bytesWritten += UInt64(n)
                if let s = sampler.add(UInt64(n)) {
                    result.throughput.append(s)
                    ctx.sample(s)
                }
                ctx.progress(phase: "Writing \(pattern)", fraction: (Double(pi * 2) + Double(off - target.start) / Double(target.length)) / phases,
                             bytesDone: off - target.start, bytesTotal: target.length, bytesPerSecond: sampler.samples.last?.bytesPerSecond ?? 0)
            }
            try? target.io.sync()

            // Verify
            var rsampler = ThroughputSampler(stage: kind, phase: "Verify \(pattern)", total: target.length)
            var mismatches = MismatchAggregator()
            off = target.start
            if case .fixed(let b) = pattern { FixedPattern.fill(expected.pointer, length: target.chunk, byte: b) }
            while off < end {
                try ctx.checkCancelled()
                let n = Int(min(UInt64(target.chunk), end - off))
                let t0 = MonotonicClock.now()
                var failed = false
                do {
                    _ = try target.io.read(into: buffer.pointer, count: n, at: off)
                } catch {
                    failed = true
                    var o = 0
                    while o < n {
                        if (try? target.io.read(into: buffer.pointer + o, count: bs, at: off + UInt64(o))) == nil {
                            let lba = (off + UInt64(o)) / UInt64(bs)
                            if badRead.insert(lba).inserted && badRead.count <= 100 {
                                ctx.issue(.error, .readError, "Unreadable sector at LBA \(lba)", offset: off + UInt64(o))
                            }
                        }
                        o += bs
                    }
                }
                let dt = MonotonicClock.now() &- t0
                readHist.record(dt)
                if let done = map.record(offset: off, length: UInt64(n), nanos: dt, failed: failed) {
                    if pi == patterns.count - 1 { ctx.segment(map.segments[done]) }
                }
                if !failed {
                    switch pattern {
                    case .stamped:
                        for m in Verifier.verifyStamped(actual: buffer.raw, length: n, offset: off, pattern: stamped,
                                                        generation: UInt64(pi), scratch: expected.pointer) {
                            mismatches.add(m, context: ctx, path: target.io.path)
                        }
                    case .fixed:
                        if memcmp(buffer.raw, expected.raw, n) != 0 {
                            let unit = PatternUnit.size
                            for u in 0..<(n / unit) where memcmp(buffer.raw + u * unit, expected.raw + u * unit, unit) != 0 {
                                let m = Verifier.classifyFixed(actual: buffer.raw + u * unit, expected: expected.raw + u * unit,
                                                               length: unit, offset: off + UInt64(u * unit))
                                mismatches.add(m, context: ctx, path: target.io.path)
                            }
                        }
                    }
                }
                off += UInt64(n)
                result.bytesRead += UInt64(n)
                if let s = rsampler.add(UInt64(n)) {
                    result.throughput.append(s)
                    ctx.sample(s)
                }
                ctx.progress(phase: "Verifying \(pattern)", fraction: (Double(pi * 2 + 1) + Double(off - target.start) / Double(target.length)) / phases,
                             bytesDone: off - target.start, bytesTotal: target.length, bytesPerSecond: rsampler.samples.last?.bytesPerSecond ?? 0)
            }
            mismatches.finish(context: ctx, result: &result)
            result.metrics.append(Metric("Pattern \(pattern)", "write \(ByteFormat.rate(sampler.averageBytesPerSecond)), verify \(ByteFormat.rate(rsampler.averageBytesPerSecond)), \(mismatches.total) bad blocks",
                                         numeric: Double(mismatches.total)))
        }
        result.bytesVerified = result.bytesRead
        result.surfaceMap = map.segments
        result.badSectors = Array(badWrite.union(badRead)).sorted()
        result.writeLatency = writeHist.summary(slowThresholdNanos: config.slowIONanos)
        result.readLatency = readHist.summary(slowThresholdNanos: config.slowIONanos)
        result.metrics.append(Metric("Unwritable sectors", "\(badWrite.count)", numeric: Double(badWrite.count)))
        result.metrics.append(Metric("Unreadable sectors", "\(badRead.count)", numeric: Double(badRead.count)))
        result.notes.append("The drive's previous contents were erased. Reformat it with Disk Utility before use.")
    }
}
