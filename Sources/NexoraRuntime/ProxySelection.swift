import Foundation

package enum ProxyGroupKind: String, Codable, Sendable {
    case selector
    case urlTest
    case fallback
    case loadBalance
    case unknown

    package init(mihomoType: String?) {
        switch mihomoType?.lowercased() {
        case "selector":
            self = .selector
        case "urltest", "url-test":
            self = .urlTest
        case "fallback":
            self = .fallback
        case "loadbalance", "load-balance":
            self = .loadBalance
        default:
            self = .unknown
        }
    }

    package var isAutomatic: Bool {
        switch self {
        case .urlTest, .fallback, .loadBalance:
            true
        case .selector, .unknown:
            false
        }
    }
}

package struct ProxyNode: Identifiable, Equatable, Sendable {
    package var id: String { name }
    package let name: String
    package let region: String
    package var latency: Int?
    package var latencyMeasuredAt: Date? = nil
    package var isSelected: Bool
    package var isGroup: Bool = false
    package var providerName: String? = nil

    package init(name: String, region: String, latency: Int? = nil, latencyMeasuredAt: Date? = nil,
                 isSelected: Bool, isGroup: Bool = false, providerName: String? = nil) {
        self.name = name
        self.region = region
        self.latency = latency
        self.latencyMeasuredAt = latencyMeasuredAt
        self.isSelected = isSelected
        self.isGroup = isGroup
        self.providerName = providerName
    }
}

package struct ProxyGroup: Identifiable, Sendable {
    package var id: String { name }
    package let name: String
    package let policy: String
    package var kind: ProxyGroupKind = .unknown
    package var testURL: String? = nil
    package var nodes: [ProxyNode]

    package init(name: String, policy: String, kind: ProxyGroupKind = .unknown,
                 testURL: String? = nil, nodes: [ProxyNode]) {
        self.name = name
        self.policy = policy
        self.kind = kind
        self.testURL = testURL
        self.nodes = nodes
    }
}

package enum ProxySelectionResolver {
    package static func selectedLeafNodeName(
        selectedGroupName: String,
        groups: [ProxyGroup]
    ) -> String? {
        var currentGroupName = selectedGroupName
        var visitedGroupNames = Set<String>()

        while visitedGroupNames.insert(currentGroupName).inserted {
            guard let group = groups.first(where: { $0.name == currentGroupName }),
                  let selectedNode = group.nodes.first(where: \.isSelected) else {
                return nil
            }
            guard selectedNode.isGroup else {
                return selectedNode.name
            }
            currentGroupName = selectedNode.name
        }

        return nil
    }

    package static func targetGroups(
        selectedGroupName: String,
        nodeName: String,
        groups: [ProxyGroup]
    ) -> [String] {
        guard let selectedGroup = groups.first(where: { $0.name == selectedGroupName }) else {
            return []
        }
        if selectedGroup.kind.isAutomatic {
            return preferredParentSelector(
                selectedGroupName: selectedGroupName,
                nodeName: nodeName,
                groups: groups
            ).map { [$0] } ?? []
        }
        guard selectedGroup.kind == .selector || selectedGroup.kind == .unknown else {
            return []
        }
        guard selectedGroup.name == "GLOBAL" else {
            return [selectedGroup.name]
        }
        let preferred = groups
            .filter { candidate in
                candidate.name != "GLOBAL"
                    && candidate.kind == .selector
                    && candidate.nodes.contains(where: { $0.name == nodeName })
            }
            .min { lhs, rhs in
                lhs.nodes.count < rhs.nodes.count
            }?
            .name
        return [selectedGroup.name, preferred].compactMap { $0 }
    }

    package static func targetGroup(
        selectedGroupName: String,
        nodeName: String,
        groups: [ProxyGroup]
    ) -> String? {
        targetGroups(
            selectedGroupName: selectedGroupName,
            nodeName: nodeName,
            groups: groups
        ).last
    }

    private static func preferredParentSelector(
        selectedGroupName: String,
        nodeName: String,
        groups: [ProxyGroup]
    ) -> String? {
        groups
            .filter { candidate in
                candidate.kind == .selector
                    && candidate.nodes.contains(where: { $0.name == selectedGroupName })
                    && candidate.nodes.contains(where: { $0.name == nodeName })
            }
            .min { lhs, rhs in
                if lhs.nodes.count == rhs.nodes.count {
                    return lhs.name != "GLOBAL" && rhs.name == "GLOBAL"
                }
                return lhs.nodes.count < rhs.nodes.count
            }?
            .name
    }
}
