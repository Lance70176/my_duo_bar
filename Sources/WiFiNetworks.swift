import Foundation

/// One network shown in the Wi-Fi submenu.
struct WiFiNetwork: Equatable, Hashable, Sendable {
    var ssid: String
    var rssi: Int
    var secure: Bool
    var known: Bool
    var current: Bool
    var channel: Int?

    /// Same thresholds as the menu bar icon: 3 strong, 2 fair, 1 weak.
    var signalLevel: Int { rssi >= -60 ? 3 : (rssi >= -72 ? 2 : 1) }
    var signalQuality: String {
        switch signalLevel {
        case 3: return L10n.signalStrong
        case 2: return L10n.signalFair
        default: return L10n.signalWeak
        }
    }
}

/// Snapshot of a scan, grouped the way the system Wi-Fi menu groups networks.
struct WiFiScanResult: Equatable, Sendable {
    var powered = false
    /// The scan found networks but macOS withheld every name (no Location permission).
    var namesHidden = false
    /// Saved networks currently in range; the connected one first, then strongest first.
    var known: [WiFiNetwork] = []
    /// Unsaved networks in range, strongest first.
    var other: [WiFiNetwork] = []
}

enum WiFiNetworkList {
    /// A raw scan entry, before grouping. `ssid` is nil when macOS hides it.
    struct Raw: Equatable, Sendable {
        var ssid: String?
        var rssi: Int
        var secure: Bool
        var channel: Int?
    }

    /// Groups raw scan entries.
    /// - Parameters:
    ///   - currentSSID: the associated network's name, when macOS reveals it.
    ///   - currentChannel/currentRSSI: used to recognise the associated network when its name is hidden
    ///     but scan results still carry names. Pass nil when not associated.
    static func build(raw: [Raw], knownSSIDs: Set<String>, powered: Bool,
                      currentSSID: String?, currentChannel: Int?, currentRSSI: Int?) -> WiFiScanResult {
        var result = WiFiScanResult(powered: powered)
        guard powered else { return result }
        let named = raw.filter { !($0.ssid ?? "").isEmpty }
        result.namesHidden = !raw.isEmpty && named.isEmpty

        // Several access points can share one name (mesh, 2.4/5 GHz): keep the strongest.
        var strongest: [String: Raw] = [:]
        for entry in named {
            let ssid = entry.ssid!
            if let existing = strongest[ssid] {
                var merged = entry.rssi > existing.rssi ? entry : existing
                merged.secure = existing.secure || entry.secure
                strongest[ssid] = merged
            } else {
                strongest[ssid] = entry
            }
        }

        var current = currentSSID.flatMap { strongest[$0] != nil ? $0 : nil }
        if current == nil, currentSSID == nil, let channel = currentChannel {
            let candidates = strongest.values.filter { knownSSIDs.contains($0.ssid!) && $0.channel == channel }
            if candidates.count == 1 {
                current = candidates[0].ssid
            } else if let rssi = currentRSSI {
                current = candidates.min { abs($0.rssi - rssi) < abs($1.rssi - rssi) }?.ssid
            }
        }

        let networks = strongest.values.map { entry in
            WiFiNetwork(ssid: entry.ssid!, rssi: entry.rssi, secure: entry.secure,
                        known: knownSSIDs.contains(entry.ssid!) || entry.ssid == current,
                        current: entry.ssid == current, channel: entry.channel)
        }
        let byStrength: (WiFiNetwork, WiFiNetwork) -> Bool = {
            $0.rssi != $1.rssi ? $0.rssi > $1.rssi : $0.ssid.localizedStandardCompare($1.ssid) == .orderedAscending
        }
        result.known = networks.filter(\.known).sorted { lhs, rhs in
            lhs.current != rhs.current ? lhs.current : byStrength(lhs, rhs)
        }
        result.other = networks.filter { !$0.known }.sorted(by: byStrength)
        return result
    }
}

/// The address the internet sees: the router's (or the VPN exit's) public address, which no local
/// interface knows, so it is asked of a plain-text "what is my IP" service.
enum PublicAddress {
    static let services = [URL(string: "https://api.ipify.org")!, URL(string: "https://icanhazip.com")!]

    /// Accepts only a bare IPv4 or IPv6 address, so an error page or captive portal is never shown as an IP.
    static func parse(_ data: Data) -> String? {
        guard data.count <= 64,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        var v4 = in_addr(), v6 = in6_addr()
        return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1 ? text : nil
    }

    /// Tries each service in turn; nil when offline or every service fails.
    static func fetch() async -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.httpAdditionalHeaders = ["User-Agent": "MyDuoBar"]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        for url in services {
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200, let address = parse(data) else { continue }
            return address
        }
        return nil
    }
}

/// The Mac's IPv4 address on the local network, read from the kernel's interface list.
enum LocalAddress {
    /// Prefers `interface` (the Wi-Fi interface), then any other Ethernet-style interface, so a wired Mac
    /// still shows an address. Link-local 169.254.x.x addresses mean no DHCP lease and are skipped.
    static func ipv4(preferring interface: String?) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            found.append((name, String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)))
        }
        return pick(found, preferring: interface)
    }

    static func pick(_ found: [(name: String, address: String)], preferring interface: String?) -> String? {
        let usable = found.filter { !$0.address.hasPrefix("169.254.") }
        return (usable.first { $0.name == interface } ?? usable.first)?.address
    }
}
