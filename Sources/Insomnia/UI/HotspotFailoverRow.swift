import Foundation
import Observation

/// Whether the keychain holds a password the failover can read for the
/// configured hotspot, as the popover last found it. Read again each time
/// the popover opens, with the same prompt-free peek Settings' recheck of
/// the hotspot password uses, so the row never raises a keychain dialog.
@MainActor
@Observable
final class HotspotPasswordCheck {
    struct Reading: Equatable {
        /// The normalized hotspot name the peek read for.
        let ssid: String
        let saved: Bool
        /// Why the saved password can't be read, as Settings says it.
        let notice: String?
    }

    private(set) var reading: Reading?
    /// Bumped by every refresh, so an older answer does not overwrite a newer one.
    @ObservationIgnored private var request = 0

    init() {}

    /// The last reading, if it is about `ssid`, the hotspot configured now.
    func reading(for ssid: String) -> Reading? {
        guard let reading, reading.ssid == HotspotSSID.normalized(ssid), !reading.ssid.isEmpty else { return nil }
        return reading
    }

    /// Peeks for `ssid`; nothing to read while no hotspot is set.
    func refresh(ssid: String, peek: () async throws -> String?) async {
        let name = HotspotSSID.normalized(ssid)
        guard !name.isEmpty else { return }
        request += 1
        let mine = request
        let answer = await HotspotPasswordField.loadedPassword(peek)
        guard mine == request else { return }
        reading = Reading(ssid: name, saved: !answer.password.isEmpty, notice: answer.notice)
    }
}
