import Foundation
import Testing
@testable import ClashGlassCore

@Suite
struct ConnectionApplicationTests {
    @Test func snapshotsGroupHelpersAndKeepToolsAndUnknownConnections() throws {
        func item(_ id: String, _ metadata: [String: String], _ upload: Int, _ download: Int) -> [String: Any] {
            ["id": id, "metadata": metadata, "upload": upload, "download": download,
             "rule": "DomainSuffix", "chains": ["DIRECT"]]
        }
        let appPath = "/Applications/Example.app"
        let rows = [
            item("parent", ["host": "site.test", "processPath": appPath + "/Contents/MacOS/Example"], 1_499, 101),
            item("child", ["host": "cdn.test", "process": "Helper",
                           "processPath": appPath + "/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"], 1_499, 2_999),
            item("tool", ["processPath": "/usr/bin/curl"], 5_000, 0),
            item("unknown", ["host": "", "destinationIP": "192.0.2.1", "process": " "], 9, 0),
        ]
        let snapshot = try JSONSerialization.data(withJSONObject: ["connections": rows, "uploadTotal": 999_999])
        let entries = try MihomoAPIDecoder.connections(from: snapshot)
        let groups = ApplicationConnectionGroup.groups(for: entries, language: .english)
        #expect(groups.map(\.id) == [.bundle(appPath), .executable("/usr/bin/curl"), .unknown])
        #expect(groups[0].traffic == .init(uploadBytes: 2_998, downloadBytes: 3_100))
        #expect(groups[0].connections.map(\.remoteID) == ["parent", "child"])
        #expect(groups[2].connections.first?.host == "192.0.2.1")

        let filtered = entries.filter { $0.matches("CDN", language: .english) }
        #expect(ApplicationConnectionGroup.groups(for: filtered, language: .english).first?.traffic.downloadBytes == 2_999)
        #expect(entries.filter { $0.matches("example", language: .english) }.count == 2)
        #expect(entries.filter { $0.matches("domainsuffix", language: .english) }.count == 4)
        #expect(entries.filter { $0.matches("direct", language: .english) }.count == 4)
        #expect(entries.filter { $0.matches("absent", language: .english) }.isEmpty)
        #expect(ApplicationConnectionGroup.groups(for: [entries[1]], language: .english)[0].traffic.uploadBytes == 1_499)
    }

    @Test func applicationIdentityUsesTheOwningPathWhenAvailable() {
        let one = ConnectionApplication(process: "Editor", path: "/Applications/Editor.app/Contents/MacOS/Editor")
        let two = ConnectionApplication(process: "Editor", path: "/test/Editor.app/Contents/MacOS/Editor")
        #expect(one != two)
        #expect(one.title(language: .english) == two.title(language: .english))
        #expect(ConnectionApplication(process: "curl", path: "") == .named("curl"))
        #expect(ConnectionApplication(process: "/usr/bin/curl", path: nil) == .executable("/usr/bin/curl"))
        #expect(ConnectionApplication(process: nil, path: nil) == .unknown)
        #expect(ConnectionApplication(process: "example", path: "/cache/not.app/bin/example") == .executable("/cache/not.app/bin/example"))
    }

    @Test func localLookupRequiresBothEndpointsInClientOrderAndOneOwner() throws {
        func query(_ type: String = "HTTP", network: String = "tcp") throws -> ConnectionOwnerQuery? {
            let json = #"{"connections":[{"id":"a","upload":0,"download":0,"chains":[],"metadata":{"network":"\#(network)","type":"\#(type)","sourceIP":"::1","sourcePort":"50123","inboundIP":"::1","inboundPort":"7890","destinationIP":"2001:db8::1","destinationPort":"443"}}]}"#
            return try MihomoAPIDecoder.connections(from: Data(json.utf8)).first?.ownerQuery
        }
        let key = try #require(try query())
        #expect(key.endpoints == "[::1]:50123->[::1]:7890")
        #expect(try query("Tun")?.endpoints == "[::1]:50123->[2001:db8::1]:443")
        #expect(try query(network: "udp") == nil)
        #expect(try query("Inner") == nil)
        func lookup(_ fields: [String]) -> ConnectionApplication? {
            let data = Data(fields.joined(separator: "\0").utf8)
            return LocalConnectionAttribution.owners(in: data, queries: [key]) { pid in
                pid == 12 ? "/Applications/Browser.app/Contents/MacOS/Browser" : "/usr/bin/curl"
            }[key]
        }
        let wrong = ["p7", "cserver", "n[::1]:7890->[::1]:50123", "n[::1]:50123->[::1]:8080"]
        let browser = ["\np12", "cBrowser", "f8", "n" + key.endpoints]
        #expect(lookup(wrong) == nil)
        #expect(lookup(wrong + browser) == .bundle("/Applications/Browser.app"))
        #expect(lookup(browser + ["\np8", "ccurl", "n" + key.endpoints]) == nil)
    }

    @Test func connectionGroupingHasLabelsForAllLanguages() {
        for language in AppLanguage.selectableCases where language != .system {
            for key in [AppString.allConnections, .connectionsByApp, .unknownApplication, .applicationNotReported,
                        .noMatchingConnections, .activeConnectionTrafficHint] {
                #expect(AppLocalization.hasTranslation(key, language: language))
            }
        }
    }
}
