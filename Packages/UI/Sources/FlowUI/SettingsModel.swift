import FlowDiagnostics
import FlowModuleUI
import FlowPlayerAPI
import FlowSettingsAPI
import Foundation
import Observation
import os

/// The settings window's state: values read from `settings.json` through `UserSettings`, edits written back to it.
///
/// Holds no settings of its own, so an edit made in another editor shows here as soon as the file is read. The player
/// is only read, for what the files cannot tell, such as the modules' scalers.
@MainActor
@Observable
final class SettingsModel {
    @ObservationIgnored let settings: any UserSettings
    @ObservationIgnored let player: any PlayerAPI
    /// Why the last edit was not written; set to `nil` to dismiss.
    var errorMessage: String?
    private struct SliderDraft {
        /// The setting, or a name of the caller's for part of one.
        var name: String
        var value: PropertyValue
        var write: @MainActor () -> Void
    }

    /// Shown while a slider moves; written once it settles.
    private var sliderDraft: SliderDraft?
    /// Writes `sliderDraft` once it settles. Tests await it: a busy main actor starts it late, past any fixed sleep.
    @ObservationIgnored private(set) var sliderWrite: Task<Void, Never>?

    static let log = FlowLog.logger(module: "FlowUI")

    init(settings: any UserSettings, player: any PlayerAPI) {
        self.settings = settings
        self.player = player
    }

    /// `settings.json` reads cleanly enough to edit: no syntax error, and it can be read.
    var canEdit: Bool {
        !settings.issues.contains { issue in
            switch issue {
            case .syntax: true
            case .unreadable(let file, _): file == settings.fileURL.lastPathComponent
            default: false
            }
        }
    }

    /// `settings.json` gives `name` a value the setting does not take, which `value` cannot show.
    func isInvalid(_ name: String) -> Bool {
        settings.issues.contains(.invalidValue(name))
    }

    var isShowingError: Bool {
        get { errorMessage != nil }
        set { if !newValue { errorMessage = nil } }
    }

    // MARK: Values

    /// The value shown for `name`: `settings.json`'s, else the property's default.
    func value(_ name: String) -> PropertyValue {
        settings.value(ofSetting: name) ?? descriptor(name)?.defaultValue.propertyValue ?? .null
    }

    func descriptor(_ name: String) -> PropertyDescriptor? {
        settings.properties.first { $0.name == name }
    }

    /// Writes at once, dropping a slider's pending value of `name`: `value` is newer.
    func set(_ name: String, to value: PropertyValue) {
        if sliderDraft?.name == name {
            sliderWrite?.cancel()
            sliderDraft = nil
        }
        do {
            try settings.set(setting: name, to: value)
        } catch {
            fail(name, error)
        }
    }

    /// `UserSettings.update`, after a slider's pending value; says why if it cannot. Whether `edit` changed the list.
    @discardableResult
    func update(list name: String, _ edit: ([PropertyObject]) -> [SettingsListEntry]?) -> Bool {
        flushSlider()
        var isEdited = false
        do {
            try settings.update(list: name) { entries in
                let edited = edit(entries)
                isEdited = edited != nil
                return edited
            }
        } catch {
            fail(name, error)
            return false
        }
        return isEdited
    }

    private func fail(_ name: String, _ error: SettingsError) {
        Self.log.failure(.error, "set \(name) failed", error)
        errorMessage = String(localized: error.message)
    }

    /// `set` for modules' pages and panels, which cannot see `UserSettings`.
    var saveSetting: SaveSettingAction {
        SaveSettingAction { [weak self] name, value in self?.set(name, to: value) }
    }

    // MARK: Typed

    /// Whole percents; written once the slider stops for `sliderDelay`.
    var volume: Double {
        get { Double(propertyValue: sliderValue(PropertyKey<Double>.audioVolume.name)) ?? 100 }
        set { setSlider(PropertyKey<Double>.audioVolume.name, to: .double(newValue.rounded())) }
    }

    /// Color adjustments (`video.brightness` …), whole steps in -100...100; written like `volume`.
    var brightness: Double {
        get { adjustment(.videoBrightness) }
        set { setAdjustment(.videoBrightness, to: newValue) }
    }

    var contrast: Double {
        get { adjustment(.videoContrast) }
        set { setAdjustment(.videoContrast, to: newValue) }
    }

    var saturation: Double {
        get { adjustment(.videoSaturation) }
        set { setAdjustment(.videoSaturation, to: newValue) }
    }

    var gamma: Double {
        get { adjustment(.videoGamma) }
        set { setAdjustment(.videoGamma, to: newValue) }
    }

    /// Whether the slider's setting `name` differs from its default, counting a value still waiting to be written.
    func isAdjusted(_ name: String) -> Bool {
        !isDefault(name, sliderValue(name))
    }

    /// Writes the default of the slider's setting `name` at once if it differs; drops the slider's pending value.
    func resetSlider(_ name: String) {
        if sliderDraft?.name == name {
            sliderWrite?.cancel()
            sliderDraft = nil
        }
        if let defaultValue = descriptor(name)?.defaultValue.propertyValue, !isDefault(name, value(name)) {
            set(name, to: defaultValue)
        }
    }

    /// `video.rotate`, clockwise degrees: 0, 90, 180, or 270, as it reads 450 as 90.
    var rotation: Int {
        get { Int(propertyValue: value(PropertyKey<Int>.videoRotate.name)) ?? 0 }
        set { set(PropertyKey<Int>.videoRotate.name, to: .int(newValue)) }
    }

    /// `sub.scale` in steps of 5%; written like `volume`.
    var subtitleScale: Double {
        get { Double(propertyValue: sliderValue(PropertyKey<Double>.subScale.name)) ?? 1 }
        set { setSlider(PropertyKey<Double>.subScale.name, to: .double((newValue * 20).rounded() / 20)) }
    }

    /// `sub.pos`, 0...100, whole steps; written like `volume`.
    var subtitlePosition: Double {
        get { Double(Int(propertyValue: sliderValue(PropertyKey<Int>.subPos.name)) ?? 100) }
        set { setSlider(PropertyKey<Int>.subPos.name, to: .int(Int(newValue.rounded()))) }
    }

    /// `render.sharpen`, 0...100, whole steps; written like `volume`.
    var sharpening: Double {
        get { Double(Int(propertyValue: sliderValue(PropertyKey<Int>.renderSharpen.name)) ?? 0) }
        set { setSlider(PropertyKey<Int>.renderSharpen.name, to: .int(Int(newValue.rounded()))) }
    }

    var isMuted: Bool {
        get { Bool(propertyValue: value(PropertyKey<Bool>.audioMute.name)) ?? false }
        set { set(PropertyKey<Bool>.audioMute.name, to: .bool(newValue)) }
    }

    var normalizesLoudness: Bool {
        get { Bool(propertyValue: value(PropertyKey<Bool>.audioNormalize.name)) ?? false }
        set { set(PropertyKey<Bool>.audioNormalize.name, to: .bool(newValue)) }
    }

    var rate: Double {
        get { Double(propertyValue: value(PropertyKey<Double>.playbackRate.name)) ?? 1 }
        set { set(PropertyKey<Double>.playbackRate.name, to: .double(newValue)) }
    }

    /// The `steps` of `playback.rate`, and the value in the file if it is not one of them.
    var rates: [Double] {
        let steps = descriptor(PropertyKey<Double>.playbackRate.name)?.steps.compactMap { Double(propertyValue: $0) } ?? []
        return steps.contains(rate) ? steps : (steps + [rate]).sorted()
    }

    var keepsAspect: Bool {
        get { Bool(propertyValue: value(PropertyKey<Bool>.windowKeepAspect.name)) ?? false }
        set { set(PropertyKey<Bool>.windowKeepAspect.name, to: .bool(newValue)) }
    }

    var showsStatistics: Bool {
        get { Bool(propertyValue: value(PropertyKey<Bool>.windowStatistics.name)) ?? false }
        set { set(PropertyKey<Bool>.windowStatistics.name, to: .bool(newValue)) }
    }

    var showsThumbnails: Bool {
        get { Bool(propertyValue: value(PropertyKey<Bool>.windowThumbnails.name)) ?? true }
        set { set(PropertyKey<Bool>.windowThumbnails.name, to: .bool(newValue)) }
    }

    var isMCPEnabled: Bool {
        get { Bool(propertyValue: value(PropertyKey<Bool>.mcpEnabled.name)) ?? false }
        set { set(PropertyKey<Bool>.mcpEnabled.name, to: .bool(newValue)) }
    }

    var mcpPort: Int {
        get { Int(propertyValue: value(PropertyKey<Int>.mcpPort.name)) ?? 0 }
        set { set(PropertyKey<Int>.mcpPort.name, to: .int(newValue)) }
    }

    /// A slider writes the file once it stops moving for this long.
    static let sliderDelay: Duration = .milliseconds(300)

    private func adjustment(_ key: PropertyKey<Int>) -> Double {
        Double(Int(propertyValue: sliderValue(key.name)) ?? 0)
    }

    private func setAdjustment(_ key: PropertyKey<Int>, to value: Double) {
        setSlider(key.name, to: .int(Int(value.rounded())))
    }

    /// Compared normalized: the file may hold `60` for a `Double` property.
    private func isDefault(_ name: String, _ value: PropertyValue) -> Bool {
        guard let descriptor = descriptor(name) else { return true }
        return descriptor.normalize(propertyValue: value) == descriptor.defaultValue.propertyValue
    }

    /// `value(name)`, or a slider's value of it waiting to be written.
    func sliderValue(_ name: String) -> PropertyValue {
        pendingValue(name) ?? value(name)
    }

    /// A slider's value of `name` waiting to be written.
    func pendingValue(_ name: String) -> PropertyValue? {
        sliderDraft?.name == name ? sliderDraft?.value : nil
    }

    /// Shows `value` at once and writes it once no slider moved for `sliderDelay`.
    func setSlider(_ name: String, to value: PropertyValue) {
        setSlider(name, to: value) { [weak self] in self?.set(name, to: value) }
    }

    /// As above for part of a setting, which `write` writes.
    func setSlider(_ name: String, to value: PropertyValue, write: @escaping @MainActor () -> Void) {
        // Another slider's value still waiting is written now rather than dropped.
        if sliderDraft?.name != name { flushSlider() }
        sliderDraft = SliderDraft(name: name, value: value, write: write)
        sliderWrite?.cancel()
        sliderWrite = Task { [weak self] in
            try? await Task.sleep(for: Self.sliderDelay)
            guard !Task.isCancelled else { return }
            self?.flushSlider()
        }
    }

    /// Writes a slider's value still waiting.
    private func flushSlider() {
        guard let sliderDraft else { return }
        sliderWrite?.cancel()
        self.sliderDraft = nil
        sliderDraft.write()
    }
}
