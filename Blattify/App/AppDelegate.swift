import CloudKit
import UIKit

/// Receives accepted CloudKit share invitations. SwiftUI has no API for this, so the app uses a
/// scene delegate that forwards the metadata to `ShareInvitations`.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        // The app was launched by tapping an invitation.
        if let metadata = connectionOptions.cloudKitShareMetadata {
            ShareInvitations.shared.pending = metadata
        }
    }

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith cloudKitShareMetadata: CKShare.Metadata) {
        ShareInvitations.shared.pending = cloudKitShareMetadata
    }
}

/// Hands accepted invitations from the scene delegate to SwiftUI.
@Observable
final class ShareInvitations {
    static let shared = ShareInvitations()
    var pending: CKShare.Metadata?
}
