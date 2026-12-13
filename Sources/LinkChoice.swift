import Foundation

extension LinkMode {
    var label: String {
        switch self {
        case .automatic: return "自动选择"
        case .thunderbolt: return "雷雳直连"
        case .usb: return "USB-C 直连"
        case .wifi: return "Wi-Fi"
        case .localNetwork: return "局域网"
        }
    }
    var preferenceRank: Int { Self.priority.firstIndex(of: self) ?? Self.priority.count }
}

extension NearbyReceiver {
    func routes(in choices: [NearbyReceiver]) -> [NearbyReceiver] {
        guard let wiredID else { return choices.filter { $0 == self } }
        return choices.filter { $0.wiredID == wiredID }.sorted { $0.mode.preferenceRank < $1.mode.preferenceRank }
    }

    func preferred(in choices: [NearbyReceiver], policy: LinkMode, excluding: Set<LinkMode> = []) -> NearbyReceiver? {
        routes(in: choices).first { !excluding.contains($0.mode) && (policy == .automatic || policy == $0.mode) }
    }
}

// A Bonjour refresh is not a new insertion. Re-arm only after the local
// cable interface goes away, even if the receiver restarts or changes ports.
struct CableOffers {
    private var shown: [UUID: LinkMode] = [:]

    mutating func update(active: Set<LinkMode>, candidates: [NearbyReceiver],
                         trusted: Set<UUID>, busy: Bool) -> NearbyReceiver? {
        shown = shown.filter { active.contains($0.value) }
        let cables = candidates.filter { candidate in
            guard candidate.mode.isCable, active.contains(candidate.mode),
                  let id = candidate.wiredID, trusted.contains(id) else { return false }
            return shown[id] == nil
        }
        if busy {
            for cable in cables { if let id = cable.wiredID { shown[id] = cable.mode } }
            return nil
        }
        guard Set(cables.compactMap(\.wiredID)).count == 1,
              let best = cables.min(by: { $0.mode.preferenceRank < $1.mode.preferenceRank }),
              let id = best.wiredID else { return nil }
        shown[id] = best.mode
        return best
    }
}
