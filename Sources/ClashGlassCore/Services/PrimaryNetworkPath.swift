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
