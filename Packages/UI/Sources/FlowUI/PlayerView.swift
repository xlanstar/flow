import AppKit
public import FlowModuleUI
public import SwiftUI

/// The player screen: app-supplied video below an auto-hiding header and control bar.
///
/// The app fades its window buttons with `PlayerModel.headerVisible`.
///
/// FlowUI does not know how video is drawn; pass the app's video view, and what shows while no media is open:
///
/// ```swift
/// PlayerView(model: model) { VideoSurface(…) } placeholder: { WelcomeView(…) }
/// ```
public struct PlayerView<Video: View, Placeholder: View>: View {
    private let model: PlayerModel
    private let video: Video
    private let placeholder: Placeholder
    private let moduleViews: (any ModuleViewCatalog)?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var titleBarHeight = 0.0
    @State private var pointerInside = false
    @AppStorage(ControlBarPlacement.storageKey) private var controlBarPlacement = ControlBarPlacement.standard
    /// Translation of the control bar drag in progress.
    @GestureState private var controlBarDrag: CGSize?
    @State private var containerSize = CGSize.zero
    @State private var controlBarSize = CGSize.zero

    /// - Parameters:
    ///   - moduleViews: Their `osd` views show over the video while media is open, in catalog order.
    ///   - placeholder: Covers the video while no media is open, and gets its clicks.
    public init(
        model: PlayerModel,
        moduleViews: (any ModuleViewCatalog)? = nil,
        @ContentBuilder video: () -> Video,
        @ContentBuilder placeholder: () -> Placeholder
    ) {
        self.model = model
        self.moduleViews = moduleViews
        self.video = video()
        self.placeholder = placeholder()
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            video
                .ignoresSafeArea()
            if let moduleViews, model.hasMedia {
                ModuleOSD(catalog: moduleViews)
                    // Clicks reach the video: drag to move the window, double-click for full screen.
                    .allowsHitTesting(false)
            }
            // `if`, not opacity: building it is the cost (see `controlBarReady`). Once built it stays.
            if model.controlBarReady {
                ControlBar(model: model)
                    // Tap count is the point here, so not a Button; pointer-only, as is the drag it undoes.
                    .onTapGesture(count: 2, perform: resetControlBar)
                    .gesture(moveControlBar)
                    .padding()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { controlBarSize = $0 }
                    .offset(controlBarOffset)
                    // Shown once measured: its offset needs its size.
                    .opacity(controlBarShown ? 1 : 0)
                    .allowsHitTesting(controlBarShown)
                    .accessibilityHidden(!model.hasMedia)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
        .overlay {
            if !model.hasMedia {
                placeholder
            }
        }
        .overlay(alignment: .topLeading) {
            if model.showsStatistics, model.hasMedia {
                StatisticsOverlay(player: model.player)
                    .padding(.top, headerHeight)
                    .padding(.horizontal)
                    // Clicks reach the video: drag to move the window, double-click for full screen.
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .trailing) {
            if adjustmentsShown {
                AdjustmentsPanel(model: model)
                    .padding(.top, headerHeight)
                    .padding([.trailing, .bottom], PlayerDesign.adjustmentsPadding)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
            }
        }
        .overlay(alignment: .top) {
            // Full screen has no title bar, and so no window buttons beside the title.
            PlayerHeader(model: model, height: headerHeight, hasWindowButtons: titleBarHeight > 0)
                .ignoresSafeArea(edges: .top)
                .opacity(model.headerVisible ? 1 : 0)
                // Clicks reach the title bar below: drag to move, double-click to zoom.
                .allowsHitTesting(false)
                // The window title already carries it.
                .accessibilityHidden(true)
        }
        .onGeometryChange(for: Double.self) { $0.safeAreaInsets.top } action: { titleBarHeight = $0 }
        .background(.black)
        // The video area is always dark, whatever the system appearance.
        .environment(\.colorScheme, .dark)
        .onContinuousHover(perform: hoverChanged)
        .onChange(of: model.headerVisible) { hidePointerIfNeeded() }
        .task(id: model.hideTimerArmed) { await model.runHideTimer() }
        .task(id: model.controlBarPending) { await model.runControlBarFallback() }
        .onChange(of: controlBarDrag != nil) { _, moving in model.isMovingControlBar = moving }
        .onChange(of: voiceOverEnabled, initial: true) { model.keepsControlsVisible = voiceOverEnabled }
        .animation(PlayerDesign.fadeAnimation, value: model.controlsVisible)
        .animation(PlayerDesign.fadeAnimation, value: adjustmentsShown)
        .focusedSceneValue(\.playerModel, model)
    }

    private var headerHeight: Double { max(titleBarHeight, PlayerDesign.headerMinHeight) }

    private var controlsShown: Bool { model.controlsVisible && model.hasMedia }
    private var controlBarShown: Bool { controlsShown && controlBarSize != .zero }

    private var adjustmentsShown: Bool { model.isShowingAdjustments && model.hasMedia }

    /// Space the control bar can move in.
    private var controlBarRoom: CGSize {
        CGSize(
            width: max(containerSize.width - controlBarSize.width, 0),
            height: max(containerSize.height - controlBarSize.height, 0)
        )
    }

    private var controlBarOffset: CGSize {
        var placement = controlBarPlacement
        if let controlBarDrag {
            placement = placement.moved(by: controlBarDrag, in: controlBarRoom)
        }
        return placement.offset(in: controlBarRoom)
    }

    /// Drags on the bar's background move it; its controls keep their own drags.
    private var moveControlBar: some Gesture {
        // Global: the bar moves under the pointer, so local translations would feed back.
        DragGesture(coordinateSpace: .global)
            .updating($controlBarDrag) { value, drag, _ in drag = value.translation }
            .onEnded { controlBarPlacement = controlBarPlacement.moved(by: $0.translation, in: controlBarRoom) }
    }

    private func resetControlBar() {
        withAnimation(reduceMotion ? nil : PlayerDesign.fadeAnimation) {
            controlBarPlacement = .standard
        }
    }

    private func hoverChanged(_ phase: HoverPhase) {
        switch phase {
        case .active:
            // Written only on change: pointer movement alone must not invalidate the view.
            if !pointerInside { pointerInside = true }
            model.noteActivity()
        case .ended:
            pointerInside = false
            model.pointerExited()
        }
    }

    /// Hides the pointer with the controls while it is over the player; moving it shows both again.
    private func hidePointerIfNeeded() {
        // `pointerVisibility` left the pointer shown over the app's AppKit video view.
        guard !model.headerVisible, pointerInside, activeState == .key else { return }
        NSCursor.setHiddenUntilMouseMoves(true)
    }
}

extension PlayerView where Placeholder == EmptyView {
    /// Shows only the video, also while no media is open.
    public init(model: PlayerModel, moduleViews: (any ModuleViewCatalog)? = nil, @ContentBuilder video: () -> Video) {
        self.init(model: model, moduleViews: moduleViews, video: video) { EmptyView() }
    }
}
