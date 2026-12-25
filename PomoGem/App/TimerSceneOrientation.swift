import UIKit

@MainActor
final class PomoGemAppDelegate: NSObject, UIApplicationDelegate {
    // A live switcher gesture can display the jar, records and achievement
    // text before backgrounding. Cover only this scene and keep the current
    // hierarchy, timer orientation and deadlines intact until reactivation.
    private final class ActivityPreviewCover: UILabel {}

    override init() {
        super.init()
        let center = NotificationCenter.default
        for name in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(hideActivityPreview), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(restoreActivityPreview),
                           name: UIScene.didActivateNotification, object: nil)
    }

    @objc private func hideActivityPreview(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene else { return }
        Self.cover(scene.windows)
    }

    @objc private func restoreActivityPreview(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene else { return }
        Self.restore(scene.windows)
    }

    static func cover(_ windows: [UIWindow]) {
        for window in windows where !window.isHidden && window.windowLevel == .normal {
            let existing = window.subviews.first { $0 is ActivityPreviewCover }
            let label = existing as? ActivityPreviewCover ?? ActivityPreviewCover()
            label.text = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "PomoGem"
            label.font = .preferredFont(forTextStyle: .headline)
            label.textAlignment = .center
            label.textColor = .label
            label.backgroundColor = .systemBackground
            label.frame = window.bounds
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            label.accessibilityElementsHidden = true
            label.isUserInteractionEnabled = false
            window.addSubview(label)
        }
    }

    static func restore(_ windows: [UIWindow]) {
        for window in windows {
            for label in window.subviews where label is ActivityPreviewCover {
                label.removeFromSuperview()
            }
        }
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        guard let scene = window?.windowScene else { return .portrait }
        return TimerSceneOrientation.shared.supportedOrientations(for: scene)
    }
}

/// Scope the orientation override to the presenting scene and timer instance.
/// Inactive scenes retain it so Control Center uses the same system geometry.
@MainActor
final class TimerSceneOrientation {
    static let shared = TimerSceneOrientation()

    private struct Request {
        weak var owner: TimerOrientationController?
        let mask: UIInterfaceOrientationMask
    }

    private var requests: [String: Request] = [:]

    func supportedOrientations(for scene: UIWindowScene) -> UIInterfaceOrientationMask {
        guard let request = requests[scene.session.persistentIdentifier], request.owner != nil else {
            return .portrait
        }
        return request.mask
    }

    func isOwner(_ owner: TimerOrientationController, of scene: UIWindowScene) -> Bool {
        requests[scene.session.persistentIdentifier]?.owner === owner
    }

    func claim(_ scene: UIWindowScene, owner: TimerOrientationController, mask: UIInterfaceOrientationMask) {
        requests[scene.session.persistentIdentifier] = Request(owner: owner, mask: mask)
        invalidateControllers(in: scene)
    }

    func release(_ scene: UIWindowScene, owner: TimerOrientationController) {
        guard isOwner(owner, of: scene) else { return }
        requests.removeValue(forKey: scene.session.persistentIdentifier)
        // Normal exits already restored portrait under the timer's opaque
        // cover. This remains a fallback for an externally removed hierarchy;
        // a replacement timer may claim the scene before it reaches UIKit.
        DispatchQueue.main.async { [weak self, weak scene] in
            guard let self, let scene,
                  self.requests[scene.session.persistentIdentifier] == nil else { return }
            self.invalidateControllers(in: scene)
            if scene.effectiveGeometry.interfaceOrientation != .portrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        }
    }

    private func invalidateControllers(in scene: UIWindowScene) {
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
        }
    }
}
