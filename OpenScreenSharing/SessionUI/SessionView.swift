import Perception
import SwiftUI

struct SessionView: View {
    #if os(macOS)
    @SwiftUI.Bindable private var controller: SessionController
    #else
    @Perception.Bindable private var controller: SessionController
    #endif
    private let settings = AppSettings.shared
    private let hasOwnWindow: Bool
    private let isSelectedTab: Bool?
    private let onClose: () -> Void
    @ScaledMetric(relativeTo: .body) private var toolbarItemWidth = ToolbarLayout.itemSize

    private var dock: ToolbarDock? {
        guard !controller.pictureMatchesWindow, isSelectedTab == nil else { return nil }
        #if os(iOS)
        guard controller.screenObstructions.divisions.isEmpty else { return nil }
        #endif
        return ToolbarDock(letterbox: controller.letterbox, itemWidth: toolbarItemWidth)
    }
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var tabBarWidth: CGFloat = 0
    @State private var toolbarArea = CGSize.zero
    @State private var laptopViewportHeight: CGFloat?

    private var isActive: Bool { isSelectedTab != false }

    private var closesToolbar: Bool { controller.isFullScreen || !hasOwnWindow }

    private var sessionViewportHeight: CGFloat? {
        guard let laptopViewportHeight else { return nil }
        guard let top = controller.keyboardAccessoryTop, top > 0 else { return laptopViewportHeight }
        return min(laptopViewportHeight, top)
    }

    private var allowsLaptopKeyboard: Bool {
        isActive && scenePhase == .active && controller.isControlling
            && controller.credentialPrompt == nil && controller.alert == nil && !controller.isShowingResolution
            && !controller.isCustomizingToolbar && !controller.isEditingQuickInputs
    }

    private var toolbarSlots: Int {
        if isSelectedTab != nil {
            return ToolbarLayout.tabBarSlots(width: tabBarWidth, itemWidth: toolbarItemWidth)
        }
        if let dock {
            return ToolbarLayout.capsuleSlots(width: dock.length, itemWidth: toolbarItemWidth)
        }
        return FloatingToolbarPlacement(
            size: toolbarArea,
            anchor: settings.floatingToolbarAnchor,
            itemWidth: toolbarItemWidth,
            closes: closesToolbar,
            obstructions: controller.isFullScreen ? controller.screenObstructions : ScreenObstructions()
        ).slots
    }

    private var locksPointer: Bool {
        isActive && controller.isPointerLockOn && pointerLockAvailable && !pointerLockPaused && controller.pointerLockCanResume
            && (dock == nil && isSelectedTab == nil || controller.isSystemPointerOverPicture)
    }
    #else
    @State private var showsPointerLockHint = false

    private var toolbarSlots: Int? {
        dock.map { ToolbarLayout.capsuleSlots(width: $0.length, itemWidth: toolbarItemWidth) }
    }

    private var locksPointer: Bool {
        controller.isPointerLockOn && pointerLockAvailable && !pointerLockPaused
    }

    private var minimumWindowSize: CGSize {
        controller.pictureMatchesWindow ? VirtualDisplayMode.minimumWindowPoints : CGSize(width: 320, height: 200)
    }
    #endif

    private var pointerLockAvailable: Bool {
        SessionCommand.pointerLock.isOffered(by: controller) && controller.canLockPointer
    }

    private var pointerLockPaused: Bool {
        (controller.isToolbarVisible && !controller.isToolbarDocked) || controller.isZoomModeOn || !controller.isControlling
            || controller.isKeyboardVisible
            || controller.picture == .none
            || controller.isShowingResolution
            || controller.isCustomizingToolbar || controller.isEditingQuickInputs
            || controller.credentialPrompt != nil || controller.alert != nil
    }

    private var colorScheme: ColorScheme? {
        controller.picture == .none ? .dark : nil
    }

    init(controller: SessionController, hasOwnWindow: Bool = true, isSelectedTab: Bool? = nil, onClose: @escaping () -> Void) {
        self.controller = controller
        self.hasOwnWindow = hasOwnWindow
        self.isSelectedTab = isSelectedTab
        self.onClose = onClose
    }

    #if os(iOS)
    var body: some View {
        WithPerceptionTracking {
            let dock = dock
            let plan = ToolbarLayout.layout(for: controller).plan(for: controller, slots: toolbarSlots)
            sessionCanvas(dock: dock, plan: plan)
                .preferredColorScheme(isActive ? colorScheme : nil)
                .statusBarHidden(controller.isFullScreen)
                .persistentSystemOverlaysCompat(controller.isFullScreen ? .hidden : .automatic)
                .defersSystemGesturesCompat(on: isActive && controller.isControlling ? .all : [])
                .background { PointerLockRequest(locked: locksPointer) }
                .onChangeCompat(of: pointerLockAvailable) { available in
                    controller.pointerLockAvailabilityDidChange(available)
                }
                .onChangeCompat(of: pointerLockPaused) { paused in
                    if !paused, !controller.pointerLockCanResume { controller.setPointerLock(false) }
                }
                .background {
                    if isActive {
                        Color.clear.focusedSceneValue(\.sessionController, controller)
                    }
                }
                .sheet(isPresented: $controller.isCustomizingToolbar) {
                    WithPerceptionTracking {
                        CustomizeToolbarView(controller: controller, slots: toolbarSlots)
                    }
                }
                .sheet(isPresented: $controller.isEditingQuickInputs) {
                    NavigationStackCompat {
                        QuickInputView()
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    CloseButton { controller.isEditingQuickInputs = false }
                                }
                            }
                    }
                }
                .alert($controller.alert)
                .sheet(
                    item: Binding(
                        get: { controller.credentialPrompt },
                        set: { prompt in
                            if prompt == nil, controller.credentialPrompt != nil {
                                controller.cancelCredentials()
                            }
                        })
                ) { prompt in
                    WithPerceptionTracking {
                        CredentialsView(prompt: prompt, computerName: controller.title) { credentials, remember in
                            controller.submitCredentials(credentials, remember: remember)
                        } onCancel: {
                            controller.cancelCredentials()
                        }
                    }
                }
                .onAppear {
                    controller.onClose = onClose
                    controller.start()
                }
                .onDisappear {
                    controller.abort()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    controller.abort()
                }
                .onChangeCompat(of: dock != nil || isSelectedTab != nil, initial: true) { docked in
                    controller.isToolbarDocked = docked
                }
                .onChangeCompat(of: isSelectedTab) { isSelected in
                    if isSelected == false {
                        controller.sceneDidEnterBackground()
                    } else {
                        controller.sceneDidBecomeActive()
                        controller.screen?.takeKeyFocus()
                    }
                }
                .onChangeCompat(of: scenePhase) { phase in
                    guard isActive else { return }
                    switch phase {
                    case .background: controller.sceneDidEnterBackground()
                    case .inactive: ClipboardAccess.shared.sceneDidBecomeInactive()
                    case .active: controller.sceneDidBecomeActive()
                    @unknown default: break
                    }
                }
        }
    }
    private func sessionCanvas(dock: ToolbarDock?, plan: ToolbarPlan) -> some View {
        screen
            .ignoresSafeArea(laptopViewportHeight == nil ? .all : [])
            .overlay(alignment: .topTrailing) {
                if settings.showsDebugInfo, controller.phase.isActive {
                    let inset = controller.debugInfoInset
                    DebugInfoView(controller: controller)
                        .padding(EdgeInsets(top: inset ?? 8, leading: 8, bottom: 8, trailing: inset ?? 8))
                        .ignoresSafeArea(edges: inset == nil ? [] : [.top, .trailing])
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if isSelectedTab == nil {
                    FloatingToolbar(controller: controller, plan: plan, dock: dock, closes: closesToolbar, onClose: controller.close)
                }
            }
            .onGeometryChangeCompat(for: CGFloat.self) { proxy in
                proxy.size.width - proxy.safeAreaInsets.leading - proxy.safeAreaInsets.trailing
            } action: { width in
                tabBarWidth = width
            }
            .background {
                Color.clear
                    .onGeometryChangeCompat(for: CGSize.self) { $0.size } action: { toolbarArea = $0 }
                    .ignoresSafeArea(controller.isFullScreen ? .container : [])
            }
            .frame(height: sessionViewportHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                Color.black.ignoresSafeArea()
                SessionGeometryReader(isFullScreen: $controller.isFullScreen, laptopViewportHeight: $laptopViewportHeight)
                    .ignoresSafeArea()
            }
            .ignoresSafeArea(laptopViewportHeight == nil ? [] : .all)
    }
    #else
    var body: some View {
        let dock = dock
        let plan = ToolbarLayout.layout(for: controller).plan(for: controller, slots: toolbarSlots)
        screen
            .background(Color.black)
            .overlay(alignment: .topTrailing) {
                if settings.showsDebugInfo, controller.phase.isActive {
                    DebugInfoView(controller: controller)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                FloatingToolbar(controller: controller, plan: plan, dock: dock, closes: false, onClose: controller.close)
            }
            .overlay(alignment: .top) {
                if showsPointerLockHint {
                    Text("Press \(EventModifiers(KeyShortcuts.shared.pointerRelease).symbols) to release the pointer")
                        .font(.callout)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 12)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .frame(minWidth: minimumWindowSize.width, minHeight: minimumWindowSize.height)
            .navigationTitle(controller.title)
            .navigationSubtitle(controller.mode == .observe ? String(localized: "Observing") : "")
            .toolbar {
                if dock == nil {
                    SessionWindowToolbar(controller: controller, commands: plan.inBar)
                }
            }
            .windowToolbarFullScreenVisibilityCompat()
            .sheet(isPresented: $controller.isCustomizingToolbar) {
                CustomizeToolbarView(controller: controller, slots: toolbarSlots)
            }
            .preferredColorScheme(colorScheme)
            .onChange(of: locksPointer, initial: true) { _, locks in
                controller.screen?.setLocksPointer(locks)
            }
            .task(id: controller.isPointerLocked) {
                guard controller.isPointerLocked else {
                    showsPointerLockHint = false
                    return
                }
                withAnimation { showsPointerLockHint = true }
                do {
                    try await Task.sleep(seconds: 3)
                } catch { return }
                withAnimation { showsPointerLockHint = false }
            }
            .focusedSceneValue(\.sessionController, controller)
            .alert($controller.alert)
            .sheet(
                item: Binding(
                    get: { controller.credentialPrompt },
                    set: { prompt in
                        if prompt == nil, controller.credentialPrompt != nil {
                            controller.cancelCredentials()
                        }
                    })
            ) { prompt in
                CredentialsView(prompt: prompt, computerName: controller.title) { credentials, remember in
                    controller.submitCredentials(credentials, remember: remember)
                } onCancel: {
                    controller.cancelCredentials()
                }
            }
            .onAppear {
                controller.onClose = onClose
                controller.start()
            }
            .onDisappear {
                controller.abort()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                controller.abort()
            }
    }
    #endif

    private var screen: some View {
        ZStack {
            #if os(iOS)
            RemoteScreenView(
                controller: controller, usesLaptopLayout: laptopViewportHeight != nil, allowsLaptopKeyboard: allowsLaptopKeyboard)
            #else
            RemoteScreenView(controller: controller)
            #endif
            if controller.dropTarget == .desktop {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(Color.accentColor, lineWidth: 4)
                    .overlay {
                        Label("Send to Desktop", systemImage: "arrow.up.doc")
                            .font(.headline)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                            .glassEffectCompat(in: Capsule())
                    }
                    .allowsHitTesting(false)
            }
            SessionStatusOverlay(controller: controller, onClose: controller.close)
                .environment(\.colorScheme, .dark)
        }
    }
}

#if os(iOS)
private struct SessionGeometryReader: UIViewRepresentable {
    @Binding var isFullScreen: Bool
    @Binding var laptopViewportHeight: CGFloat?

    func makeUIView(context: Context) -> ReaderView {
        ReaderView()
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = { geometry in
            if isFullScreen != geometry.isFullScreen {
                isFullScreen = geometry.isFullScreen
            }
            if laptopViewportHeight != geometry.laptopViewportHeight {
                laptopViewportHeight = geometry.laptopViewportHeight
            }
        }
        view.report()
    }

    final class ReaderView: UIView {
        struct Geometry: Equatable {
            let isFullScreen: Bool
            let laptopViewportHeight: CGFloat?
        }

        var onChange: ((Geometry) -> Void)?
        private var lastValue: Geometry?
        private var reportedLaptopLayout = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            if #available(iOS 27.1, *) {
                addInteraction(UIHingeInteraction { [weak self] _, _ in self?.setNeedsUpdateConstraints() })
            }
        }

        required init?(coder: NSCoder) {
            fatalError()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsUpdateConstraints()
            report()
        }

        override func updateConstraints() {
            report()
            super.updateConstraints()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        func report() {
            guard let window, onChange != nil else { return }
            let fullScreen = window.coversSessionDisplay
            let value = Geometry(isFullScreen: fullScreen, laptopViewportHeight: window.sessionLaptopViewportHeight)
            guard value != lastValue else { return }
            lastValue = value
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastValue == value else { return }
                let usesLaptopLayout = value.laptopViewportHeight != nil
                if self.reportedLaptopLayout != usesLaptopLayout, let scene = self.window?.windowScene {
                    self.reportedLaptopLayout = usesLaptopLayout
                    SessionOrientation.laptopLayoutDidChange(in: scene, active: usesLaptopLayout)
                }
                self.onChange?(value)
            }
        }
    }
}
#else
private struct SessionWindowToolbar: ToolbarContent {
    let controller: SessionController
    let commands: [SessionCommand]

    var body: some ToolbarContent {
        ForEach(commands) { command in
            ToolbarItem {
                SessionCommandView(command: command, controller: controller, style: .windowToolbarItem)
                    .help(String(localized: command.title))
            }
        }
        ToolbarItem {
            Button {
                controller.isCustomizingToolbar = true
            } label: {
                Label("Customize Toolbar…", systemImage: "slider.horizontal.3")
            }
            .help("Customize Toolbar")
        }
    }
}
#endif
