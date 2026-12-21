import Foundation

/// Downloads and HTTP answers, for `ExternalModuleInstaller`'s requests.
enum ModuleDownload {
    /// Downloads `url` to a temporary file, which the caller removes; `progress` as `DownloadProgressReporter` tells it.
    static func download(
        _ url: URL, using session: URLSession, progress: @escaping @MainActor (Int64, Int64?) -> Void
    ) async throws(ExternalModuleInstaller.Failure) -> URL {
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await session.download(for: URLRequest(url: url), delegate: DownloadProgressReporter(progress))
        } catch {
            throw failure(error)
        }
        do {
            try check(response)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }

    static func check(_ response: URLResponse) throws(ExternalModuleInstaller.Failure) {
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) { throw .httpStatus(status) }
    }

    static func failure(_ error: any Error) -> ExternalModuleInstaller.Failure {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .cancelled }
        return .network(error.localizedDescription)
    }
}
