import UIKit

/// Takes a single photo with the camera (`UIImagePickerController`).
///
/// The picker is presented directly with UIKit on top of the current screen instead of a SwiftUI
/// `fullScreenCover`: covers attached inside forms are torn down when the form updates, which
/// closed the camera right after it opened.
enum CameraPicker {
    static var isAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    /// Keeps the delegate alive while the camera is shown (the picker's delegate is weak).
    private static var current: Coordinator?

    static func present(onImage: @escaping (UIImage) -> Void) {
        guard isAvailable, let presenter = topViewController() else { return }
        let coordinator = Coordinator(onImage: onImage)
        current = coordinator

        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = coordinator
        picker.modalPresentationStyle = .fullScreen
        presenter.present(picker, animated: true)
    }

    /// The view controller currently on top (forms are presented as sheets).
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

    private final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onImage: (UIImage) -> Void

        init(onImage: @escaping (UIImage) -> Void) {
            self.onImage = onImage
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let image = info[.originalImage] as? UIImage
            picker.dismiss(animated: true) {
                if let image {
                    self.onImage(image)
                }
                CameraPicker.current = nil
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true) {
                CameraPicker.current = nil
            }
        }
    }
}
