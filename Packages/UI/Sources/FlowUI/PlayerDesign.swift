public import SwiftUI

/// Shared sizes and timings of the player UI.
public enum PlayerDesign {
    /// Pointer inactivity before the controls hide during playback.
    public static let controlsHideDelay: Duration = .seconds(2.5)
    /// Lets the system coalesce the hide timer with other wakeups.
    static let controlsHideTolerance: Duration = .milliseconds(200)
    /// Builds the control bar if the first `playbackRestart` has not come by then, e.g. a stalled decoder.
    static let controlBarFallbackDelay: Duration = .seconds(1)
    /// Upper bound of the seek bar without a known duration.
    static let minimumSeekRange = 0.001
    static let controlBarMaxWidth = 720.0
    static let controlBarCornerRadius = 12.0
    static let controlBarOpacity = 0.6
    static let volumeSliderWidth = 72.0
    /// Seek bar track inset from each end: half the slider knob, so the time under the pointer matches the knob.
    static let seekBarTrackInset = 10.0
    /// Largest side of a seek bar thumbnail, in points.
    static let thumbnailSize = 160.0
    static let seekPreviewPadding = 4.0
    static let seekPreviewCornerRadius = 6.0
    /// Gap between the preview and the seek bar.
    static let seekPreviewSpacing = 8.0
    /// Header height in full screen, where there is no title bar.
    static let headerMinHeight = 28.0
    /// Gap between the header capsule and the window's edges; centers the window buttons in it.
    static let headerInset = 4.0
    /// Starts the title after the window buttons, from the window's leading edge.
    static let headerTitleInset = 80.0
    /// Space between the title and the capsule's ends without window buttons.
    static let headerPadding = 12.0
    /// Fade of the controls, header, and window buttons, in seconds.
    public static let fadeDuration = 0.2
    static let fadeAnimation = Animation.easeOut(duration: fadeDuration)
    /// How often the statistics OSD reads `PlayerAPI.statistics`.
    static let statisticsInterval: Duration = .seconds(1)
    /// How often it reads while the file opens and there is nothing to show yet.
    static let statisticsLoadingInterval: Duration = .milliseconds(100)
    static let statisticsPadding = 12.0
    static let statisticsCornerRadius = 10.0
    /// Darker than the control bar: the panel is read over bright video for long.
    static let statisticsOpacity = 0.8
    /// Between the columns, side by side when one does not fit the window's height.
    static let statisticsColumnSpacing = 24.0
    static let statisticsLabelSpacing = 16.0
    /// The shortcut editor sheet.
    static let shortcutEditorWidth = 460.0
    /// The Open URL sheet.
    static let openURLWidth = 460.0
    /// The sheet that confirms a module install.
    static let moduleInstallWidth = 520.0
    /// The settings window, as wide as System Settings; its height follows the user.
    static let settingsWindowWidth = 715.0
    static let settingsWindowMinHeight = 470.0
    /// For the app's `Settings` scene.
    public static let settingsWindowDefaultSize = CGSize(width: settingsWindowWidth, height: 620)
    static let settingsSidebarWidth = 215.0
    /// A sidebar symbol's column.
    static let settingsIconWidth = 20.0
    /// Insets a grouped form's row so it lines up with a `DisclosureGroup`'s label beside it.
    static let disclosureIndicatorInset = 11.5
    static let disclosureTrailingInset = 4.0
    /// Insets a node's parameters so they line up with its title, after the disclosure indicator, the checkbox, and the
    /// spacing between them.
    static let nodeParameterInset = disclosureIndicatorInset + 24.0
    /// A selected row's highlight reaches past its content to the row's edges.
    static let rowSelectionOutset = 6.0
    static let rowSelectionCornerRadius = 6.0
    static let aboutSize = CGSize(width: 640, height: 560)
    static let aboutPadding = 20.0
    static let aboutIconSize = 64.0
    static let aboutTextPadding = 12.0
    static let aboutTextCornerRadius = 8.0
    static let adjustmentsWidth = 320.0
    /// Gap between the adjustments panel and the player's edges.
    static let adjustmentsPadding = 12.0
    static let adjustmentsHeaderPadding = 12.0
    /// Lines the panel title up with the grouped form's section headers.
    static let adjustmentsHeaderInset = 30.0
    /// Without recent files, above the name.
    static let welcomeIconSize = 128.0
    /// Above the recent files, beside Open….
    static let welcomeCompactIconSize = 40.0
    /// The recent files' column; wider windows center it, as the control bar.
    static let welcomeMaxWidth = controlBarMaxWidth
    static let recentFileProgressWidth = 48.0
    static let recentFileHeroPadding = 16.0
    static let recentFileHeroCornerRadius = 12.0
    static let recentFileRowPadding = 6.0
    /// Above each day's header, apart from the rows before.
    static let recentFileDayPadding = 12.0
    static let resumeBarHeight = 4.0
    static let dropHighlightInset = 8.0
    static let dropHighlightCornerRadius = 12.0
    static let dropHighlightLineWidth = 3.0
    static let dropHighlightDash: [CGFloat] = [10, 6]
    /// Smallest window content that fits the control bar.
    public static let minimumContentSize = CGSize(width: 400, height: 225)
}
