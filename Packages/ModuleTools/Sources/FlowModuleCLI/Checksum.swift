import CryptoKit
import Foundation

/// SHA-256 of a file, which a release lists beside its `.flowmodule`.
enum Checksum {
    /// Lowercase hex; read in chunks so a large file is not loaded whole.
    static func sha256(of file: URL) throws(ToolError) -> String {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            // Each chunk is autoreleased: without a pool of its own, every one stays until the end.
            while try autoreleasepool(invoking: {
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                hash.update(data: chunk)
                return true
            }) {}
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            throw ToolError("cannot read \(file.path): \(error.localizedDescription)")
        }
    }
}
