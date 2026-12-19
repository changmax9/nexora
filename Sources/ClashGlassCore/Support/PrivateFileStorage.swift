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
        let directory = url.deletingLastPathComponent()
        try ensurePrivateDirectory(at: directory)
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        var renamed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            if !renamed { _ = Darwin.unlink(tempURL.path) }
        }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)
        }
        try data.withUnsafeBytes { raw in
            guard let baseAddress = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let count = Darwin.write(fd, baseAddress.advanced(by: written), raw.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += count
            }
        }
        if Darwin.fcntl(fd, F_BARRIERFSYNC) != 0 {
            _ = Darwin.fsync(fd)
        }
        guard Darwin.close(fd) == 0 else {
            closed = true
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        closed = true
        guard Darwin.rename(tempURL.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        renamed = true
    }

    static func writePrivateString(_ string: String, to url: URL) throws {
        try writePrivateData(Data(string.utf8), to: url)
    }

    static func restrictPermissions(ofFileAt url: URL) {
        _ = Darwin.chmod(url.path, 0o600)
    }
}
