import UIKit

/// Controls the supported interface orientation of the app.
/// Default is portrait-only everywhere; the Lyrics screen unlocks landscape.
enum OrientationManager {
    static func unlockLandscape() {
        AppDelegate.orientationMask = .allButUpsideDown
        apply(.allButUpsideDown)
    }

    static func lockPortrait() {
        AppDelegate.orientationMask = .portrait
        apply(.portrait)
    }

    private static func apply(_ mask: UIInterfaceOrientationMask) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first else { return }
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            window.rootViewController?.setNeedsStatusBarAppearanceUpdate()
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }
}
