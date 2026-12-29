@testable import FlowEngine
import FlowMedia
import Testing

/// docs/architecture/subtitles.md#track-selection: the track a load plays by the preferred languages, then the default flag.
struct SubtitleLanguageTests {
    static func tracks(_ languages: [String?], default flagged: Int? = nil, titles: [String?] = []) -> [Track] {
        languages.enumerated().map { index, language in
            Track(
                index: index,
                format: .subtitle(SubtitleFormat(codec: .ass)),
                isDefault: index + 1 == flagged,
                language: language,
                title: titles.indices.contains(index) ? titles[index] : nil
            )
        }
    }

    @Test(arguments: [
        // The first preferred language any track is in wins over the default flag.
        ([String](), [nil, "eng"], 1, 1),
        (["ja-JP", "en-US"], ["eng", "jpn"], nil, 2),
        (["en-TW", "zh-Hant-TW"], ["chi", "eng"], 1, 2),
        // ISO 639-2/B and /T, and BCP 47 in the container.
        (["de"], ["eng", "ger"], nil, 2),
        (["de"], ["eng", "deu"], nil, 2),
        (["en-US"], ["jpn", "en_US"], nil, 2),
        (["pt-BR"], ["eng", "pt-BR"], nil, 2),
        // A script the container names must match; one it does not matches either.
        (["zh-Hant-TW"], ["zh-Hans", "zh-Hant"], nil, 2),
        (["zh-Hant-TW"], ["zh-CN", "zh-TW"], nil, 2),
        (["zh-Hans-CN"], ["chi", "zh-Hant"], nil, 1),
        (["zh-Hant-TW"], ["chi", "zh-Hant"], nil, 2),
        (["zh-Hans-CN", "zh-Hant-TW"], ["eng", "zh-Hant"], 1, 2),
        // Among tracks in the language: the default flag, then container order.
        (["en"], ["eng", "eng"], 2, 2),
        (["en"], ["eng", "eng"], nil, 1),
        // No match: the default flag, else off.
        (["fr"], ["eng", "jpn"], 2, 2),
        (["fr"], ["eng", nil], nil, nil),
    ] as [([String], [String?], Int?, Int?)])
    func picks(languages: [String], tracks: [String?], flagged: Int?, expected: Int?) {
        #expect(SubtitleSetup.defaultNumber(in: Self.tracks(tracks, default: flagged), languages: languages) == expected)
    }

    /// A tag without a script or region takes those the title names: libavformat reports Matroska's `zh-Hant` as `chi`.
    @Test(arguments: [
        // CLDR's names in English or the language.
        ("chi", "繁體中文", "zh-Hant"),
        ("zho", "简体中文", "zh-Hans"),
        ("chi", "中文（香港）", "zh-Hant-HK"),
        ("por", "Portuguese (Brazil)", "pt-BR"),
        ("por", "Português (Portugal)", "pt-PT"),
        ("spa", "Español (Latinoamérica)", "es-419"),
        ("srp", "Serbian (Latin)", "sr-Latn"),
        // Tags, and conventions CLDR lacks.
        ("chi", "zh-TW", "zh-Hant-TW"),
        ("fre", "[fr-CA]", "fr-CA"),
        ("chi", "簡體", "zh-Hans"),
        ("chi", "Chinese (Traditional)", "zh-Hant"),
        ("chi", "CHS&ENG", "zh-Hans"),
        ("chi", "[TC]", "zh-Hant"),
        // Neither, two scripts, a tag of another language or not a region, or a tag naming the script already.
        ("chi", "中文", "zh"),
        ("chi", "简繁双语", "zh"),
        ("chi", "TW Fansub", "zh"),
        ("chi", "zh-ENG", "zh"),
        // A region within the language's name.
        ("srp", "Serbian", "sr"),
        ("jpn", "日本語", "ja"),
        ("kor", "한국어", "ko"),
        ("eng", "Traditional", "en"),
        ("zh-Hans", "繁體", "zh-Hans"),
        ("chi", nil, "zh"),
    ] as [(String, String?, String)])
    func languageByTitle(language: String, title: String?, expected: String) {
        let track = Track(index: 0, format: .subtitle(SubtitleFormat(codec: .ass)), language: language, title: title)
        #expect(SubtitleSetup.language(of: track) == expected)
    }

    /// A title naming the script beats one naming none, as a tag naming it does; naming the region too beats another.
    @Test(arguments: [
        (["en-TW", "zh-Hant-TW"], ["chi", "chi", "chi"], ["简体中文", "中文", "繁體中文"], 1, 3),
        (["zh-Hans-CN"], ["chi", "chi", "chi"], ["简体中文", "中文", "繁體中文"], 1, 1),
        (["zh-Hant-TW"], ["chi", "chi"], ["中文（香港）", "繁體中文"], nil, 2),
        (["pt-BR"], ["por", "por", "por"], ["Português", "Português (Portugal)", "Português (Brasil)"], nil, 3),
        (["pt-PT"], ["por", "por"], ["Português", "Português (Brasil)"], nil, 2),
        (["sr-Cyrl"], ["srp", "srp"], ["Serbian (Latin)", "Serbian"], nil, 2),
    ] as [([String], [String?], [String?], Int?, Int)])
    func picksByTitle(languages: [String], tracks: [String?], titles: [String?], flagged: Int?, expected: Int) {
        let tracks = Self.tracks(tracks, default: flagged, titles: titles)
        #expect(SubtitleSetup.defaultNumber(in: tracks, languages: languages) == expected)
    }
}
