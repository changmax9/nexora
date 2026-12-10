import Darwin
import Foundation

enum PrivateFileStorage {
    static func ensurePrivateDirectory(at url: URL) throws {
        let existed = FileManager.default.fileExists(atPath: url.path)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if !existed {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } else if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value,
                  perms & 0o077 != 0 {
            try FileManager.default.setAttributes(
                [.posixPermissions: Int(perms & 0o700)],
                ofItemAtPath: url.path
            )
        }
    }

    static func writePrivateData(_ data: Data, to url: URL) throws {
        try ensurePrivateDirectory(at: url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        restrictPermissions(ofFileAt: url)
    }

    static func writePrivateString(_ string: String, to url: URL) throws {
        try writePrivateData(Data(string.utf8), to: url)
    }

    static func restrictPermissions(ofFileAt url: URL) {
        _ = Darwin.chmod(url.path, 0o600)
    }
}
