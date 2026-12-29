import CommonCrypto
import Darwin
import FlowModuleFormat
import Foundation

/// Extracting and checking a `.flowmodule` into `.staging/` (docs/architecture/modules.md#installation).
extension ExternalModuleInstaller {
    /// Extracts `file` to `destination` and checks it, off the main actor: ditto, reading binaries, and checking
    /// signatures take a while. Returns the bundle and the file's SHA-256, which must be `expected` if given.
    @concurrent
    nonisolated static func stage(
        _ file: URL, at destination: URL, sha256 expected: String?
    ) async throws(Failure) -> (ModuleBundle, String) {
        async let hash = Result { () throws(Failure) in try sha256(of: file) }
        // A file other than the one listed is not even extracted; otherwise extracted while hashing, which takes about
        // as long for a large file.
        if let expected, try await hash.get() != expected { throw .checksumMismatch }
        let bundle = Result { () throws(Failure) in try extract(file, to: destination) }
        do {
            let digest = try await hash.get()
            return try (bundle.get(), digest)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private nonisolated static func extract(_ file: URL, to destination: URL) throws(Failure) -> ModuleBundle {
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw .failed(error.localizedDescription)
        }
        do {
            try ModuleArchive.extract(file, to: destination)
            let bundle = try ModuleBundle(at: destination)
            try bundle.validate(for: .flow)
            assessCode(of: bundle)
            return bundle
        } catch {
            throw .invalidModule(error.description)
        }
    }

    /// Asks library validation about each dylib, as dyld does before mapping one, so that the system assesses the new
    /// bundle here, off the main actor: the first `dlopen` waits for that (25 ms, 330 ms with 64 MiB of resources), and
    /// it would run when the module activates. The system keeps the assessment, also once renamed; the answer is not
    /// needed.
    private nonisolated static func assessCode(of bundle: ModuleBundle) {
        for file in bundle.imageFiles() {
            let path = file.path(percentEncoded: false)
            // Not while quarantined, which `install` removes.
            guard getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) < 0 else { continue }
            let descriptor = open(path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            // At 0 also for a universal file, whose arm64 slice dyld names: the system assesses the file either way.
            var check = fchecklv_t(lv_file_start: 0, lv_error_message_size: 0, lv_error_message: nil)
            _ = fcntl(descriptor, F_CHECK_LV, &check)
            close(descriptor)
        }
    }

    /// Lowercase hex, read in chunks.
    private nonisolated static func sha256(of file: URL) throws(Failure) -> String {
        var context = CC_SHA256_CTX()
        CC_SHA256_Init(&context)
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            // Each chunk's Data is autoreleased: without a pool per chunk, the whole file stays in memory.
            while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty {
                chunk.withUnsafeBytes { _ = CC_SHA256_Update(&context, $0.baseAddress, CC_LONG($0.count)) }
            }
        } catch {
            throw .failed(error.localizedDescription)
        }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &context)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Gatekeeper may refuse quarantined code that is not notarized when `dlopen` loads it.
    static func removeQuarantine(under root: URL) {
        var urls = [root]
        if let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in items {
                urls.append(url)
            }
        }
        for url in urls {
            removexattr(url.path(percentEncoded: false), "com.apple.quarantine", XATTR_NOFOLLOW)
        }
    }
}
