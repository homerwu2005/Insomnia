import Foundation

/// Published only after the backstop is armed and sleep has been disabled.
/// Earlier builds published before starting and cannot attest to ownership.
struct Session: Codable, Equatable, Sendable {
    let id: UUID?
    var sleepClaim = false
    var startedAt: Date
    var endsAt: Date

    init(startedAt: Date, endsAt: Date, id: UUID? = nil) {
        self.id = id
        self.startedAt = startedAt
        self.endsAt = endsAt
    }

    // Installed recovery agents require this array and reject malformed entries.
    // Validate old records without retaining history, and keep new files readable.
    static let recoveryFields = Set(CodingKeys.allCases.map(\.stringValue))
    private enum CodingKeys: CodingKey, CaseIterable { case id, sleepClaim, startedAt, endsAt, extensions }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = values.contains(.id) ? try values.decode(UUID.self, forKey: .id) : nil
        if values.contains(.sleepClaim) {
            sleepClaim = try values.decode(Bool.self, forKey: .sleepClaim)
            guard sleepClaim, id != nil else {
                throw DecodingError.dataCorruptedError(forKey: .sleepClaim, in: values, debugDescription: "Invalid sleep claim")
            }
        }
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        endsAt = try values.decode(Date.self, forKey: .endsAt)
        var history = try values.nestedUnkeyedContainer(forKey: .extensions)
        while !history.isAtEnd {
            guard history.currentIndex < 256 else {
                throw DecodingError.dataCorruptedError(in: history, debugDescription: "Too many legacy session extensions")
            }
            _ = try history.decode(TimeInterval.self)
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(id, forKey: .id)
        if sleepClaim { try values.encode(true, forKey: .sleepClaim) }
        try values.encode(startedAt, forKey: .startedAt)
        try values.encode(endsAt, forKey: .endsAt)
        try values.encode([TimeInterval](), forKey: .extensions)
    }

    // Legacy files lack an id. Store encodes dates to whole seconds.
    func matches(_ saved: Session) -> Bool {
        id == saved.id &&
            floor(startedAt.timeIntervalSince1970) == floor(saved.startedAt.timeIntervalSince1970) &&
            floor(endsAt.timeIntervalSince1970) == floor(saved.endsAt.timeIntervalSince1970)
    }

    enum TimeStatus { case live, expired, clockRollback, invalidSpan }

    func isLive(at now: Date) -> Bool { timeStatus(at: now) == .live }

    /// Seconds left until `endsAt`, never negative.
    func remaining(at now: Date) -> TimeInterval {
        SessionMath.remaining(until: endsAt, at: now)
    }

    /// Match the whole-second timestamps encoded by Store and compared by
    /// backstop.sh. The tolerance is relative to the saved start, not the
    /// size of the last clock correction.
    func timeStatus(at now: Date) -> TimeStatus {
        let start = floor(startedAt.timeIntervalSince1970)
        let span = floor(endsAt.timeIntervalSince1970) - start
        guard span > 0, span <= Config.maxDurationMax else { return .invalidSpan }
        if start > floor(now.timeIntervalSince1970) + 300 { return .clockRollback }
        return isExpired(at: now) ? .expired : .live
    }

    func hasValidTimeRange(at now: Date) -> Bool {
        switch timeStatus(at: now) {
        case .live, .expired: true
        case .clockRollback, .invalidSpan: false
        }
    }

    /// True once `now` reaches `endsAt`.
    func isExpired(at now: Date) -> Bool {
        SessionMath.isExpired(endsAt: endsAt, at: now)
    }

    /// Derive the countdown shape from the original session span across relaunches.
    var countdownShape: CountdownShape {
        CountdownShape(initialDuration: endsAt.timeIntervalSince(startedAt))
    }
}
