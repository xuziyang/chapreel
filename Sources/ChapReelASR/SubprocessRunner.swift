import Foundation

/// Thread-safe subprocess cancellation box that serializes launch vs cancel under one lock.
final class CancelableProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func start(_ process: Process) throws -> Bool {
        try lock.withLock {
            guard !cancelled else { return false }
            self.process = process; try process.run(); return true
        }
    }

    func cancel() {
        let running: Process? = lock.withLock { cancelled = true; return process }
        if let running, running.isRunning { running.terminate() }
    }

    var isCancelled: Bool { lock.withLock { cancelled } }
}

/// Bounded ring-tail line accumulator with O(1) cursor advance (avoids O(K^2) shifts).
final class BoundedLineLogBuffer: @unchecked Sendable {
    private let lock = NSLock(), maxTailBytes: Int
    private var tailData = Data(), lineBuffer = Data(), lineCursor = 0

    init(maxTailBytes: Int = 32_768) { self.maxTailBytes = maxTailBytes }

    func append(_ chunk: Data, splitOnCarriageReturn: Bool = false, onLine: ((String) -> Void)? = nil) {
        let extracted: [String] = lock.withLock {
            tailData.append(chunk)
            if tailData.count > maxTailBytes {
                tailData.removeFirst(tailData.count - maxTailBytes)
                while let first = tailData.first, (first & 0xC0) == 0x80 { tailData.removeFirst() }
            }
            guard onLine != nil else { return [] }
            lineBuffer.append(chunk)
            var out: [String] = []
            for scan in lineCursor..<lineBuffer.count {
                let b = lineBuffer[scan]
                if b == 0x0A || (splitOnCarriageReturn && b == 0x0D) {
                    if scan > lineCursor,
                       let line = String(data: lineBuffer[lineCursor..<scan], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !line.isEmpty { out.append(line) }
                    lineCursor = scan + 1
                }
            }
            if lineCursor > 4096 { lineBuffer.removeFirst(lineCursor); lineCursor = 0 }
            return out
        }
        if let onLine { extracted.forEach(onLine) }
    }

    func tailText(maxLength: Int = 600) -> String {
        lock.withLock {
            let full = String(decoding: tailData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return full.count <= maxLength ? full : String(full.suffix(maxLength))
        }
    }
}

enum SubprocessRunner {
    static func run(
        executablePath: String, arguments: [String], splitOnCarriageReturn: Bool = false,
        onStdoutLine: (@Sendable (String) -> Void)? = nil, onStderrLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> (exitCode: Int32, cancelled: Bool, stdoutTail: String, stderrTail: String) {
        let box = CancelableProcessBox(), stdoutBuf = BoundedLineLogBuffer(), stderrBuf = BoundedLineLogBuffer()
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || box.isCancelled { continuation.resume(throwing: CancellationError()); return }
                let process = Process(); process.executableURL = URL(fileURLWithPath: executablePath); process.arguments = arguments
                let outPipe = Pipe(), errPipe = Pipe(); process.standardOutput = outPipe; process.standardError = errPipe
                let ioGroup = DispatchGroup()
                func bind(_ pipe: Pipe, buffer: BoundedLineLogBuffer, callback: (@Sendable (String) -> Void)?) {
                    ioGroup.enter()
                    pipe.fileHandleForReading.readabilityHandler = { h in
                        let chunk = h.availableData
                        if chunk.isEmpty { h.readabilityHandler = nil; ioGroup.leave(); return }
                        buffer.append(chunk, splitOnCarriageReturn: splitOnCarriageReturn, onLine: callback)
                    }
                }
                bind(outPipe, buffer: stdoutBuf, callback: onStdoutLine); bind(errPipe, buffer: stderrBuf, callback: onStderrLine)
                process.terminationHandler = { p in ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) { continuation.resume(returning: p.terminationStatus) } }
                do {
                    guard try box.start(process) else {
                        outPipe.fileHandleForReading.readabilityHandler = nil; errPipe.fileHandleForReading.readabilityHandler = nil
                        continuation.resume(throwing: CancellationError()); return
                    }
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil; errPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: { box.cancel() }
        return (status, box.isCancelled || Task.isCancelled, stdoutBuf.tailText(), stderrBuf.tailText())
    }
}
