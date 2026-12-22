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

    /// The answer to `request`, and its ETag.
    static func data(
        for request: URLRequest, using session: URLSession
    ) async throws(ExternalModuleInstaller.Failure) -> (body: Data, tag: String?) {
        let body: Data
        let response: URLResponse
        do {
            (body, response) = try await session.data(for: request)
        } catch {
            throw failure(error)
        }
        try check(response)
        return (body, (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"))
    }

    private static func check(_ response: URLResponse) throws(ExternalModuleInstaller.Failure) {
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) { throw .httpStatus(status) }
    }

    private static func failure(_ error: any Error) -> ExternalModuleInstaller.Failure {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .cancelled }
        return .network(error.localizedDescription)
    }
}
