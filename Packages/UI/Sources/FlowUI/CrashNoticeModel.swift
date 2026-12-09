import FlowDiagnostics
public import FlowPlayerAPI
public import FlowSettingsAPI
public import Observation
import os

/// Tells the user about crashes of past runs (docs/architecture/modules.md#復原), one alert at a time, each once:
///
/// ```swift
/// let crashes = CrashNoticeModel(notices: player.crashNotices, settings: settings, player: player.api)
/// view.crashNoticeAlert(crashes, showModules: { … }, restartInSafeMode: { … })
/// ```
@MainActor
@Observable
public final class CrashNoticeModel {
    /// The alert's; the next waits until it is dismissed.
    private(set) var notice: CrashNotice?
    @ObservationIgnored private var waiting: [CrashNotice] = []
    @ObservationIgnored private let settings: any UserSettings
    @ObservationIgnored private let player: any PlayerAPI
    /// Ends with `notices`; tests await it.
    @ObservationIgnored private(set) var listening: Task<Void, Never>?
    /// Shows the next notice once the alert has closed; tests await it.
    @ObservationIgnored private(set) var showingNext: Task<Void, Never>?

    public init(notices: AsyncStream<CrashNotice>, settings: any UserSettings, player: any PlayerAPI) {
        self.settings = settings
        self.player = player
        listening = Task { [weak self] in
            for await notice in notices {
                self?.receive(notice)
            }
        }
    }

    private func receive(_ notice: CrashNotice) {
        // The module that crashed goes before safe mode, whose restart would lose it: MetricKit tells each crash once.
        if case .moduleCrashed = notice, let index = waiting.firstIndex(of: .repeatedLaunchCrashes) {
            waiting.insert(notice, at: index)
        } else if case .moduleCrashed = notice, self.notice == .repeatedLaunchCrashes {
            waiting.insert(contentsOf: [notice, .repeatedLaunchCrashes], at: 0)
            isShowing = false
        } else if self.notice == nil, waiting.isEmpty {
            self.notice = notice
        } else {
            waiting.append(notice)
        }
    }

    var isShowing: Bool {
        get { notice != nil }
        set {
            guard !newValue else { return }
            notice = nil
            guard !waiting.isEmpty else { return }
            // A later turn: an alert presented while the last one closes does not show.
            showingNext = Task { [weak self] in
                guard let self, notice == nil, !waiting.isEmpty else { return }
                notice = waiting.removeFirst()
            }
        }
    }

    /// Adds `id` to settings.json's `modules.disabled`, which takes effect at once; for this run only if the file has
    /// errors.
    func disable(_ id: String) {
        let key = PropertyKey<[String]>.modulesDisabled
        var disabled = settings.value(ofSetting: key.name).flatMap([String].init(propertyValue:)) ?? []
        guard !disabled.contains(id) else { return }
        disabled.append(id)
        do {
            try settings.set(setting: key.name, to: disabled.propertyValue)
        } catch {
            PlayerModel.log.failure(.error, "disabling \(id)", error)
            try? player.set(key, to: player.value(of: key) + [id])
        }
    }
}
