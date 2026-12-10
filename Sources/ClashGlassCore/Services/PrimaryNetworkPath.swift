import SystemConfiguration

/// networksetup takes the user-visible service name. The UUID survives a rename.
struct PrimaryNetworkPath: Equatable, Sendable {
    let serviceID: String
    let name: String
    let addresses: [String]
    let routers: [String]

    static func name(for serviceID: String) -> String? {
        let key = "Setup:/Network/Service/\(serviceID)"
        let setup = SCDynamicStoreCopyValue(nil, key as CFString) as? [String: Any]
        return setup?[kSCPropUserDefinedName as String] as? String
    }

    private var ipv4Addresses: [String] {
        addresses.filter { !$0.contains(":") }
    }

    private var ipv4Routers: [String] {
        routers.filter { !$0.contains(":") }
    }

    /// Persistent UDP/QUIC outbounds (such as Hysteria2 with port hopping) keep sockets
    /// bound across Wi-Fi/hotspot IP changes and sleep/wake. Ignore benign IPv6 privacy
    /// address rotations when IPv4 address, IPv4 router, and service identity stay unchanged.
    static func requiresCoreSessionReset(
        from previous: Self?,
        to current: Self?,
        afterWake: Bool
    ) -> Bool {
        guard let current else { return false }
        if afterWake { return true }
        guard let previous else { return true }
        if previous.serviceID != current.serviceID { return true }
        let previousIPv4 = previous.ipv4Addresses
        let currentIPv4 = current.ipv4Addresses
        let previousIPv4Routers = previous.ipv4Routers
        let currentIPv4Routers = current.ipv4Routers
        if !previousIPv4.isEmpty || !currentIPv4.isEmpty
            || !previousIPv4Routers.isEmpty || !currentIPv4Routers.isEmpty {
            return previousIPv4 != currentIPv4 || previousIPv4Routers != currentIPv4Routers
        }
        return previous.addresses != current.addresses || previous.routers != current.routers
    }

    static func current() -> Self? {
        let families = ["IPv4", "IPv6"]
        let globals = families.compactMap { family in
            SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString) as? [String: Any]
        }
        for global in globals {
            guard let id = global["PrimaryService"] as? String, let name = name(for: id) else { continue }
            let states = families.compactMap { family in
                SCDynamicStoreCopyValue(nil, "State:/Network/Service/\(id)/\(family)" as CFString) as? [String: Any]
            }
            return Self(serviceID: id, name: name,
                        addresses: states.flatMap { $0["Addresses"] as? [String] ?? [] }.sorted(),
                        routers: states.compactMap { $0["Router"] as? String })
        }
        return nil
    }
}
