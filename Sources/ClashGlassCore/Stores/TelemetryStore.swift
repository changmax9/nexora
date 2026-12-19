import Foundation
import Observation

@Observable @MainActor
final class TelemetryStore {
    @ObservationIgnored var connectionRequest = 0
    @ObservationIgnored var proxyRequest = 0
    var connectionsError: String?
    var trafficError: String?
    var proxyError: String?
    var configError: String?
    var error: String? { connectionsError ?? trafficError ?? proxyError ?? configError }
    private var latestUploadBytesPerSecond = 0
    private var latestDownloadBytesPerSecond = 0
    var uploadSpeedText = "0B/s"
    var downloadSpeedText = "0B/s"
    var uploadTotalText = "0"
    var downloadTotalText = "0"
    var uploadTrafficUnit = "B"
    var downloadTrafficUnit = "B"
    var trafficUsageTotals = TrafficUsageTotals.zero
    var speedSamples: [Double] = Array(repeating: 0, count: 28)
    private(set) var connectionRevision = 0
    var connections: [ConnectionEntry] = [] {
        didSet { connectionRevision &+= 1 }
    }

    func clearErrors() {
        if connectionsError != nil { connectionsError = nil }
        if trafficError != nil { trafficError = nil }
        if proxyError != nil { proxyError = nil }
        if configError != nil { configError = nil }
    }

    func reset() {
        connectionRequest &+= 1
        proxyRequest &+= 1
        clearErrors()
        connections = []
        trafficUsageTotals = .zero
        uploadTotalText = "0"
        downloadTotalText = "0"
        uploadTrafficUnit = "B"
        downloadTrafficUnit = "B"
        latestUploadBytesPerSecond = 0
        latestDownloadBytesPerSecond = 0
        uploadSpeedText = "0B/s"
        downloadSpeedText = "0B/s"
        speedSamples = Array(repeating: 0, count: 28)
    }

    nonisolated static func decodeConnections(_ data: Data) async throws -> ConnectionsSnapshot {
        try Task.checkCancellation()
        return try MihomoAPIDecoder.connectionsSnapshot(from: data)
    }

    func apply(_ snapshot: ConnectionsSnapshot) {
        if connections != snapshot.entries {
            connections = snapshot.entries
        }
        let nextTotals = TrafficUsageTotals(
            uploadBytes: snapshot.uploadTotal,
            downloadBytes: snapshot.downloadTotal
        )
        if trafficUsageTotals != nextTotals {
            trafficUsageTotals = nextTotals
        }
        let upload = Self.trafficAmount(trafficUsageTotals.uploadBytes)
        let download = Self.trafficAmount(trafficUsageTotals.downloadBytes)
        if uploadTotalText != upload.value { uploadTotalText = upload.value }
        if uploadTrafficUnit != upload.unit { uploadTrafficUnit = upload.unit }
        if downloadTotalText != download.value { downloadTotalText = download.value }
        if downloadTrafficUnit != download.unit { downloadTrafficUnit = download.unit }
        if connectionsError != nil { connectionsError = nil }
    }

    func applyTrafficResponse(_ data: Data, appendSample: Bool) {
        do {
            let snapshot = try MihomoAPIDecoder.traffic(from: data)
            latestUploadBytesPerSecond = snapshot.up
            latestDownloadBytesPerSecond = snapshot.down
            let nextUploadSpeedText = Self.speedText(snapshot.up)
            if uploadSpeedText != nextUploadSpeedText { uploadSpeedText = nextUploadSpeedText }
            let nextDownloadSpeedText = Self.speedText(snapshot.down)
            if downloadSpeedText != nextDownloadSpeedText { downloadSpeedText = nextDownloadSpeedText }
            if appendSample {
                appendSpeedSample(up: snapshot.up, down: snapshot.down)
            }
            if trafficError != nil { trafficError = nil }
        } catch {
            let message = error.localizedDescription
            if trafficError != message { trafficError = message }
        }
    }

    static func speedText(_ bytesPerSecond: Int) -> String {
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1fMB/s", Double(bytesPerSecond) / 1_000_000)
        }
        if bytesPerSecond >= 1_000 {
            return String(format: "%.1fKB/s", Double(bytesPerSecond) / 1_000)
        }
        return "\(bytesPerSecond)B/s"
    }

    static func trafficAmount(_ bytes: Int) -> (value: String, unit: String) {
        let value = Double(bytes)
        if value >= 1_000_000_000 {
            return (String(format: "%.1f", value / 1_000_000_000), "GB")
        }
        if value >= 1_000_000 {
            return (String(format: "%.1f", value / 1_000_000), "MB")
        }
        if value >= 1_000 {
            return (String(format: "%.1f", value / 1_000), "KB")
        }
        return ("\(bytes)", "B")
    }

    private func appendSpeedSample(up: Int, down: Int) {
        let sample = min(1.0, Double(max(up, down)) / 1_000_000)
        if sample == 0, speedSamples.count == 28, speedSamples.allSatisfy({ $0 == 0 }) {
            return
        }
        speedSamples.append(sample)
        if speedSamples.count > 28 {
            speedSamples.removeFirst(speedSamples.count - 28)
        }
    }

    func advanceSpeedGraph() {
        appendSpeedSample(
            up: latestUploadBytesPerSecond,
            down: latestDownloadBytesPerSecond
        )
    }

}
