import Foundation

// Entry point. One-shot command-line modes are answered here, before AppKit
// or SwiftUI start: the recovery agent's backstop mode execs the verified
// script (see BackstopCommand), backstop.sh borrows the app's kernel-level
// identity check (see ResumeFrozenCommand), which ends itself when its
// lifetime is up, and scripts drive the running app's session (see
// SessionCommandLine). Anything else starts the menu bar app.
if let status = BackstopCommand.run(Array(CommandLine.arguments.dropFirst())) {
    exit(status)
}

if let output = ResumeFrozenCommand.run(Array(CommandLine.arguments.dropFirst()), endAfter: ResumeFrozenCommand.endProcess) {
    for line in output.lines { print(line) }
    exit(output.status)
}
if let output = SessionCommandLine.run(Array(CommandLine.arguments.dropFirst())) {
    for line in output.lines { print(line) }
    exit(output.status)
}
// The one-shot recovery modes above must still work during maintenance.
do {
    let lease = try ApplicationLifetime.acquire(in: Paths.fromEnvironment().appSupport)
    defer { close(lease) }
    InsomniaApp.main()
} catch RecoveryLockError.busy {
    FileHandle.standardError.write(Data("Insomnia is already running or maintenance is in progress. Try again later.\n".utf8))
    exit(75)
} catch {
    FileHandle.standardError.write(Data("Cannot secure exclusive access to Insomnia’s support directory. Check its permissions.\n".utf8))
    exit(73)
}
