import Foundation

/// Exercises file-system metadata: create, write, fsync, stat, rename across
/// directories, enumerate, read back and delete thousands of small files.
/// Particularly valuable for network shares (SMB/NFS/AFP), where most real
/// problems are metadata, locking or caching related rather than media faults.
public struct MetadataStressStage: TestStage {
    public var kind: StageKind { .metadataStress }
    public init() {}

    public func run(_ ctx: StageContext, result: inout StageResult) throws {
        let opts = ctx.configuration.metadata
        guard let dir = ctx.scratchDirectory else {
            result.status = .skipped
            return
        }
        let fm = FileManager.default
        let root = (dir as NSString).appendingPathComponent("metadata")
        defer { try? fm.removeItem(atPath: root) }
        let dirs = max(1, opts.directories)
        let perDir = max(1, opts.filesPerDirectory)
        let total = dirs * perDir
        let pattern = StampedPattern(seed: ctx.seed ^ 0x4D45_5441)
        let maxSize = max(1, opts.maxFileBytes)
        let bufSize = (maxSize + PatternUnit.size - 1) / PatternUnit.size * PatternUnit.size
        let buffer = AlignedBuffer(size: bufSize)
        let readBuffer = AlignedBuffer(size: bufSize)
        var rng = SplitMixRNG(seed: ctx.seed)
        var createHist = LatencyHistogram(), statHist = LatencyHistogram(), renameHist = LatencyHistogram()
        var readHist = LatencyHistogram(), deleteHist = LatencyHistogram(), syncHist = LatencyHistogram()
        var sizes = [Int](repeating: 0, count: total)
        var bytesWritten: UInt64 = 0
        let stageStart = MonotonicClock.now()

        func dirPath(_ d: Int) -> String { (root as NSString).appendingPathComponent(String(format: "d%03d", d)) }
        func filePath(_ i: Int, renamed: Bool) -> String {
            let d = renamed ? (i / perDir + 1) % dirs : i / perDir
            return (dirPath(d) as NSString).appendingPathComponent(String(format: renamed ? "r%06d.odt" : "f%06d.tmp", i))
        }
        func content(_ i: Int, size: Int) {
            pattern.fill(buffer.pointer, length: bufSize, offset: UInt64(i) << 32, generation: UInt64(size))
        }
        func step(_ phase: String, _ done: Int, _ base: Double, _ span: Double) {
            ctx.progress(phase: phase, fraction: base + Double(done) / Double(total) * span)
        }

        // 1. Directories
        for d in 0..<dirs {
            try ctx.checkCancelled()
            do {
                try fm.createDirectory(atPath: dirPath(d), withIntermediateDirectories: true)
            } catch {
                ctx.issue(.error, .fileSystem, "Creating a directory failed: \(error.localizedDescription)", path: dirPath(d))
                throw DriveTesterError("Cannot create directories on the test volume.")
            }
        }

        // 2. Create + write (+ periodic fsync)
        for i in 0..<total {
            try ctx.checkCancelled()
            let size = Int(rng.next() % UInt64(maxSize + 1))
            sizes[i] = size
            content(i, size: size)
            let path = filePath(i, renamed: false)
            let t0 = MonotonicClock.now()
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if fd < 0 {
                ctx.issue(.error, .fileSystem, "Create failed: \(POSIXErrorInfo(operation: "create", path: path))", path: path)
                sizes[i] = -1
                continue
            }
            var ok = true
            var done = 0
            while done < size {
                let n = write(fd, buffer.raw + done, size - done)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    ok = false
                    break
                }
                done += n
            }
            if !ok {
                ctx.issue(.error, .writeError, "Write failed: \(POSIXErrorInfo(operation: "write", path: path))", path: path)
            }
            if opts.syncEvery > 0 && i % opts.syncEvery == 0 {
                let s0 = MonotonicClock.now()
                if fsync(fd) != 0 { ctx.issue(.error, .flushError, "fsync failed: \(POSIXErrorInfo(operation: "fsync", path: path))", path: path) }
                syncHist.record(MonotonicClock.now() &- s0)
            }
            if close(fd) != 0 { ctx.issue(.error, .fileSystem, "close failed: \(POSIXErrorInfo(operation: "close", path: path))", path: path) }
            let dt = MonotonicClock.now() &- t0
            createHist.record(dt)
            ctx.checkLatency(dt, operation: "Create + write", offset: nil, path: path)
            bytesWritten += UInt64(size)
            step("Creating files", i + 1, 0, 0.3)
        }

        // 3. stat
        for i in 0..<total where sizes[i] >= 0 {
            try ctx.checkCancelled()
            let path = filePath(i, renamed: false)
            var st = stat()
            let t0 = MonotonicClock.now()
            let rc = stat(path, &st)
            statHist.record(MonotonicClock.now() &- t0)
            if rc != 0 {
                ctx.issue(.error, .fileSystem, "File vanished: \(POSIXErrorInfo(operation: "stat", path: path))", path: path)
                sizes[i] = -1
            } else if Int(st.st_size) != sizes[i] {
                ctx.issue(.error, .fileSystem, "File size mismatch: expected \(sizes[i]) bytes, found \(st.st_size)", path: path)
            }
            step("Checking metadata", i + 1, 0.3, 0.1)
        }

        // 4. rename into the next directory
        for i in 0..<total where sizes[i] >= 0 {
            try ctx.checkCancelled()
            let from = filePath(i, renamed: false), to = filePath(i, renamed: true)
            let t0 = MonotonicClock.now()
            if rename(from, to) != 0 {
                ctx.issue(.error, .fileSystem, "Rename failed: \(POSIXErrorInfo(operation: "rename", path: from))", path: from)
                sizes[i] = -1
            }
            let dt = MonotonicClock.now() &- t0
            renameHist.record(dt)
            ctx.checkLatency(dt, operation: "Rename", offset: nil, path: from)
            step("Renaming", i + 1, 0.4, 0.15)
        }

        // 5. enumerate
        var expectedPerDir = [Int](repeating: 0, count: dirs)
        for i in 0..<total where sizes[i] >= 0 { expectedPerDir[(i / perDir + 1) % dirs] += 1 }
        for d in 0..<dirs {
            let names = (try? fm.contentsOfDirectory(atPath: dirPath(d))) ?? []
            let renamed = names.filter { $0.hasPrefix("r") }.count
            let leftovers = names.filter { $0.hasSuffix(".tmp") }.count
            if renamed != expectedPerDir[d] || leftovers != 0 {
                ctx.issue(.error, .fileSystem, "Directory listing is inconsistent: expected \(expectedPerDir[d]) renamed files, found \(renamed) (\(leftovers) old names still present)", path: dirPath(d))
            }
        }

        // 6. read back and verify
        var verifiedBytes: UInt64 = 0
        var corruptFiles = 0
        for i in 0..<total where sizes[i] >= 0 {
            try ctx.checkCancelled()
            let path = filePath(i, renamed: true)
            let size = sizes[i]
            content(i, size: size)
            let t0 = MonotonicClock.now()
            let fd = open(path, O_RDONLY)
            if fd < 0 {
                ctx.issue(.error, .fileSystem, "Open failed: \(POSIXErrorInfo(operation: "open", path: path))", path: path)
                continue
            }
            var done = 0
            var readFailed = false
            while done < bufSize {
                let n = read(fd, readBuffer.pointer + done, bufSize - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    readFailed = true
                    break
                }
                if n == 0 { break }
                done += n
            }
            close(fd)
            readHist.record(MonotonicClock.now() &- t0)
            if readFailed {
                ctx.issue(.error, .readError, "Read failed: \(POSIXErrorInfo(operation: "read", path: path))", path: path)
            } else if done != size || memcmp(readBuffer.raw, buffer.raw, size) != 0 {
                corruptFiles += 1
                if corruptFiles <= 25 {
                    ctx.issue(.error, .dataMismatch, "Small file content mismatch (expected \(size) bytes, read \(done))", path: path)
                }
            } else {
                verifiedBytes += UInt64(size)
            }
            step("Verifying files", i + 1, 0.55, 0.25)
        }
        if corruptFiles > 25 {
            ctx.issue(.error, .dataMismatch, "\(corruptFiles) small files in total had wrong content")
        }

        // 7. delete
        for i in 0..<total where sizes[i] >= 0 {
            try ctx.checkCancelled()
            let path = filePath(i, renamed: true)
            let t0 = MonotonicClock.now()
            if unlink(path) != 0 {
                ctx.issue(.error, .fileSystem, "Delete failed: \(POSIXErrorInfo(operation: "unlink", path: path))", path: path)
            }
            deleteHist.record(MonotonicClock.now() &- t0)
            step("Deleting", i + 1, 0.8, 0.15)
        }
        for d in 0..<dirs {
            let remaining = (try? fm.contentsOfDirectory(atPath: dirPath(d))) ?? []
            if !remaining.isEmpty {
                ctx.issue(.error, .fileSystem, "\(remaining.count) deleted files are still listed", path: dirPath(d))
            }
            if rmdir(dirPath(d)) != 0 && remaining.isEmpty {
                ctx.issue(.warning, .fileSystem, "Removing directory failed: \(POSIXErrorInfo(operation: "rmdir", path: dirPath(d)))", path: dirPath(d))
            }
        }

        let elapsed = MonotonicClock.seconds(since: stageStart)
        let slow = ctx.configuration.slowIONanos
        result.bytesWritten = bytesWritten
        result.bytesRead = verifiedBytes
        result.bytesVerified = verifiedBytes
        result.writeLatency = createHist.summary(slowThresholdNanos: slow)
        result.readLatency = readHist.summary(slowThresholdNanos: slow)
        result.syncLatency = syncHist.summary(slowThresholdNanos: slow)
        let opsCount = Double(createHist.count + statHist.count + renameHist.count + readHist.count + deleteHist.count)
        result.metrics = [
            Metric("Files", "\(total) in \(dirs) directories", numeric: Double(total)),
            Metric("Metadata operations / s", String(format: "%.0f", elapsed > 0 ? opsCount / elapsed : 0), numeric: elapsed > 0 ? opsCount / elapsed : 0),
            Metric("Create + write (median)", ByteFormat.latency(createHist.percentile(50))),
            Metric("stat (median)", ByteFormat.latency(statHist.percentile(50))),
            Metric("rename (median)", ByteFormat.latency(renameHist.percentile(50))),
            Metric("read (median)", ByteFormat.latency(readHist.percentile(50))),
            Metric("delete (median)", ByteFormat.latency(deleteHist.percentile(50))),
            Metric("fsync (p99)", ByteFormat.latency(syncHist.percentile(99))),
            Metric("Corrupted files", "\(corruptFiles)", numeric: Double(corruptFiles)),
        ]
    }
}

/// Small deterministic RNG (SplitMix64).
public struct SplitMixRNG: RandomNumberGenerator {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
