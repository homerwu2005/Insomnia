import Darwin
import Foundation

/// Atomic JSON persistence for the three files Insomnia keeps on disk.
/// Writes go to a temp file in the same directory and are flushed with
/// fsync(2) before being renamed into place, then the parent directory is
/// flushed too, so a power loss cannot leave a truncated or missing file.
/// The temp file is created mode 0600, so the published file is owner-only
/// from its first byte; a file written by an older build is tightened when
/// it is read. A symlink at any of these paths is never followed or replaced:
/// reads, writes and removals refuse it and leave the link and its target
/// untouched.
struct Store: Sendable {
    // Keep these aligned with backstop.sh and uninstall.sh.
    static let maxJournalEntries = 256
    static let maxFileBytes = 1 << 20
    let paths: Paths

    init(paths: Paths) {
        self.paths = paths
    }

    // MARK: Generic

    /// Dates are ISO 8601 (`2026-09-02T10:00:00Z`) so backstop.sh can parse
    /// them with `date -j -f`. Every date written parses with `parseDate`.
    static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    /// Dates are read with `parseDate`, not `.iso8601`, which on macOS 26
    /// also takes `2027-02-30`, hour 25, `GMT` and text after the zone, so
    /// backstop.sh and uninstall.sh could not read the same dates.
    static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            guard let date = parseDate(text) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "invalid date format")
            }
            return date
        }
        return d
    }

    /// The one date form session.json may hold, which backstop.sh and
    /// uninstall.sh read the same way (`epoch_of`): `2027-01-15T08:00:00Z`
    /// or the same with an offset such as `+02:00` or `-05:30` in place of
    /// `Z`. Whole seconds, a date and time that exist, years 1970 to 9999,
    /// and offsets up to 23:59. Nil for anything else.
    static func parseDate(_ text: String) -> Date? {
        let b = Array(text.utf8)
        guard b.count == 20 || b.count == 25 else { return nil }
        func at(_ i: Int, _ c: Character) -> Bool { b[i] == c.asciiValue }
        func number(_ r: Range<Int>) -> Int? {
            var n = 0
            for i in r {
                guard (0x30...0x39).contains(b[i]) else { return nil }
                n = n * 10 + Int(b[i] - 0x30)
            }
            return n
        }
        guard at(4, "-"), at(7, "-"), at(10, "T"), at(13, ":"), at(16, ":"),
              let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              (1970...9999).contains(year)
        else { return nil }
        var offset = 0
        if b.count == 20 {
            guard at(19, "Z") else { return nil }
        } else {
            guard at(19, "+") || at(19, "-"), at(22, ":"),
                  let oh = number(20..<22), let om = number(23..<25), oh <= 23, om <= 59
            else { return nil }
            offset = (oh * 3600 + om * 60) * (at(19, "-") ? -1 : 1)
        }
        // Calendar.date(from:) rolls an impossible date or time over (the
        // 30th of February becomes March 2nd), so the result must give back
        // the same fields.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let fields = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let utc = calendar.date(from: fields) else { return nil }
        let back = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: utc)
        guard back.year == year, back.month == month, back.day == day,
              back.hour == hour, back.minute == minute, back.second == second
        else { return nil }
        return utc.addingTimeInterval(TimeInterval(-offset))
    }

    /// Returns nil when the file does not exist. Throws on a symlink, an
    /// unreadable or an undecodable content.
    func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard let data = try readData(from: url) else { return nil }
        let value = try Store.makeDecoder().decode(T.self, from: data)
        if type == Session.self { try RecoveryJSON.checkKeys(data, fields: Session.recoveryFields) }
        if type == RuntimeState.self { try RecoveryJSON.checkKeys(data, fields: RuntimeState.recoveryFields) }
        return value
    }

    private func readData(from url: URL) throws -> Data? {
        try Self.readRegular(url, limit: Self.maxFileBytes)?.data
    }

    /// Read the timestamp from the same descriptor as the content.
    static func readRegular(_ url: URL, limit: Int) throws -> (data: Data, written: Date)? {
        guard let entry = try regularEntry(url) else { return nil }
        guard entry.st_size <= limit else { throw StoreError.tooLarge(file: url.path) }
        var info = stat()
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw StoreError.notRegularFile(file: url.path)
        }
        try checkOwner(info, at: url)
        guard info.st_dev == entry.st_dev, info.st_ino == entry.st_ino else {
            throw StoreError.unsafeFile(file: url.path)
        }
        if let problem = OwnerOnly.tighten(fd: fd, path: url.path) { OwnerOnly.reportOnce(problem) }
        // Bound the actual read too, even if the file grows after lstat.
        var data = Data()
        while let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw StoreError.tooLarge(file: url.path) }
        }
        return (data, modificationDate(info))
    }

    private static func modificationDate(_ info: stat) -> Date {
        let modified = info.st_mtimespec
        return Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
    }

    static func regularFileDate(_ url: URL) throws -> Date? {
        try regularEntry(url).map(modificationDate)
    }

    private static func checkOwner(_ info: stat, at url: URL) throws {
        guard info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw StoreError.unsafeFile(file: url.path)
        }
    }

    @discardableResult
    private func checkEntry(_ url: URL, allowQuarantine: Bool = false) throws -> Bool {
        try Self.regularEntry(url, allowQuarantine: allowQuarantine) != nil
    }

    private static func regularEntry(_ url: URL, allowQuarantine: Bool = false) throws -> stat? {
        let parent = url.deletingLastPathComponent().path
        if OwnerOnly.isSymlink(parent) { throw StoreError.symlink(file: parent) }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw StoreError.notRegularFile(file: url.path)
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: throw StoreError.symlink(file: url.path)
        case S_IFREG: try checkOwner(info, at: url)
        default:
            guard allowQuarantine, info.st_uid == geteuid() else {
                throw StoreError.notRegularFile(file: url.path)
            }
        }
        return info
    }

    static let messageLimit = 4096

    /// A claim arbitrates between readers and the sender taking back a request.
    /// Refuse special files before rename and again before opening or unlinking.
    static func claimMessage(_ file: URL) throws -> (text: String, written: Date)? {
        guard try regularEntry(file) != nil else { return nil }
        let claimed = file.appendingPathExtension("claimed.\(getpid())")
        _ = try regularEntry(claimed)
        guard rename(file.path, claimed.path) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { if (try? regularEntry(claimed)) != nil { unlink(claimed.path) } }
        guard let message = try readRegular(claimed, limit: messageLimit),
              let text = String(data: message.data, encoding: .utf8) else { return nil }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), message.written)
    }

    /// Atomic, durable write: temp file + fsync(2) + rename(2) + fsync(2) of
    /// the parent directory. The rename is only guaranteed to survive a power
    /// loss once the directory entry is flushed; a failure there is thrown.
    /// A symlink at the destination or in its directory is never followed or
    /// replaced: publishing over it would move the link, not write its target.
    func write<T: Encodable>(_ value: T, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if let link = OwnerOnly.symlinkInPath(url.path, dir.path) {
            throw StoreError.symlink(file: link)
        }
        try checkEntry(url)
        let data = try Store.makeEncoder().encode(value)
        guard data.count <= Self.maxFileBytes else { throw StoreError.tooLarge(file: url.path) }
        if let problem = try OwnerOnly.createDirectory(dir) { OwnerOnly.reportOnce(problem) }
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try OwnerOnly.createFile(at: tmp, contents: data)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        // Check again right before publishing: rename would replace the link
        // itself, so a symlink that appeared meanwhile must stop the write.
        if let link = OwnerOnly.symlinkInPath(url.path, dir.path) {
            try? FileManager.default.removeItem(at: tmp)
            throw StoreError.symlink(file: link)
        }
        do { try checkEntry(url) } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        if rename(tmp.path, url.path) != 0 {
            let err = errno
            try? FileManager.default.removeItem(at: tmp)
            throw StoreError.rename(from: tmp.path, to: url.path, errno: err)
        }
        let dirFD = open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { throw StoreError.syncDirectory(path: dir.path, errno: errno) }
        defer { close(dirFD) }
        while fsync(dirFD) != 0 {
            if errno == EINTR { continue }
            throw StoreError.syncDirectory(path: dir.path, errno: errno)
        }
    }

    /// Removes the file; a missing file is not an error. A symlink is refused
    /// so neither the link nor its target is touched.
    func remove(at url: URL) throws {
        let parent = url.deletingLastPathComponent().path
        if OwnerOnly.isSymlink(parent) { throw StoreError.symlink(file: parent) }
        guard try checkEntry(url) else { return }
        if unlink(url.path) != 0 && errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: Typed helpers

    /// All readers use this decision at the recovery boundary. Keep a
    /// rejected clock distinct from a broken record for the GUI timer end.
    enum SessionRecord {
        case missing, live(Session), expired(Session), clockRollback
    }

    func sessionRecord(at now: Date) throws -> SessionRecord {
        guard let saved = try loadSession() else { return .missing }
        guard !sessionRetired else {
            throw StoreError.unreadable(file: paths.sessionFile.path, detail: "session already retired")
        }
        switch saved.timeStatus(at: now) {
        case .live: return .live(saved)
        case .expired: return .expired(saved)
        case .clockRollback: return .clockRollback
        case .invalidSpan: throw invalidSessionTime
        }
    }

    private var invalidSessionTime: StoreError {
        .unreadable(file: paths.sessionFile.path, detail: "invalid session time range")
    }

    /// Ownership checks need the original identity even after retirement.
    func loadSession() throws -> Session? {
        do {
            return try read(Session.self, from: paths.sessionFile)
        } catch let error as DecodingError {
            throw StoreError.unreadable(file: paths.sessionFile.path, detail: Self.brief(error))
        }
    }

    func loadSession(validatingAt now: Date) throws -> Session? {
        switch try sessionRecord(at: now) {
        case .missing: return nil
        case .live(let saved), .expired(let saved): return saved
        case .clockRollback: throw invalidSessionTime
        }
    }

    // Shared with backstop.sh. Only needed when the live name could not
    // be removed. Never open a marker or recursively remove its contents.
    private var retirementPath: String { paths.sessionFile.path + ".retired" }

    var sessionRetired: Bool {
        var info = stat()
        return lstat(retirementPath, &info) == 0
    }

    func markRetainedSessionEnded() {
        guard (try? checkEntry(paths.sessionFile)) == true else { return }
        if mkdir(retirementPath, 0o700) != 0 && errno != EEXIST {
            Log.error("could not persist session retirement")
        }
    }

    private func clearRetirementIfAbsent() throws {
        guard !OwnerOnly.isSymlink(paths.appSupport.path) else { throw StoreError.symlink(file: paths.appSupport.path) }
        var info = stat()
        guard lstat(retirementPath, &info) == 0 else {
            if errno == ENOENT { return }
            throw StoreError.unsafeFile(file: retirementPath)
        }
        guard !sessionEntryExists(), info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              rmdir(retirementPath) == 0 else { throw StoreError.unsafeFile(file: retirementPath) }
    }

    func saveSession(_ s: Session) throws {
        try clearRetirementIfAbsent()
        try write(s, to: paths.sessionFile)
    }

    func deleteSession() throws {
        try remove(at: paths.sessionFile)
        try? clearRetirementIfAbsent()
    }
    /// Whether anything is at session.json, a dangling symlink included.
    /// lstat(2) only: the entry is never opened.
    func sessionEntryExists() -> Bool {
        var st = stat()
        return lstat(paths.sessionFile.path, &st) == 0
    }

    /// Renames an unreadable session.json to a timestamped sibling (see
    /// Paths.unreadableSessionPrefix) and returns the new location. The
    /// bytes are kept for inspection; the next reader sees no session.
    func moveAsideUnreadableSession(now: Date) throws -> URL {
        let moved = try moveAside(paths.sessionFile, prefix: Paths.unreadableSessionPrefix, now: now)
        try? clearRetirementIfAbsent()
        return moved
    }

    /// The same for an unreadable config.json. Defaults can be written in
    /// its place, but the bytes that failed to decode are never discarded.
    func moveAsideUnreadableConfig(now: Date) throws -> URL {
        try moveAside(paths.configFile, prefix: Paths.unreadableConfigPrefix, now: now)
    }

    /// Never overwrites: a taken name gets -1, -2, ..., and the rename
    /// itself fails rather than replace a file that appeared meanwhile.
    private func moveAside(_ file: URL, prefix: String, now: Date) throws -> URL {
        if let link = OwnerOnly.symlinkInPath(paths.appSupport.path, file.path) {
            throw StoreError.symlink(file: link)
        }
        try checkEntry(file, allowQuarantine: file == paths.sessionFile)
        let base = prefix + Self.stamp(now)
        var dest = paths.appSupport.appendingPathComponent(base)
        var n = 0
        while FileManager.default.fileExists(atPath: dest.path) {
            n += 1
            dest = paths.appSupport.appendingPathComponent("\(base)-\(n)")
        }
        try FileManager.default.moveItem(at: file, to: dest)
        return dest
    }

    private static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    /// Non-mutating. A journal that does not decode stays exactly where it
    /// is: it is the only record of what a previous run changed, and moving
    /// or rewriting it would let the next reader (this app, backstop.sh,
    /// uninstall.sh) see no journal and call the machine clean. The error
    /// names the file so a person can fix or move it.
    func loadState() throws -> RuntimeState? {
        do {
            return try read(RuntimeState.self, from: paths.stateFile)
        } catch let error as DecodingError {
            throw StoreError.corrupt(file: paths.stateFile.path, detail: Self.brief(error))
        }
    }
    func saveState(_ s: RuntimeState) throws {
        // Older builds could exceed the limit. Let recovery remove entries
        // and clear the power flags without adding new items to a full list.
        let limit = Self.maxJournalEntries
        if max(s.frozenProcesses.count, s.savedAudioOutputs.count, s.appNapOverrides.count) > limit {
            guard let previous = try loadState(),
                  s.frozenProcesses.count <= max(limit, previous.frozenProcesses.count),
                  s.savedAudioOutputs.count <= max(limit, previous.savedAudioOutputs.count),
                  s.appNapOverrides.count <= max(limit, previous.appNapOverrides.count),
                  !s.sleepDisabledByUs || previous.sleepDisabledByUs else {
                throw StoreError.journalCapacity
            }
        }
        try write(s, to: paths.stateFile)
    }

    func loadConfig() throws -> Config? {
        do {
            return try read(Config.self, from: paths.configFile)
        } catch let error as DecodingError {
            throw StoreError.corruptConfig(file: paths.configFile.path, detail: Self.brief(error))
        }
    }
    func saveConfig(_ c: Config) throws {
        guard c.agentList.allSatisfy(Config.isValidAppIdentifier),
              c.freezeList.allSatisfy(Config.isValidAppIdentifier) else { throw StoreError.invalidAppIdentifier }
        // Legacy lists may shrink, but cannot gain or substitute entries above the cap.
        if c.hasOversizedList {
            func allowed(_ list: [String], previous: [String]) -> Bool {
                if list.count <= Config.maxListCount { return true }
                var counts = Dictionary(previous.map { ($0, 1) }, uniquingKeysWith: +)
                for id in list {
                    guard counts[id, default: 0] > 0 else { return false }
                    counts[id, default: 0] -= 1
                }
                return true
            }
            guard let old = try loadConfig(),
                  allowed(c.agentList, previous: old.agentList),
                  allowed(c.freezeList, previous: old.freezeList) else { throw StoreError.appListCapacity }
        }
        try write(c, to: paths.configFile)
    }

    func preserveLegacyConfig(now: Date) throws {
        guard let data = try readData(from: paths.configFile) else { return }
        let base = "config.json.over-limit-" + Self.stamp(now)
        var name = base
        var n = 0
        while FileManager.default.fileExists(atPath: paths.appSupport.appendingPathComponent(name).path) {
            n += 1
            name = "\(base)-\(n)"
        }
        try OwnerOnly.createFile(at: paths.appSupport.appendingPathComponent(name), contents: data)
    }

    func preservePendingConfig(now: Date) throws {
        if try checkEntry(paths.configFile) { _ = try moveAsideUnreadableConfig(now: now) }
    }

    /// nil when there is none, or it cannot be read: it only names the
    /// command in a message.
    func loadUnfinishedCommand() -> UnfinishedCommandRecord? {
        try? read(UnfinishedCommandRecord.self, from: paths.unfinishedCommandFile)
    }
    func saveUnfinishedCommand(_ r: UnfinishedCommandRecord) throws { try write(r, to: paths.unfinishedCommandFile) }
    func removeUnfinishedCommand() throws { try remove(at: paths.unfinishedCommandFile) }

    /// One line about why decoding failed, fit for a notification.
    private static func brief(_ error: DecodingError) -> String {
        func path(_ c: DecodingError.Context) -> String {
            let p = c.codingPath.map(\.stringValue).joined(separator: ".")
            return p.isEmpty ? "" : "\(p): "
        }
        switch error {
        case let .dataCorrupted(c): return path(c) + "invalid value"
        case let .keyNotFound(k, c): return path(c) + "missing key \(k.stringValue)"
        case let .typeMismatch(t, c): return path(c) + "expected \(t)"
        case let .valueNotFound(t, c): return path(c) + "missing \(t)"
        @unknown default: return "invalid data"
        }
    }
}

enum StoreError: Error, LocalizedError {
    case rename(from: String, to: String, errno: Int32)
    case syncDirectory(path: String, errno: Int32)
    case corrupt(file: String, detail: String)
    case corruptConfig(file: String, detail: String)
    case unreadable(file: String, detail: String)
    case unsafeFile(file: String)
    case notRegularFile(file: String)
    case symlink(file: String)
    case tooLarge(file: String)
    case journalCapacity
    case invalidAppIdentifier
    case appListCapacity

    var errorDescription: String? {
        switch self {
        case let .unsafeFile(file): return "\(file) has an unexpected owner or multiple links"
        case let .rename(from, to, errno):
            return "rename \(from) -> \(to) failed: \(String(cString: strerror(errno)))"
        case let .syncDirectory(path, errno):
            return "could not flush directory \(path) to disk: \(String(cString: strerror(errno)))"
        case let .corrupt(file, detail):
            return "\(file) could not be decoded (\(detail)); it was left in place"
        case let .corruptConfig(file, detail):
            return "\(file) could not be decoded (\(detail))"
        case let .unreadable(file, detail):
            return "\(file) could not be decoded (\(detail))"
        case let .notRegularFile(file):
            return "\(file) is not a regular file; it was not opened"
        case let .tooLarge(file):
            return "\(file) exceeds the \(Store.maxFileBytes)-byte limit"
        case .invalidAppIdentifier:
            return "An app identifier is empty, too long or contains control characters"
        case .appListCapacity:
            return "An app list exceeds the limit of \(Config.maxListCount) entries"
        case .journalCapacity:
            return "Recovery journal exceeds \(Store.maxJournalEntries) entries in one list"
        case let .symlink(file):
            return "\(file) is a symlink; it was neither followed nor replaced"
        }
    }
}
