#if os(iOS)
import UIKit

final class ScreenWindowTracker {
    private unowned let view: UIView
    private let report: (_ area: CGSize, _ scale: CGFloat, _ screen: CGSize) -> Void
    private weak var scene: UIWindowScene?
    private var geometryObservation: NSKeyValueObservation?
    private var reportTask: Task<Void, Never>?
    private var reportedArea: CGSize?
    private var reportedScale: CGFloat?
    private var reportedScreenSize: CGSize?
    private var reservedOcclusions: [CGRect] = []
    private var reservedDivisions: [CGRect] = []
    private(set) var screenArea: CGRect?
    private var matchesWindow = false
    private(set) var fillsScreen = false
    private(set) var obstructions = ScreenObstructions()
    private var replacedMinimumSize: CGSize?
    private var followsDeviceOrientation = false
    private var preferredOrientation: UIInterfaceOrientationMask?
    private var restoredOrientation: UIInterfaceOrientationMask?
    private var awaitsRotation = false

    init(view: UIView, report: @escaping (_ area: CGSize, _ scale: CGFloat, _ screen: CGSize) -> Void) {
        self.view = view
        self.report = report
        if #available(iOS 26, *) {
            view.cornerConfiguration = .corners(radius: .containerConcentric())
        }
    }

    private func visibleArea(in window: UIWindow, fillsDisplay: Bool) -> CGRect? {
        let area = fillsScreen && fillsDisplay
            ? window.bounds
            : window.bounds.inset(by: obstructions.clearingCorners(window.safeAreaInsets))
        let visible = view.convert(area, from: window).intersection(view.bounds)
        return visible.isNull || visible.isEmpty ? nil : visible
    }

    @available(iOS 27.1, *)
    func updateReservedRegions() {
        let occlusions = view.reservedRegions(kind: .occlusion).map(\.frame)
        let divisions = view.reservedRegions(kind: .division).map(\.frame)
        guard occlusions != reservedOcclusions || divisions != reservedDivisions else { return }
        reservedOcclusions = occlusions
        reservedDivisions = divisions
        view.setNeedsLayout()
    }

    func windowDidChange() {
        let newScene = view.window?.windowScene
        if newScene !== scene {
            detach()
            scene = newScene
            if let newScene {
                if #available(iOS 16, *) {
                    geometryObservation = newScene.observe(\.effectiveGeometry) { [weak self] _, _ in
                        MainActor.assumeIsolated { self?.geometryDidChange() }
                    }
                }
                applySizeRestriction()
            }
        }
        geometryDidChange()
    }

    func geometryDidChange() {
        guard let scene, let window = view.window else { return }
        let fillsDisplay = window.coversSessionDisplay
        let shape: DisplayShape?
        let occlusions: [CGRect]
        if #available(iOS 27.1, *) {
            shape = nil
            occlusions = reservedOcclusions
        } else {
            shape = DisplayShape(screen: scene.screen, orientation: scene.interfaceOrientationCompat)
            occlusions = shape?.cutout.map { [view.convert($0, from: scene.screen.coordinateSpace)] } ?? []
        }
        if #available(iOS 26, *) {
            obstructions = ScreenObstructions(
                occlusions: occlusions,
                divisions: reservedDivisions,
                topLeft: view.effectiveRadius(corner: .topLeft),
                topRight: view.effectiveRadius(corner: .topRight),
                bottomLeft: view.effectiveRadius(corner: .bottomLeft),
                bottomRight: view.effectiveRadius(corner: .bottomRight)
            )
        } else {
            let radius = fillsDisplay ? shape?.cornerRadius ?? 0 : 0
            obstructions = ScreenObstructions(
                occlusions: occlusions, topLeft: radius, topRight: radius, bottomLeft: radius, bottomRight: radius)
        }
        screenArea = visibleArea(in: window, fillsDisplay: fillsDisplay)
        // A regular-size phone scene can use the Duo inner display, which ignores app rotation requests.
        let traits = window.traitCollection
        let canRotatePhone = fillsDisplay && traits.userInterfaceIdiom == .phone
            && (traits.horizontalSizeClass == .compact || traits.verticalSizeClass == .compact)
        updateOrientation(scene, canRotatePhone: canRotatePhone, fillsDisplay: fillsDisplay)
        guard screenArea != nil else { return }
        let awaitsOrientation = canRotatePhone && !followsDeviceOrientation && matchesWindow && preferredOrientation == nil
        guard !awaitsRotation, !awaitsOrientation, !scene.isInteractivelyResizingCompat else {
            reportTask?.cancel()
            reportTask = nil
            return
        }
        guard reportTask == nil else { return }
        reportTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.reportTask = nil
            self.reportArea()
        }
    }

    func setFollowsDeviceOrientation(_ follows: Bool) {
        guard follows != followsDeviceOrientation else { return }
        followsDeviceOrientation = follows
        geometryDidChange()
    }

    func setPreferredOrientation(_ orientation: UIInterfaceOrientationMask?) {
        guard orientation != preferredOrientation else { return }
        preferredOrientation = orientation
        geometryDidChange()
    }

    func setFillsScreen(_ fills: Bool) {
        guard fills != fillsScreen else { return }
        fillsScreen = fills
        view.setNeedsLayout()
    }

    func setMatchesWindow(_ matches: Bool) {
        guard matches != matchesWindow else { return }
        matchesWindow = matches
        applySizeRestriction()
        geometryDidChange()
    }

    func detach() {
        geometryObservation = nil
        reportTask?.cancel()
        reportTask = nil
        reportedArea = nil
        reportedScale = nil
        reportedScreenSize = nil
        screenArea = nil
        awaitsRotation = false
        guard let scene else { return }
        if let replacedMinimumSize {
            scene.sizeRestrictions?.minimumSize = replacedMinimumSize
            self.replacedMinimumSize = nil
        }
        SessionOrientation.update(scene, to: nil)
        if let restoredOrientation {
            self.restoredOrientation = nil
            let device = UIInterfaceOrientationMask(rawValue: 1 << UIDevice.current.orientation.rawValue)
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            if #available(iOS 16, *) {
                let supported = SessionOrientation.supportedOrientations(for: scene)
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: supported.contains(device) ? device : restoredOrientation))
            }
        }
        self.scene = nil
    }

    private func reportArea() {
        guard let scene, !scene.isInteractivelyResizingCompat, let area = screenArea?.size else { return }
        let scale = view.traitCollection.displayScale
        let screenSize = scene.screen.bounds.size
        guard area != reportedArea || scale != reportedScale || screenSize != reportedScreenSize else { return }
        reportedArea = area
        reportedScale = scale
        reportedScreenSize = screenSize
        report(area, scale, screenSize)
    }

    private func applySizeRestriction() {
        guard let restrictions = scene?.sizeRestrictions else { return }
        if matchesWindow, view.traitCollection.userInterfaceIdiom == .pad {
            if replacedMinimumSize == nil {
                replacedMinimumSize = restrictions.minimumSize
            }
            restrictions.minimumSize = VirtualDisplayMode.minimumWindowPoints
        } else if let replacedMinimumSize {
            restrictions.minimumSize = replacedMinimumSize
            self.replacedMinimumSize = nil
        }
    }

    private func updateOrientation(_ scene: UIWindowScene, canRotatePhone: Bool, fillsDisplay: Bool) {
        let orientation: UIInterfaceOrientationMask?
        if view.traitCollection.userInterfaceIdiom == .phone {
            orientation = canRotatePhone && !followsDeviceOrientation ? preferredOrientation : nil
        } else {
            orientation = fillsDisplay ? .landscape : nil
        }
        if orientation != nil, restoredOrientation == nil {
            restoredOrientation = UIInterfaceOrientationMask(rawValue: 1 << scene.interfaceOrientationCompat.rawValue)
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        }
        let requested = SessionOrientation.update(scene, to: orientation) { [weak self] in
            self?.rotationRefused(in: scene)
        }
        let current = UIInterfaceOrientationMask(rawValue: 1 << scene.interfaceOrientationCompat.rawValue)
        awaitsRotation = (requested || awaitsRotation) && orientation.map { !$0.contains(current) } ?? false
    }

    private func rotationRefused(in scene: UIWindowScene) {
        guard awaitsRotation, scene === self.scene else { return }
        var responder = view.next
        while let current = responder, !(current is UIViewController) {
            responder = current.next
        }
        if #available(iOS 16, *), let transition = (responder as? UIViewController)?.transitionCoordinator,
            transition.animate(alongsideTransition: nil, completion: { [weak self] _ in
                guard let self, self.awaitsRotation, scene === self.scene else { return }
                SessionOrientation.request(scene, to: SessionOrientation.supportedOrientations(for: scene)) { [weak self] in
                    self?.rotationRefused(in: scene)
                }
            })
        {
            return
        }
        awaitsRotation = false
        geometryDidChange()
    }
}

enum SessionOrientation {
    private static let lockedScenes = NSMapTable<UIWindowScene, NSNumber>.weakToStrongObjects()

    static func supportedOrientations(for scene: UIWindowScene?) -> UIInterfaceOrientationMask {
        if let scene {
            // The Duo can present a laptop panel in portraitUpsideDown. UIKit's keyboard needs that orientation too.
            if scene.windows.contains(where: { $0.sessionLaptopViewportHeight != nil }) { return .all }
            if let locked = lockedScenes.object(forKey: scene) {
                return UIInterfaceOrientationMask(rawValue: locked.uintValue)
            }
        }
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    @discardableResult
    static func update(
        _ scene: UIWindowScene, to orientation: UIInterfaceOrientationMask?, refused: @escaping @MainActor @Sendable () -> Void = {}
    ) -> Bool {
        guard lockedScenes.object(forKey: scene)?.uintValue != orientation?.rawValue else { return false }
        if let orientation {
            lockedScenes.setObject(NSNumber(value: orientation.rawValue), forKey: scene)
        } else {
            lockedScenes.removeObject(forKey: scene)
        }
        guard #available(iOS 16, *) else {
            UIViewController.attemptRotationToDeviceOrientation()
            return false
        }
        invalidateSupportedOrientations(in: scene)
        guard let orientation else { return false }
        request(scene, to: orientation, refused: refused)
        return true
    }

    static func laptopLayoutDidChange(in scene: UIWindowScene, active: Bool) {
        guard #available(iOS 27.1, *) else { return }
        invalidateSupportedOrientations(in: scene)
        if active {
            scene.requestGeometryUpdate(.iOS())
        }
    }

    @available(iOS 16, *)
    private static func invalidateSupportedOrientations(in scene: UIWindowScene) {
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
    }

    @available(iOS 16, *)
    static func request(_ scene: UIWindowScene, to orientation: UIInterfaceOrientationMask, refused: @escaping @MainActor @Sendable () -> Void) {
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation)) { _ in
            Task { @MainActor in refused() }
        }
    }
}

extension UIWindow {
    var sessionLaptopViewportHeight: CGFloat? {
        guard #available(iOS 27.1, *), coversSessionDisplay else { return nil }
        let area = bounds
        let minimumPanelHeight: CGFloat = 120
        let hinge = reservedRegions(kind: .division).map(\.frame).first {
            $0.width > $0.height && $0.minX <= area.minX + 1 && $0.maxX >= area.maxX - 1
                && $0.minY - area.minY >= minimumPanelHeight && area.maxY - $0.maxY >= minimumPanelHeight
        }
        return hinge.map { ($0.minY - area.minY).rounded(.down) }
    }

    var coversSessionDisplay: Bool {
        guard let screen = windowScene?.screen else { return false }
        let display = convert(screen.bounds, from: screen.coordinateSpace)
        return abs(bounds.minX - display.minX) < 1 && abs(bounds.minY - display.minY) < 1
            && abs(bounds.maxX - display.maxX) < 1 && abs(bounds.maxY - display.maxY) < 1
    }
}

extension UIWindowScene {
    fileprivate var interfaceOrientationCompat: UIInterfaceOrientation {
        if #available(iOS 16, *) {
            effectiveGeometry.interfaceOrientation
        } else {
            interfaceOrientation
        }
    }

    fileprivate var isInteractivelyResizingCompat: Bool {
        if #available(iOS 26, *) {
            effectiveGeometry.isInteractivelyResizing
        } else {
            false
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        SessionOrientation.supportedOrientations(for: window?.windowScene)
    }
}
#endif
