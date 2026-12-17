import SwiftUI
import SwiftData
import PhotosUI

/// Create (`plant == nil`) or edit a plant.
struct PlantFormView: View {
    let plant: Plant?
    /// Code from a scanned label without a plant; used if it is still free.
    var presetCode: PlantCode? = nil
    /// Prefills a new plant grown from a cutting (parent, species, name, date).
    var cutting: CuttingSource? = nil
    /// Requested home of a new plant; `nil` uses the personal home.
    var initialHome: Home? = nil
    /// Called after a new plant was inserted.
    var onCreate: (Plant) -> Void = { _ in }

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Plant.name) private var allPlants: [Plant]
    @Query(sort: \Home.createdAt) private var homes: [Home]

    @State private var code = ""
    @State private var name = ""
    @State private var species = ""
    @State private var hasAcquiredDate = false
    @State private var acquiredDate = Date.now
    @State private var parent: Plant?
    @State private var reminderEnabled = false
    @State private var wateringIntervalDays = 7
    @State private var notes = ""
    @State private var photoData: Data?
    @State private var photoItem: PhotosPickerItem?
    @State private var isProcessingPhoto = false
    @State private var errorMessage: String?
    @State private var didLoad = false
    @State private var notificationsDenied = false
    @State private var home: Home?
    /// The requested home if no plants can be added to it; another one has to be chosen.
    @State private var unavailableHome: Home?
    @State private var isConfirmingMove = false
    @FocusState private var isSpeciesFocused: Bool
    @Environment(\.openURL) private var openURL

    private var isNew: Bool { plant == nil }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && !code.isEmpty && !isProcessingPhoto && (!isNew || home != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                // For a new plant first, so it is clear where it will be created.
                if isNew && (homeChoices.count > 1 || unavailableHome != nil || home == nil) {
                    homeSection
                }
                photoSection
                detailsSection
                if !isNew && homeChoices.count > 1 {
                    homeSection
                }
                acquiredSection
                parentSection
                reminderSection
                Section("Notes") {
                    TextField("Notes", text: $notes, axis: .vertical)
                        .lineLimit(3...8)
                }
            }
            .navigationTitle(isNew ? "New plant" : "Edit plant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: confirmAndSave)
                        .disabled(!canSave)
                }
            }
            .confirmationDialog(
                Text("Move to \(home?.displayName ?? "")?"),
                isPresented: $isConfirmingMove,
                titleVisibility: .visible
            ) {
                Button("Move plant", action: save)
            } message: {
                Text("The plant moves with all its entries and photos. Everyone with access to this home can see it.")
            }
            .onAppear(perform: loadIfNeeded)
            .onChange(of: photoItem) { _, item in
                Task { await loadPhoto(from: item) }
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: errorMessage ?? "")
            }
        }
    }

    // MARK: - Sections

    private var photoSection: some View {
        let hasPhoto = photoData != nil
        return Section {
            HStack(spacing: 16) {
                PlantPhotoView(data: photoData, pointSize: 88, cornerRadius: 16)
                    .frame(width: 88, height: 88)
                    .overlay {
                        if isProcessingPhoto {
                            ProgressView()
                        }
                    }
                // Several buttons share one form row: without `.borderless`, a tap anywhere in the
                // row triggers all of them (photo library and camera would open together).
                VStack(alignment: .leading, spacing: 8) {
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label(hasPhoto ? "Change photo" : "Choose photo", systemImage: "photo")
                    }
                    .buttonStyle(.borderless)
                    if CameraPicker.isAvailable {
                        Button {
                            CameraPicker.present { image in
                                Task { await loadPhoto(from: image) }
                            }
                        } label: {
                            Label("Take photo", systemImage: "camera")
                        }
                        .buttonStyle(.borderless)
                    }
                    if photoData != nil {
                        Button("Remove photo", role: .destructive) {
                            photoData = nil
                            photoItem = nil
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private var detailsSection: some View {
        Section {
            LabeledContent("Code") {
                if code.isEmpty {
                    ProgressView()
                } else {
                    CodeChip(code: code, font: .body)
                }
            }
            TextField("Name", text: $name)
                .textInputAutocapitalization(.words)
            TextField("Species", text: $species)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .focused($isSpeciesFocused)
            if isSpeciesFocused && !speciesSuggestions.isEmpty {
                SuggestionChips(suggestions: speciesSuggestions) { suggestion in
                    species = suggestion
                    isSpeciesFocused = false
                }
            }
        } footer: {
            if isNew {
                Text("The code is generated automatically and printed on the plant's QR label.")
            }
        }
    }

    private var homeSection: some View {
        Section {
            Picker("Home", selection: $home) {
                if home == nil {
                    Text("Choose…").tag(Home?.none)
                }
                ForEach(homeChoices) { choice in
                    Text(choice.displayName).tag(Optional(choice))
                }
            }
        } footer: {
            if let unavailableHome, home == nil {
                Text("You can't add plants to “\(unavailableHome.displayName)”. Choose another home.")
            } else if !isNew && home != plant?.home {
                Text("The plant moves with all its entries and photos.")
            }
        }
    }

    /// For a new plant: all editable homes. For an existing plant: its home plus the homes it can move to.
    private var homeChoices: [Home] {
        let sorted = homes.sorted { lhs, rhs in
            if lhs.isOwnedByMe != rhs.isOwnedByMe { return lhs.isOwnedByMe }
            if lhs.isPersonal != rhs.isPersonal { return lhs.isPersonal }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        if let plant {
            return HomeRules.moveTargets(for: plant.home, among: sorted)
        }
        return sorted.filter { $0.canEdit() }
    }

    private var acquiredSection: some View {
        Section {
            Toggle("Purchase date known", isOn: $hasAcquiredDate.animation())
            if hasAcquiredDate {
                DatePicker("Bought on", selection: $acquiredDate, in: ...Date.now, displayedComponents: .date)
            }
        }
    }

    private var parentSection: some View {
        Section {
            Picker("Parent plant", selection: $parent) {
                Text("None").tag(Plant?.none)
                ForEach(parentCandidates) { candidate in
                    Text(verbatim: "\(candidate.name) (\(candidate.code))").tag(Optional(candidate))
                }
            }
        } footer: {
            Text("Set this if the plant was grown from a cutting of another plant.")
        }
    }

    private var reminderSection: some View {
        Section {
            Toggle("Watering reminder", isOn: $reminderEnabled.animation())
            if reminderEnabled {
                Stepper(value: $wateringIntervalDays, in: 1...60) {
                    Text("Every ^[\(wateringIntervalDays) day](inflect: true)")
                }
            }
        } footer: {
            if reminderEnabled && notificationsDenied {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Notifications are turned off for Blattify, so no reminder will be shown. The plant is still marked when it needs water.")
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .font(.footnote.weight(.semibold))
                }
            }
        }
        .onChange(of: reminderEnabled) { _, isEnabled in
            // Ask for notification permission only when the user switches a reminder on.
            guard isEnabled, didLoad else { return }
            Task {
                await ReminderScheduler.requestAuthorizationIfNeeded()
                notificationsDenied = await ReminderScheduler.isDenied()
            }
        }
        .task {
            notificationsDenied = await ReminderScheduler.isDenied()
        }
    }

    // MARK: - Data

    /// Distinct species of other plants matching the current input.
    private var speciesSuggestions: [String] {
        let known = Set(allPlants.map(\.species).filter { !$0.isEmpty })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return SuggestionChips.matches(for: species, in: known)
    }

    /// All plants except this one and its descendants (prevents cycles).
    private var parentCandidates: [Plant] {
        guard let plant else { return allPlants }
        return allPlants.filter { !$0.isSelfOrDescendant(of: plant) }
    }

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        if let plant {
            code = plant.code
            name = plant.name
            species = plant.species
            hasAcquiredDate = plant.acquiredDate != nil
            acquiredDate = plant.acquiredDate ?? .now
            parent = plant.parent
            reminderEnabled = plant.wateringIntervalDays != nil
            wateringIntervalDays = plant.wateringIntervalDays ?? 7
            notes = plant.notes
            photoData = plant.profilePhoto
            home = plant.home
        } else {
            home = HomeRules.homeForNewPlant(requested: initialHome, homes: homes)
            unavailableHome = home == nil ? initialHome : nil
            do {
                let usedCodes = try modelContext.usedPlantCodes()
                if let presetCode, !usedCodes.contains(presetCode.rawValue) {
                    code = presetCode.rawValue
                } else {
                    code = try PlantCode.generate(excluding: usedCodes).rawValue
                }
            } catch {
                errorMessage = String(localized: "No free plant code could be generated.")
            }
            if let cutting {
                parent = cutting.parent
                species = cutting.parent.species
                name = String(localized: "\(cutting.parent.name) (cutting)")
                hasAcquiredDate = true
                acquiredDate = min(cutting.event.date, .now)
            }
        }
    }

    private func loadPhoto(from item: PhotosPickerItem?) async {
        guard let item else { return }
        isProcessingPhoto = true
        defer { isProcessingPhoto = false }
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let jpeg = await ImageProcessing.preparedJPEG(from: data) else {
                errorMessage = String(localized: "The photo could not be loaded.")
                return
            }
            photoData = jpeg
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadPhoto(from image: UIImage) async {
        isProcessingPhoto = true
        defer { isProcessingPhoto = false }
        guard let jpeg = await ImageProcessing.preparedJPEG(from: image) else {
            errorMessage = String(localized: "The photo could not be loaded.")
            return
        }
        photoData = jpeg
        photoItem = nil
    }

    /// Moving an existing plant into a home other people can see needs a confirmation.
    private func confirmAndSave() {
        if let plant, let home, home != plant.home, HomeRules.isVisibleToOthers(home) {
            isConfirmingMove = true
        } else {
            save()
        }
    }

    private func save() {
        if isNew, let home, !homes.contains(home) || !home.canEdit() {
            // Access ended or the home was deleted while the form was open.
            unavailableHome = homes.contains(home) ? home : nil
            self.home = nil
            errorMessage = String(localized: "You can no longer add plants to this home. Choose another one.")
            return
        }
        let target = plant ?? Plant(code: code, name: trimmedName)
        target.name = trimmedName
        target.species = species.trimmingCharacters(in: .whitespacesAndNewlines)
        target.acquiredDate = hasAcquiredDate ? acquiredDate : nil
        target.parent = parent
        target.wateringIntervalDays = reminderEnabled ? wateringIntervalDays : nil
        target.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        target.profilePhoto = photoData

        if isNew {
            modelContext.insert(target)
            target.home = home
            cutting?.event.resultingPlantID = target.id
        } else if let home, home != target.home, HomeRules.canMove(from: target.home, to: home) {
            target.home = home
        }
        do {
            try modelContext.save()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if isNew {
            onCreate(target)
        }
        dismiss()
    }
}

#Preview("New") {
    PlantFormView(plant: nil)
        .modelContainer(SampleData.makePreviewContainer())
}
