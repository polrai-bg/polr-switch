import Foundation

struct LocalToolError: LocalizedError, Equatable, Sendable {
    let toolName: String
    let exitCode: Int32
    let output: String

    var errorDescription: String? {
        let suffix = output.isEmpty
            ? "Check the app signature, folder permissions, and available disk space before retrying."
            : output
        return "\(toolName) failed (exit \(exitCode)): \(suffix)"
    }
}

private final class BoundedPipeBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var data = Data()
    private var truncated = false

    init(maxBytes: Int = 4096) {
        self.maxBytes = maxBytes
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let remaining = maxBytes - data.count
        if remaining > 0 {
            data.append(chunk.prefix(remaining))
        }
        if chunk.count > remaining {
            truncated = true
        }
    }

    func text() -> String {
        lock.lock()
        let copy = data
        let wasTruncated = truncated
        lock.unlock()
        let raw = String(decoding: copy, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        return wasTruncated ? raw + "…" : raw
    }
}

func runLocalTool(_ path: String, _ arguments: [String]) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdoutBuffer = BoundedPipeBuffer(maxBytes: 4096)
        let stderrBuffer = BoundedPipeBuffer(maxBytes: 4096)
        task.standardOutput = stdoutPipe
        task.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stdoutBuffer.append(chunk)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                stderrBuffer.append(chunk)
            }
        }

        task.terminationHandler = { process in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let remainingOut = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
            let remainingErr = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
            stdoutBuffer.append(remainingOut)
            stderrBuffer.append(remainingErr)
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()

            if process.terminationStatus == 0 {
                continuation.resume()
            } else {
                let errText = stderrBuffer.text()
                let outText = stdoutBuffer.text()
                let detail = errText.isEmpty ? outText : errText
                let toolName = URL(fileURLWithPath: path).lastPathComponent
                continuation.resume(throwing: LocalToolError(
                    toolName: toolName,
                    exitCode: process.terminationStatus,
                    output: detail
                ))
            }
        }

        do {
            try task.run()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
        } catch {
            task.terminationHandler = nil
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            continuation.resume(throwing: error)
        }
    }
}
