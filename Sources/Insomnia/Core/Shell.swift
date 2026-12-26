import Foundation

struct ShellResult: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String

    var succeeded: Bool { status == 0 }
}

enum ShellError: Error, LocalizedError {
    case launchFailed(exe: String, underlying: String)

    var errorDescription: String? {
        switch self {
        case let .launchFailed(exe, underlying):
            return "could not launch \(exe): \(underlying)"
        }
    }
}

/// Namespace for bounded process runners in `System/ShellTimeout.swift` and
/// `System/CancellableCommand.swift`. Never a shell: `exe` is an absolute path
/// and `args` are passed verbatim.
enum Shell {}
