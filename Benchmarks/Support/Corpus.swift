public import Foundation

/// `Corpus/corpus.json` (docs/benchmark.md#scenarios-and-corpus). Items also carry `format`, `license`, and `attribution` for people.
public struct Corpus: Decodable {
    struct Item: Decodable {
        /// Referenced by scenarios, e.g. `.player(corpus:)`.
        var id: String
        /// File under `Corpus/Generated/`, made by `scripts/make-fixtures.sh --bench`; such items need no download.
        var generated: String?
        /// File inside the downloaded archive; omitted when `url` is the video itself.
        var extract: String?
        /// Download source, saved under `Corpus/.cache/` by `scripts/fetch-corpus.sh`.
        var url: String?
        /// SHA-256 of the download itself, checked by `scripts/fetch-corpus.sh`; `url` items need it before use.
        var sha256: String?
    }

    var items: [Item]

    /// `Benchmarks/Corpus`, found from this file so the working directory does not matter.
    static let directory = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Corpus")

    /// Local file of `id`.
    public static func url(for id: String) throws(BenchmarkFailure) -> URL {
        let corpus: Corpus
        do {
            corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: directory.appending(path: "corpus.json")))
        } catch {
            throw BenchmarkFailure("corpus: cannot read corpus.json: \(error)")
        }
        guard let item = corpus.items.first(where: { $0.id == id }) else { throw BenchmarkFailure("corpus: \(id) is not in corpus.json") }
        if item.url != nil, item.sha256 == nil {
            throw BenchmarkFailure("corpus: \(id) has no sha256; record it with scripts/fetch-corpus.sh --print-sha256 \(id)")
        }
        let url = if let generated = item.generated {
            directory.appending(path: "Generated/\(generated)")
        } else {
            directory.appending(path: ".cache/\(item.extract ?? item.url.map { URL(filePath: $0).lastPathComponent } ?? id)")
        }
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            let hint = item.generated != nil ? "run scripts/make-fixtures.sh --bench" : "run scripts/fetch-corpus.sh \(id)"
            throw BenchmarkFailure("corpus: \(id): \(url.path(percentEncoded: false)) is missing; \(hint)")
        }
        // `scripts/fetch-corpus.sh` records the `sha256` it verified; a different one means corpus.json changed since.
        if item.url != nil, let sha256 = item.sha256 {
            let verified = try? String(contentsOf: url.appendingPathExtension("sha256"), encoding: .utf8)
            guard verified?.trimmingCharacters(in: .whitespacesAndNewlines) == sha256 else {
                throw BenchmarkFailure("corpus: \(id): not verified against corpus.json's sha256; run scripts/fetch-corpus.sh \(id)")
            }
        }
        return url
    }
}
