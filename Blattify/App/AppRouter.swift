import SwiftUI
import SwiftData

/// Destinations in the main navigation stack.
enum Route: Hashable {
    case plant(Plant)
    case history(Plant)
    case archive
    case settings
    case homes
    case home(Home)

    /// The plant shown by this route, if any.
    var plant: Plant? {
        switch self {
        case .plant(let plant), .history(let plant): plant
        case .archive, .settings, .homes, .home: nil
        }
    }
}

/// The parent plant and cutting event a new plant is grown from.
struct CuttingSource {
    let parent: Plant
    let event: PlantEvent
}

/// Request to show the new-plant form, optionally with a code from a scanned label
/// or prefilled from a cutting.
struct NewPlantRequest: Identifiable {
    let id = UUID()
    var presetCode: PlantCode?
    var cutting: CuttingSource?
    /// Home the plant should be created in; `nil` uses the personal home. If the user can't edit it,
    /// the form asks for another one.
    var home: Home?
}

/// A backup that was read, but has plants without a home while the selected home can't be edited.
/// The user chooses a home before anything is imported.
struct ImportHomeRequest: Identifiable {
    let id = UUID()
    let snapshot: BackupSnapshot
    let unavailableHome: Home
}

/// Owns navigation and app-wide presentations so plants can be opened from anywhere
/// (code entry, scanner, deep links) and the QR label can follow plant creation.
@Observable
final class AppRouter {
    var path: [Route] = []
    var newPlantRequest: NewPlantRequest?
    var labelPlant: Plant?
    var isScanning = false
    /// A scanned or linked code that belongs to no plant; shown as an alert.
    var unknownCode: PlantCode?
    /// Error from an app-wide action (e.g. deleting a plant after leaving its screen).
    var errorMessage: String?
    /// A backup file waiting for the user's confirmation to import.
    var importCandidate: URL?
    var isImporting = false
    var importSummary: ImportSummary?
    /// Asks for the home of an imported backup's plants.
    var importHomeRequest: ImportHomeRequest?

    /// The home shown in the plant list (persisted).
    var selectedHomeID: UUID? {
        didSet {
            defaults.set(selectedHomeID?.uuidString, forKey: Self.selectedHomeKey)
        }
    }
    /// The currently shown home, kept up to date by the plant list.
    var selectedHome: Home?
    /// Most recently selected homes, newest first (persisted), for quick switching.
    private(set) var recentHomeIDs: [UUID] {
        didSet {
            defaults.set(recentHomeIDs.map(\.uuidString), forKey: Self.recentHomesKey)
        }
    }
    /// Set when opening a plant switched to another home; shown as a short notice.
    var homeSwitchNotice: String?

    /// Plant created in the form; its QR label opens once the form sheet is dismissed.
    private var createdPlant: Plant?
    /// Result of an import after choosing a home; shown once the home sheet is dismissed.
    private var finishedImport: Result<ImportSummary, any Error>?
    /// Code recognized by the scanner; handled once the scanner is dismissed.
    private var scannedCode: PlantCode?
    @ObservationIgnored private let defaults: UserDefaults
    private static let selectedHomeKey = "selectedHomeID"
    private static let recentHomesKey = "recentHomeIDs"
    static let recentHomesLimit = 3

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedHomeID = defaults.string(forKey: Self.selectedHomeKey).flatMap(UUID.init(uuidString:))
        recentHomeIDs = (defaults.stringArray(forKey: Self.recentHomesKey) ?? []).compactMap(UUID.init(uuidString:))
    }

    func selectHome(_ home: Home) {
        selectedHomeID = home.id
        selectedHome = home
        recentHomeIDs = Self.updatedRecents(recentHomeIDs, selecting: home.id)
    }

    /// Moves `id` to the front and keeps the list short.
    static func updatedRecents(_ recents: [UUID], selecting id: UUID) -> [UUID] {
        Array(([id] + recents.filter { $0 != id }).prefix(recentHomesLimit))
    }

    /// Shows the plant's profile as the only screen above the home list,
    /// switching to the plant's home so going back shows its list. A switch is announced.
    func showPlant(_ plant: Plant) {
        followHome(of: plant)
        path = [.plant(plant)]
    }

    /// Called when a plant's profile appears (also for parent/cutting links and going back):
    /// if the plant lives in another home, that home becomes the selected one and the switch is announced.
    func followHome(of plant: Plant) {
        guard let home = plant.home, home.id != selectedHomeID else { return }
        let isFirstSelection = selectedHome == nil
        selectHome(home)
        if !isFirstSelection {
            homeSwitchNotice = home.displayName
        }
    }

    /// New plants go into the selected home.
    func createPlant(presetCode: PlantCode? = nil) {
        newPlantRequest = NewPlantRequest(presetCode: presetCode, home: selectedHome)
    }

    /// Opens the new-plant form prefilled from a cutting of `parent`, in the parent's home.
    func createPlant(fromCutting event: PlantEvent, of parent: Plant) {
        newPlantRequest = NewPlantRequest(cutting: CuttingSource(parent: parent, event: event), home: parent.home)
    }

    /// Leaves all screens showing `plant`, then deletes it once the navigation animation is done
    /// (a view must not render a model that was already deleted).
    func deletePermanently(_ plant: Plant, in modelContext: ModelContext) {
        removeRoutes(for: plant)
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            do {
                try modelContext.deletePermanently(plant)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Imports a backup: copies it out of the (possibly security-scoped) location, reads it in the
    /// background and merges it on the main actor. Shows a summary or an error afterwards.
    /// Plants without a home in the backup go into the selected home; if it can't be edited, the user
    /// is asked for another one first.
    func importBackup(from url: URL, into modelContext: ModelContext) async {
        isImporting = true
        defer { isImporting = false }

        let fileManager = FileManager.default
        let copy = fileManager.temporaryDirectory.appending(path: "BlattifyImport-\(UUID().uuidString).blattify")
        defer { try? fileManager.removeItem(at: copy) }

        do {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }
            try fileManager.copyItem(at: url, to: copy)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        do {
            let snapshot = try await BackupImporter.readArchive(at: copy)
            let home = selectedHome.flatMap { $0.canEdit() ? $0 : nil }
            if home == nil, let selectedHome, try BackupImporter.needsHome(snapshot, in: modelContext) {
                importHomeRequest = ImportHomeRequest(snapshot: snapshot, unavailableHome: selectedHome)
                return
            }
            importSummary = try BackupImporter.merge(snapshot, into: modelContext, home: home)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Imports the waiting backup into `home`. If the home can't be edited anymore, the request stays
    /// open so the user can choose another one.
    func importWaitingBackup(into home: Home, in modelContext: ModelContext) {
        guard let request = importHomeRequest, home.canEdit() else { return }
        finishedImport = Result { try BackupImporter.merge(request.snapshot, into: modelContext, home: home) }
        importHomeRequest = nil
    }

    /// Called when the home sheet is gone; presenting the summary earlier would be ignored.
    func importHomeSheetDismissed() {
        switch finishedImport {
        case .success(let summary): importSummary = summary
        case .failure(let error): errorMessage = error.localizedDescription
        case nil: break
        }
        finishedImport = nil
    }

    /// Removes screens showing `plant` (before it is deleted).
    func removeRoutes(for plant: Plant) {
        path.removeAll { $0.plant == plant }
        if labelPlant == plant {
            labelPlant = nil
        }
    }

    /// Called by the form after saving a new plant.
    func didCreate(_ plant: Plant) {
        createdPlant = plant
        showPlant(plant)
    }

    /// Called when the new-plant sheet is gone; presenting the label earlier would be ignored.
    func newPlantSheetDismissed() {
        labelPlant = createdPlant
        createdPlant = nil
    }

    func didScan(_ code: PlantCode) {
        scannedCode = code
        isScanning = false
    }

    /// Called when the scanner cover is gone, so a possible "unknown code" alert can be shown.
    func scannerDismissed(in modelContext: ModelContext) {
        guard let code = scannedCode else { return }
        scannedCode = nil
        open(code, in: modelContext)
    }

    /// Opens the plant with `code` in any home, or reports it as unknown.
    /// With several matches (sync collision or same code in homes of different owners) a plant in
    /// the selected home is preferred, otherwise the oldest one is opened.
    func open(_ code: PlantCode, in modelContext: ModelContext) {
        let matches = (try? modelContext.plants(withCode: code.rawValue)) ?? []
        let inSelectedHome = matches.filter { $0.home?.id == selectedHomeID }
        let candidates = inSelectedHome.isEmpty ? matches : inSelectedHome
        if let plant = candidates.min(by: { $0.createdAt < $1.createdAt }) {
            showPlant(plant)
        } else {
            unknownCode = code
        }
    }

    /// Opens the plant with `id` (e.g. from a tapped notification) and closes presentations.
    func open(plantID id: UUID, in modelContext: ModelContext) {
        let descriptor = FetchDescriptor<Plant>(predicate: #Predicate { $0.id == id })
        guard let plant = try? modelContext.fetch(descriptor).first else { return }
        isScanning = false
        labelPlant = nil
        newPlantRequest = nil
        showPlant(plant)
    }

    /// Handles `blattify://plant/XX-XX` links (e.g. from the system Camera app).
    func handle(_ url: URL, in modelContext: ModelContext) {
        // A .blattify file opened from Files, Mail or AirDrop.
        if url.isFileURL {
            if url.pathExtension.lowercased() == "blattify" {
                importCandidate = url
            }
            return
        }
        guard let code = PlantCode(url: url) else { return }
        // Close presentations so the plant becomes visible.
        isScanning = false
        labelPlant = nil
        newPlantRequest = nil
        open(code, in: modelContext)
    }
}
