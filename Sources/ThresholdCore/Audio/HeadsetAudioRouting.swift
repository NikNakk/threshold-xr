import Foundation

/// Written before changing the default. UIDs survive Core Audio restarts and
/// prevent a recycled AudioObjectID from identifying an unrelated endpoint.
struct HeadsetAudioRoute: Codable, Equatable {
    let previous: String
    let headset: String

    enum Recovery: Equatable {
        case restore
        case deferUntilAvailable
        case relinquish
    }

    func recovery(current: String?, available: Set<String>, ownsDisconnect: Bool) -> Recovery {
        let disconnectedWhileOwned = ownsDisconnect && !available.contains(headset)
        guard current == headset || disconnectedWhileOwned else {
            return current == nil ? .deferUntilAvailable : .relinquish
        }
        return available.contains(previous) ? .restore : .deferUntilAvailable
    }
}
