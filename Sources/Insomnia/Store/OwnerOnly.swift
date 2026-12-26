import Darwin
import Foundation

/// Everything Insomnia writes under its own two directories is owner-only.
/// Logs record diagnostics and outage times, while
/// the journal, session and config files say what the machine is doing.
/// Files are created 0600 and the directories Insomnia owns 0700. A file or
/// directory that already exists with a looser mode (an older build, a
/// copied tree, a wide umask) is tightened when it is next opened.
/// Tightening only clears bits: it never adds one, so a file its owner made
/// unreadable stays that way. A symlink is left alone, together with
/// whatever it points at: nothing is written through it or replaced by a
/// rename, and its directory is not created through either. So is an access
/// control list: removing entries changes what recovery can read. An allow
/// entry can be what lets the owner read a 0200 journal, and a journal
/// recovery cannot read leaves sleep disabled; a deny entry can be what
/// keeps a session unreadable, which recovery treats as ended. A chmod that
/// fails is reported, not dropped: once per path through `reportOnce` for
/// the journal, config and lock. A failure to secure the active log
/// aborts the append.
/// Files are flushed with fsync(2) before a caller can publish them by
/// rename(2), so a power loss cannot leave a truncated or empty file.
/// backstop.sh does the same for what it creates with `umask 077`, and
/// tightens what an older build left loose.
///
/// The two logs are also capped: past `maxLogBytes` the file is renamed to
/// `<name>.1`, replacing the previous `.1`, and the next line starts a new
/// file. Both the log and its `.1` are tightened on append. The rename runs
/// under flock(2) on the file, with a check that the file held is still the
/// one at the path, so two processes that both find
/// the log oversized cannot rotate it twice and rename the fresh log over
/// the retained copy. A log whose path or directory is a symlink is never
/// opened or rotated, since that would write through or move the link;
/// `.symlinkNotRotated` is thrown once per symlink path, and no line is written.
/// The backstop also attempts rotation and uses a nonblocking open.
enum OwnerOnly {
    static let fileMode: mode_t = 0o600
    static let directoryMode: mode_t = 0o700
    /// 1 MiB. Insomnia writes a few lines a minute at most, so this is weeks
    /// of history, and `.1` doubles it. Not enforced for a symlinked log;
    /// see above.
    static let maxLogBytes: UInt64 = 1 << 20

    /// True when `path` itself is a symlink. Uses lstat(2), so neither the
    /// link nor its target is opened.
    static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// The first symlink among `paths`, or nil when none is one. lstat(2)
    /// only: callers use this to refuse before reading, writing or renaming.
    static func symlinkInPath(_ paths: String...) -> String? {
        paths.first { isSymlink($0) }
    }

    /// Creates `dir` and any missing parents, then makes `dir` itself 0700.
    /// Parents are left alone: only Insomnia's own directory is tightened.
    /// A symlink at `dir` is skipped: creating through it would write into
    /// its target. Throws when the directory cannot be created; returns the
    /// chmod failure, if any, for the caller to report.
    @discardableResult
    static func createDirectory(_ dir: URL) throws -> OwnerOnlyError? {
        guard !isSymlink(dir.path) else { return nil }
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: Int(directoryMode)]
        )
        return tighten(path: dir.path, to: directoryMode)
    }

    /// chmod(2) away every permission bit outside `mode`, when there is one.
    /// No bit is added: 0644 becomes 0600 and 0444 becomes 0400. A symlink
    /// is skipped: its target may be shared with other users or
    /// programs and is not Insomnia's to change. Returns the failure, if
    /// any; the read or write that follows goes ahead either way, and the
    /// caller reports the problem.
    static func tighten(path: String, to mode: mode_t = fileMode) -> OwnerOnlyError? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return nil }
        guard (st.st_mode & 0o777) & ~mode != 0 else { return nil }
        return chmod(path, st.st_mode & 0o777 & mode) == 0 ? nil : .chmod(path: path, errno: errno)
    }

    /// Same, on an open descriptor, so the file checked is the file held.
    /// `path` names it in the error, and a `path` that is a symlink is
    /// skipped as above, since the link may have replaced the file held.
    static func tighten(fd: Int32, path: String, to mode: mode_t = fileMode) -> OwnerOnlyError? {
        var st = stat()
        guard !isSymlink(path) else { return nil }
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & 0o777) & ~mode != 0 else { return nil }
        return fchmod(fd, st.st_mode & 0o777 & mode) == 0 ? nil : .chmod(path: path, errno: errno)
    }

    /// Logs a chmod failure once per path per process. Store.read runs on
    /// every transaction and a file this user cannot chmod stays that way,
    /// so one line says it. Not for the logs' own paths: `appendToLog` runs
    /// under the log lock and throws instead.
    static func reportOnce(_ problem: OwnerOnlyError) {
        guard reported.insert(problem.path) else { return }
        Log.error(problem.localizedDescription)
    }

    private static let reported = PathSet()
    /// Symlink paths reported once per process by `appendToLog`.
    private static let symlinkedLogs = PathSet()

    private final class PathSet: @unchecked Sendable {
        private let lock = NSLock()
        private var paths = Set<String>()

        /// True the first time `path` is seen.
        func insert(_ path: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return paths.insert(path).inserted
        }
    }

    /// The symlink entry that blocks appending to `url`, if any: the log
    /// itself or its directory. lstat(2) only, never following the link.
    private static func symlinkBlockingAppend(at url: URL) -> String? {
        symlinkInPath(url.path, url.deletingLastPathComponent().path)
    }

    /// Reports a symlink once per path and refuses the append without
    /// opening, writing through or replacing the link.
    private static func refuseSymlink(_ path: String) throws {
        guard symlinkedLogs.insert(path) else { return }
        throw OwnerOnlyError.symlinkNotRotated(path: path)
    }

    /// Appends `text` to the log at `url`: the directory is created 0700,
    /// the file 0600 (an existing file is tightened), and so is `<name>.1`
    /// even when no rotation happens. A file already past `maxBytes` is
    /// rotated first so the line lands in a new file.
    /// A symlink at the log or its directory is never followed or replaced:
    /// the first append throws `.symlinkNotRotated`, later ones do nothing,
    /// and the link and its target stay untouched.
    /// Refuse unsafe destinations before writing. Report directory,
    /// rotation or flush errors to the caller after a safe append.
    /// `beforeRotating` runs once the file held is found past the cap and
    /// before its lock is taken; a throw from it ends the append there, with
    /// nothing rotated or written. Tests use it to rotate from outside first.
    static func appendToLog(
        _ text: String,
        at url: URL,
        maxBytes: UInt64 = maxLogBytes,
        beforeRotating: () throws -> Void = {}
    ) throws {
        if let link = symlinkBlockingAppend(at: url) { try refuseSymlink(link); return }
        var problems: [OwnerOnlyError] = []
        if let problem = try createDirectory(url.deletingLastPathComponent()) { problems.append(problem) }
        var fd: Int32
        do {
            fd = try openForAppend(url)
        } catch OwnerOnlyError.open(let path, let code) where code == ELOOP {
            // A symlink appeared between the lstat above and open(2).
            try refuseSymlink(path)
            return
        }
        defer { if fd >= 0 { close(fd) } }
        // Before any rotation, so a legacy 0644 log is 0600 by the time it
        // becomes `.1`. A preexisting `.1` left loose by an older build is
        // tightened here too, without needing a rotation to happen.
        if let problem = tighten(fd: fd, path: url.path) { throw problem }
        let copy = rotated(url).path
        var retained = stat()
        if lstat(copy, &retained) == 0, isLogFile(retained),
           let problem = tighten(path: copy) { problems.append(problem) }
        if size(of: fd) > maxBytes {
            try beforeRotating()
            switch rotateHeld(fd, at: url, maxBytes: maxBytes) {
            case let .keep(problem):
                // The held file is still the log: keep writing to it.
                if let problem { problems.append(problem) }
            case .reopen:
                // Rotated, by this process or another: the path is a fresh file.
                close(fd)
                fd = -1
                do {
                    fd = try openForAppend(url)
                } catch OwnerOnlyError.open(let path, let code) where code == ELOOP {
                    try refuseSymlink(path)
                    return
                }
                if let problem = tighten(fd: fd, path: url.path) { throw problem }
            case let .symlink(problem):
                // The path became a symlink while the old file was held.
                if let problem { throw problem }
                return
            }
        }
        try writeAll(Data(text.utf8), to: fd, path: url.path)
        if let problem = sync(fd: fd, path: url.path) { problems.append(problem) }
        if let first = problems.first { throw first }
    }

    private static func isLogFile(_ entry: stat) -> Bool {
        (entry.st_mode & S_IFMT) == S_IFREG && entry.st_nlink == 1 && entry.st_uid == geteuid()
    }

    private static func openForAppend(_ url: URL) throws -> Int32 {
        var entry = stat()
        if lstat(url.path, &entry) == 0, !isLogFile(entry) {
            throw OwnerOnlyError.open(path: url.path, errno: (entry.st_mode & S_IFMT) == S_IFLNK ? ELOOP : EINVAL)
        }
        // O_NOFOLLOW closes the gap between the lstat in appendToLog and
        // open(2): on a symlink, open fails with ELOOP without touching the
        // target.
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, fileMode)
        guard fd >= 0 else { throw OwnerOnlyError.open(path: url.path, errno: errno) }
        guard fstat(fd, &entry) == 0, isLogFile(entry) else {
            close(fd)
            throw OwnerOnlyError.open(path: url.path, errno: EINVAL)
        }
        return fd
    }

    private static func size(of fd: Int32) -> UInt64 {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return 0 }
        return UInt64(max(0, st.st_size))
    }

    /// `<name>.1` next to the log: insomnia.log.1, handoffs.log.1.
    static func rotated(_ url: URL) -> URL { url.appendingPathExtension("1") }

    /// What `rotateHeld` leaves the appender to do.
    private enum Rotation {
        /// The path names a fresh file, whoever rotated: open it.
        case reopen
        /// The held file is still the log: write to it, and report the
        /// problem, if any.
        case keep(OwnerOnlyError?)
        /// The path itself became a symlink while the old file was held:
        /// do not write at all. The error is thrown once per path.
        case symlink(OwnerOnlyError?)
    }

    /// rename(2) the held file over the previous `.1`, under flock(2) on it.
    /// Two processes can both find the log oversized; the one that locks
    /// first renames, and the other then sees that the path no longer names
    /// the file it holds and leaves the fresh log alone. Both the log and
    /// `.1` are read with lstat(2): a symlink at either is left alone, since
    /// rename would move the link rather than write its target. A rename
    /// keeps the inode and its mode; the backstop may still have a line in
    /// flight to it, which then lands in `.1`.
    private static func rotateHeld(_ fd: Int32, at url: URL, maxBytes: UInt64) -> Rotation {
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return .keep(.rotate(path: url.path, errno: errno)) }
        defer { flock(fd, LOCK_UN) }
        var held = stat()
        var named = stat()
        guard fstat(fd, &held) == 0 else { return .keep(.rotate(path: url.path, errno: errno)) }
        if lstat(url.path, &named) != 0 {
            // Gone from the path: another process rotated it and has not
            // written yet. Nothing to rename.
            return errno == ENOENT ? .reopen : .keep(.rotate(path: url.path, errno: errno))
        }
        if (named.st_mode & S_IFMT) == S_IFLNK {
            return .symlink(symlinkedLogs.insert(url.path) ? .symlinkNotRotated(path: url.path) : nil)
        }
        let copy = rotated(url)
        if isSymlink(copy.path) {
            return .keep(symlinkedLogs.insert(copy.path) ? .symlinkNotRotated(path: copy.path) : nil)
        }
        var retained = stat()
        if lstat(copy.path, &retained) == 0, !isLogFile(retained) {
            return .keep(.rotate(path: url.path, errno: EINVAL))
        }
        guard held.st_ino == named.st_ino, held.st_dev == named.st_dev else { return .reopen }
        guard UInt64(max(0, held.st_size)) > maxBytes else { return .keep(nil) }
        guard rename(url.path, copy.path) == 0 else { return .keep(.rotate(path: url.path, errno: errno)) }
        return .reopen
    }

    /// Creates `url` holding `data`, mode 0600 from the first byte, and
    /// flushes it to disk before returning. Fails when the file exists:
    /// callers pass a fresh temp name and rename it.
    static func createFile(at url: URL, contents data: Data) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, fileMode)
        guard fd >= 0 else { throw OwnerOnlyError.open(path: url.path, errno: errno) }
        defer { close(fd) }
        try writeAll(data, to: fd, path: url.path)
        if let problem = sync(fd: fd, path: url.path) { throw problem }
    }

    /// Flushes writes to stable storage before returning. Returns the
    /// failure, if any, for the caller to report in its own style.
    private static func sync(fd: Int32, path: String) -> OwnerOnlyError? {
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            return .sync(path: path, errno: errno)
        }
        return nil
    }

    private static func writeAll(_ data: Data, to fd: Int32, path: String) throws {
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let n = Darwin.write(fd, base + offset, buf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw OwnerOnlyError.write(path: path, errno: errno)
                }
                offset += n
            }
        }
    }
}

enum OwnerOnlyError: Error, LocalizedError {
    case open(path: String, errno: Int32)
    case write(path: String, errno: Int32)
    case sync(path: String, errno: Int32)
    case chmod(path: String, errno: Int32)
    case rotate(path: String, errno: Int32)
    case symlinkNotRotated(path: String)

    var path: String {
        switch self {
        case let .open(path, _), let .write(path, _), let .sync(path, _), let .chmod(path, _), let .rotate(path, _):
            return path
        case let .symlinkNotRotated(path):
            return path
        }
    }

    var errorDescription: String? {
        switch self {
        case let .open(path, errno): return "could not open \(path): \(String(cString: strerror(errno)))"
        case let .write(path, errno): return "could not write \(path): \(String(cString: strerror(errno)))"
        case let .sync(path, errno): return "could not flush \(path) to disk: \(String(cString: strerror(errno)))"
        case let .chmod(path, errno): return "could not make \(path) owner-only: \(String(cString: strerror(errno)))"
        case let .rotate(path, errno): return "could not rotate \(path) to \(path).1: \(String(cString: strerror(errno)))"
        case let .symlinkNotRotated(path): return "not writing through or replacing \(path): it is a symlink, so its target is left untouched"
        }
    }
}
