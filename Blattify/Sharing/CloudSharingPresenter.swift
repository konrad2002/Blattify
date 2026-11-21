import CloudKit
import UIKit

/// Presents the system's CloudKit sharing screen (`UICloudSharingController`) for an already
/// saved share: invite people via Messages, Mail etc., see and manage participants.
final class CloudSharingPresenter: NSObject, UICloudSharingControllerDelegate {
    private let title: String
    private let onSave: (CKShare) -> Void
    private let onStop: () -> Void
    private let onError: (Error) -> Void
    /// Keeps the presenter alive while the controller is shown (the delegate is weak).
    private static var current: CloudSharingPresenter?

    private init(title: String, onSave: @escaping (CKShare) -> Void, onStop: @escaping () -> Void,
                 onError: @escaping (Error) -> Void) {
        self.title = title
        self.onSave = onSave
        self.onStop = onStop
        self.onError = onError
    }

    /// - Parameter permission: The permission offered for new participants.
    static func present(share: CKShare, container: CKContainer, title: String,
                        permission: CKShare.ParticipantPermission,
                        onSave: @escaping (CKShare) -> Void, onStop: @escaping () -> Void,
                        onError: @escaping (Error) -> Void) {
        guard let presenter = topViewController() else { return }
        let delegate = CloudSharingPresenter(title: title, onSave: onSave, onStop: onStop, onError: onError)
        current = delegate

        let controller = UICloudSharingController(share: share, container: container)
        controller.delegate = delegate
        controller.availablePermissions = [.allowPrivate, permission == .readWrite ? .allowReadWrite : .allowReadOnly]
        controller.popoverPresentationController?.sourceView = presenter.view
        presenter.present(controller, animated: true)
    }

    /// The view controller currently on top (the invite sheet itself is presented modally).
    private static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    // MARK: - UICloudSharingControllerDelegate

    func itemTitle(for csc: UICloudSharingController) -> String? {
        title
    }

    func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: any Error) {
        onError(error)
    }

    func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) {
        if let share = csc.share {
            onSave(share)
        }
    }

    func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) {
        onStop()
        Self.current = nil
    }
}
