import Foundation
import Synchronization
@testable import ClashGlassCore

/// Model networksetup effects so post-write reads observe the requested ports and bypass list.
final class SimulatedProxySettings: Sendable {
    private let original: SystemProxySnapshot
    private let current: Mutex<SystemProxySnapshot>

    init(_ original: SystemProxySnapshot) {
        self.original = original
        current = Mutex(original)
    }

    var snapshot: SystemProxySnapshot { current.withLock { $0 } }

    func apply(_ command: SystemProxyCommand, restored: SystemProxySnapshot? = nil) {
        current.withLock { state in
            if command.continuesAfterFailure {
                state = restored ?? original
                return
            }
            let web = command.steps[0].arguments
            let socks = command.steps[2].arguments
            let domains = command.steps.first { $0.arguments.first == "-setproxybypassdomains" }
            state = .enabled(host: web[2], httpPort: Int(web[3])!, socksPort: Int(socks[3])!,
                             bypassDomains: domains.map { Array($0.arguments.dropFirst(2)) } ?? original.bypassDomains)
        }
    }
}
