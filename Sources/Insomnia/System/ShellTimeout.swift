import Foundation

enum ShellTimeoutError: Error, LocalizedError {
    case timedOut(exe: String, seconds: TimeInterval)
    case outputTooLarge

    var errorDescription: String? {
        switch self {
        case .outputTooLarge: return "Command output exceeded the size limit"
        case let .timedOut(exe, seconds):
            return "\(exe) did not finish within \(Int(seconds)) s"
        }
    }
}

extension Shell {
    static let maxOutputBytes = 1 << 20

    /// One deadline covers both pipes and the direct child. A descendant
    /// can inherit either pipe and hold it open after the child exits.
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval) async throws -> ShellResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: exe)
                process.arguments = args
                process.standardInput = FileHandle.nullDevice
                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err
                let childExit = ProcessExit(process)
                let deadline = DispatchTime.now() + timeout
                let expired = ShellTimeoutError.timedOut(exe: exe, seconds: timeout)
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ShellError.launchFailed(exe: exe, underlying: error.localizedDescription))
                    return
                }

                let handles = [out.fileHandleForReading, err.fileHandleForReading]
                defer { for handle in handles { try? handle.close() } }
                do {
                    let data = try drain(handles, until: deadline, expired: expired)
                    guard childExit.wait(until: deadline) else { throw expired }
                    continuation.resume(returning: ShellResult(
                        status: process.terminationStatus,
                        stdout: String(decoding: data[0], as: UTF8.self),
                        stderr: String(decoding: data[1], as: UTF8.self)
                    ))
                } catch {
                    if process.isRunning {
                        process.terminate()
                        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        }
                    }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Read at most one chunk per ready pipe per pass so a noisy writer
    /// cannot starve the other stream or keep us from checking the clock.
    static func drain(_ handles: [FileHandle], until deadline: DispatchTime,
                      expired: ShellTimeoutError, check: (() throws -> Void)? = nil,
                      onOverflow: (() -> Void)? = nil) throws -> [Data] {
        var fds = handles.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        for pipe in fds {
            let flags = fcntl(pipe.fd, F_GETFL)
            guard flags >= 0, fcntl(pipe.fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        var output = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16384)
        var remaining = maxOutputBytes
        var discarding = false
        while fds.contains(where: { $0.fd >= 0 }) {
            try check?()
            let now = DispatchTime.now()
            guard now < deadline else { throw expired }
            let ms = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            // A cancellable caller may need to interrupt a completely silent pipe.
            let wait = check == nil ? ms + 1 : min(ms + 1, 50)
            let ready = poll(&fds, 2, Int32(clamping: wait))
            if ready < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            for index in fds.indices where fds[index].revents != 0 {
                let n = read(fds[index].fd, &buffer, buffer.count)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 {
                    fds[index].fd = -1
                    continue
                }
                if discarding { continue }
                guard n <= remaining else {
                    guard let onOverflow else { throw ShellTimeoutError.outputTooLarge }
                    // Keep draining without retaining bytes during graceful shutdown.
                    // A privileged child may need to flush output before it can exit.
                    onOverflow()
                    discarding = true
                    continue
                }
                remaining -= n
                output[index].append(contentsOf: buffer.prefix(n))
            }
        }
        return output
    }
}
