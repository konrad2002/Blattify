import Foundation
import Network

/// Observes whether the device is online.
@Observable
final class NetworkMonitor {
    private(set) var isOnline = true
    @ObservationIgnored private var task: Task<Void, Never>?

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            for await path in NWPathMonitor() {
                self?.isOnline = path.status == .satisfied
            }
        }
    }
}
