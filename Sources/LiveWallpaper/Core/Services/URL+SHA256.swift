import CryptoKit
import Foundation

extension URL {
    /// Blocks while it reads the whole file. Call from `BlockingWork.run` or another
    /// background queue.
    func sha256Hex() throws -> String {
        let handle = try FileHandle(forReadingFrom: self)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Each chunk is autoreleased; without a pool per chunk the whole file stays in memory
        // until the queue's own pool drains.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else {
                return false
            }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
