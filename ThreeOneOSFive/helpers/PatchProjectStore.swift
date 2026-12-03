import Foundation

struct PatchStoreAlert: Identifiable {
    let id = UUID()
    let titleKey: String
    let messageKey: String
    var messageArgument: String?

    init(titleKey: String, messageKey: String, messageArgument: String? = nil) {
        self.titleKey = titleKey
        self.messageKey = messageKey
        self.messageArgument = messageArgument
    }

    func message(language: AppLanguage) -> String {
        if let messageArgument {
            return language.text(messageKey, messageArgument)
        }
        return language.text(messageKey)
    }
}

@MainActor
final class PatchProjectStore: ObservableObject {
    @Published private(set) var items: [PatchLibraryItem] = []
    @Published private(set) var isBusy = false
    @Published var passwordRequest: PatchPasswordRequest?
    @Published var alert: PatchStoreAlert?
    @Published var unlockErrorKey: String?
    @Published private(set) var pinnedPatchStatuses: [PatchPinnedPatchStatus] = []
    @Published private(set) var isApplyingPinnedPatch = false
    // Kept as a permanently false compatibility value for the existing root view.
    var autoApplyNoticeVisible: Bool { false }

    private struct PendingUnlock {
        let data: Data
        let summary: PatchPackageSummary
        let existingURL: URL?
        let origin: PatchPackageOrigin?
    }

    private var pendingUnlock: PendingUnlock?

    init() {
        isBusy = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let loadedItems = PatchProjectLibrary.load()
            await self?.finishInitialLoad(loadedItems)
        }
    }

    func reload() {
        items = PatchProjectLibrary.load()
    }

    private func finishInitialLoad(_ loadedItems: [PatchLibraryItem]) {
        items = loadedItems
        isBusy = false
        pinnedPatchStatuses = loadedItems
            .filter { PatchPinPreferences.isPinned($0.id) }
            .map {
                PatchPinnedPatchStatus(
                    projectID: $0.id,
                    projectName: $0.project?.name ?? $0.packageURL.deletingPathExtension().lastPathComponent,
                    state: .ready,
                    progress: 0,
                    message: nil,
                    recovery: nil
                )
            }
    }

    // Legacy lifecycle callback is intentionally inert: pinned patches never run on launch/resume.
    func setAutomaticApplyReady(_ ready: Bool) {}

    var pinnedItems: [PatchLibraryItem] {
        items.filter { PatchPinPreferences.isPinned($0.id) }
    }

    func isPinned(_ projectID: UUID) -> Bool {
        PatchPinPreferences.isPinned(projectID)
    }

    func pinnedStatus(for projectID: UUID) -> PatchPinnedPatchStatus {
        pinnedPatchStatuses.first(where: { $0.projectID == projectID })
            ?? PatchPinnedPatchStatus(
                projectID: projectID,
                projectName: items.first(where: { $0.id == projectID })?.project?.name ?? "Patch",
                state: .ready,
                progress: 0,
                message: nil,
                recovery: nil
            )
    }

    func setPinned(_ pinned: Bool, projectID: UUID) {
        PatchPinPreferences.setPinned(pinned, for: projectID)
        if pinned, let item = items.first(where: { $0.id == projectID }) {
            if !pinnedPatchStatuses.contains(where: { $0.projectID == projectID }) {
                pinnedPatchStatuses.append(
                    PatchPinnedPatchStatus(
                        projectID: projectID,
                        projectName: item.project?.name ?? item.packageURL.deletingPathExtension().lastPathComponent,
                        state: .ready,
                        progress: 0,
                        message: nil,
                        recovery: nil
                    )
                )
            }
        } else {
            pinnedPatchStatuses.removeAll { $0.projectID == projectID }
        }
    }

    func unpinPatch(projectID: UUID) {
        setPinned(false, projectID: projectID)
    }

    func applyPinnedPatch(projectID: UUID) {
        guard isPinned(projectID) else { return }
        performPatchApplication(projectID: projectID, replaceActiveReceipt: true, completion: nil)
    }

    func applyInstalledPatch(
        projectID: UUID,
        completion: @escaping (PatchPackageError?, Bool) -> Void
    ) {
        performPatchApplication(
            projectID: projectID,
            replaceActiveReceipt: false,
            completion: completion
        )
    }

    private func performPatchApplication(
        projectID: UUID,
        replaceActiveReceipt: Bool,
        completion: ((PatchPackageError?, Bool) -> Void)?
    ) {
        guard !isApplyingPinnedPatch,
              let item = items.first(where: { $0.id == projectID }),
              let baseProject = item.project else { return }

        isApplyingPinnedPatch = true
        updatePinnedStatus(projectID, state: .applying, progress: 0, message: nil, recovery: nil)

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let project = item.summary.schemaVersion >= 2 && item.canInspectContents
                    ? try PatchProjectLibrary.synchronizeWorkspace(item: item)
                    : baseProject
                if replaceActiveReceipt,
                   let receipt = DevicePatchService.latestReceipt(projectID: projectID) {
                    try DevicePatchService.restore(receipt: receipt, allowChangedTargets: true)
                }
                _ = try DevicePatchService.apply(
                    project: project,
                    progress: { index, total in
                        let value = total > 0 ? Double(index + 1) / Double(total) : 1
                        Task { @MainActor [weak self] in
                            self?.updatePinnedStatus(
                                projectID,
                                state: .applying,
                                progress: value,
                                message: nil,
                                recovery: nil
                            )
                        }
                    }
                )
                await self?.finishPinnedApplication(
                    projectID: projectID, error: nil, recovery: nil, completion: completion
                )
            } catch let error as PatchPackageError {
                let recovery = await Self.recoverImportedOriginal(item: item)
                await self?.finishPinnedApplication(
                    projectID: projectID, error: error, recovery: recovery, completion: completion
                )
            } catch {
                let recovery = await Self.recoverImportedOriginal(item: item)
                await self?.finishPinnedApplication(
                    projectID: projectID, error: .applyFailed, recovery: recovery, completion: completion
                )
            }
        }
    }

    private nonisolated static func recoverImportedOriginal(
        item: PatchLibraryItem
    ) async -> PatchPinnedRecoveryState {
        do {
            return try PatchProjectLibrary.restoreImportedOriginal(for: item)
                ? .restoredFromBackup
                : .backupUnavailable
        } catch {
            log("patch: original package recovery failed for \\(item.id.uuidString): \\(error.localizedDescription)")
            return .backupRestoreFailed
        }
    }

    private func updatePinnedStatus(
        _ projectID: UUID,
        state: PatchPinnedPatchState,
        progress: Double,
        message: String?,
        recovery: PatchPinnedRecoveryState?
    ) {
        guard let item = items.first(where: { $0.id == projectID }) else { return }
        let name = item.project?.name ?? item.packageURL.deletingPathExtension().lastPathComponent
        if let index = pinnedPatchStatuses.firstIndex(where: { $0.projectID == projectID }) {
            pinnedPatchStatuses[index].state = state
            pinnedPatchStatuses[index].progress = min(max(progress, 0), 1)
            pinnedPatchStatuses[index].message = message
            pinnedPatchStatuses[index].recovery = recovery
        } else if PatchPinPreferences.isPinned(projectID) {
            pinnedPatchStatuses.append(
                PatchPinnedPatchStatus(
                    projectID: projectID,
                    projectName: name,
                    state: state,
                    progress: min(max(progress, 0), 1),
                    message: message,
                    recovery: recovery
                )
            )
        }
    }

    private func finishPinnedApplication(
        projectID: UUID,
        error: PatchPackageError?,
        recovery: PatchPinnedRecoveryState?,
        completion: ((PatchPackageError?, Bool) -> Void)?
    ) {
        isApplyingPinnedPatch = false
        reload()
        if error == nil {
            updatePinnedStatus(projectID, state: .applied, progress: 1, message: nil, recovery: nil)
        } else {
            PatchPinPreferences.setPinned(true, for: projectID)
            updatePinnedStatus(
                projectID,
                state: .failed,
                progress: 0,
                message: error?.localizedDescription ?? "Patch apply failed.",
                recovery: recovery
            )
        }
        completion?(error, recovery == .restoredFromBackup)
    }

    func create(project: PatchProject, password: String?) {
        runOperation(successMessageKey: "patch.created_message") {
            let encoded = try PatchPackageCodec.encodeNew(project: project, password: password)
            let summary = try PatchPackageCodec.inspect(encoded.data)
            let workspace = try PatchWorkspaceService.createWorkspace(for: project)
            var savedURL: URL?
            do {
                if summary.isPasswordProtected {
                    try PatchKeyStore.store(encoded.contentKey, for: summary)
                }
                savedURL = try PatchProjectLibrary.save(
                    data: encoded.data,
                    projectName: project.name
                )
                try PatchProjectLibrary.markAsAuthorCopy(packageID: project.id)
            } catch {
                try? FileManager.default.removeItem(at: workspace)
                if let savedURL {
                    try? FileManager.default.removeItem(at: savedURL)
                }
                try? PatchKeyStore.delete(for: summary)
                throw error
            }
        }
    }

    func update(project: PatchProject) {
        guard let item = items.first(where: { $0.id == project.id }),
              let contentKey = item.contentKey else {
            present(.invalidProject)
            return
        }
        runOperation(successMessageKey: "patch.updated_message") {
            let original = try PatchProjectLibrary.readPackage(at: item.packageURL)
            let updated = try PatchPackageCodec.update(
                original,
                project: project,
                contentKey: contentKey,
                schemaVersion: PatchPackageCodec.latestSchemaVersion
            )
            _ = try PatchProjectLibrary.save(
                data: updated,
                projectName: project.name,
                existingURL: item.packageURL
            )
        }
    }

    func importPackage(at sourceURL: URL) {
        guard !isBusy else { return }
        isBusy = true
        let hasAccess = sourceURL.startAccessingSecurityScopedResource()
        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                if hasAccess { sourceURL.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try PatchProjectLibrary.readPackage(at: sourceURL)
                let summary = try PatchPackageCodec.inspect(data)
                let existingURL = await self?.existingPackageURL(for: summary.packageID)
                if let pending = try Self.persistImportedPackage(
                    data: data,
                    summary: summary,
                    existingURL: existingURL
                ) {
                    await self?.requestPassword(pending: pending)
                } else {
                    await self?.finishOperation(successMessageKey: "patch.imported_message")
                }
            } catch let error as PatchPackageError {
                await self?.failOperation(error)
            } catch {
                await self?.failOperation(.unsupportedFormat)
            }
        }
    }

    @discardableResult
    func importPackage(
        data: Data,
        password: String? = nil,
        origin: PatchPackageOrigin? = nil
    ) -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let summary = try PatchPackageCodec.inspect(data)
                let existingURL = await self?.existingPackageURL(for: summary.packageID)
                if let pending = try Self.persistImportedPackage(
                    data: data,
                    summary: summary,
                    existingURL: existingURL,
                    password: password,
                    origin: origin
                ) {
                    await self?.requestPassword(pending: pending)
                } else {
                    await self?.finishOperation(successMessageKey: "patch.imported_message")
                }
            } catch let error as PatchPackageError {
                await self?.failOperation(error)
            } catch {
                await self?.failOperation(.unsupportedFormat)
            }
        }
        return true
    }

    func presentImportError(_ error: PatchPackageError) {
        present(error)
    }

    func importPackage(from source: PatchImportSource) {
        switch source {
        case .file(let url):
            importPackage(at: url)
        case .remote(let url):
            importPackage(fromRemoteURL: url)
        case .invalid:
            present(.invalidImportLink)
        }
    }

    private func importPackage(fromRemoteURL remoteURL: URL) {
        guard !isBusy,
              PatchImportRoute.validatedRemoteURL(remoteURL) != nil else {
            if !isBusy { present(.invalidImportLink) }
            return
        }
        isBusy = true
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 60
                configuration.timeoutIntervalForResource = 600
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }

                let (temporaryURL, response) = try await session.download(from: remoteURL)
                defer { try? FileManager.default.removeItem(at: temporaryURL) }
                guard let response = response as? HTTPURLResponse,
                      (200..<300).contains(response.statusCode),
                      let finalURL = response.url,
                      PatchImportRoute.validatedRemoteURL(finalURL) != nil else {
                    throw PatchPackageError.remoteImportFailed
                }

                let data = try PatchProjectLibrary.readPackage(at: temporaryURL)
                let summary = try PatchPackageCodec.inspect(data)
                let existingURL = await self?.existingPackageURL(for: summary.packageID)
                if let pending = try Self.persistImportedPackage(
                    data: data,
                    summary: summary,
                    existingURL: existingURL
                ) {
                    await self?.requestPassword(pending: pending)
                } else {
                    await self?.finishOperation(successMessageKey: "patch.imported_message")
                }
            } catch let error as PatchPackageError {
                await self?.failOperation(error)
            } catch {
                await self?.failOperation(.remoteImportFailed)
            }
        }
    }

    func requestUnlock(for item: PatchLibraryItem) {
        guard item.isLocked, !isBusy else { return }
        do {
            let data = try PatchProjectLibrary.readPackage(at: item.packageURL)
            pendingUnlock = PendingUnlock(
                data: data,
                summary: item.summary,
                existingURL: item.packageURL,
                origin: item.origin
            )
            passwordRequest = PatchPasswordRequest(
                summary: item.summary,
                origin: item.origin
            )
        } catch let error as PatchPackageError {
            present(error)
        } catch {
            present(.unsupportedFormat)
        }
    }

    func unlock(password: String) {
        guard let pending = pendingUnlock, !isBusy else { return }
        isBusy = true
        unlockErrorKey = nil
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let decoded = try PatchPackageCodec.decode(pending.data, password: password)
                try PatchKeyStore.store(decoded.contentKey, for: pending.summary)
                do {
                    try PatchProjectLibrary.installImportedPackage(
                        data: pending.data,
                        decoded: decoded,
                        summary: pending.summary,
                        existingURL: pending.existingURL,
                        origin: pending.origin
                    )
                } catch {
                    try? PatchKeyStore.delete(for: pending.summary)
                    throw error
                }
                await self?.clearPendingUnlock()
                await self?.finishOperation(successMessageKey: "patch.unlocked_message")
            } catch let error as PatchPackageError {
                await self?.failUnlock(error)
            } catch {
                await self?.failUnlock(.invalidPasswordOrCorruptedPackage)
            }
        }
    }

    func cancelUnlock() {
        clearPendingUnlock()
        isBusy = false
    }

    func clearUnlockError() {
        unlockErrorKey = nil
    }

    func delete(_ item: PatchLibraryItem) {
        do {
            try PatchProjectLibrary.delete(item)
            reload()
        } catch let error as PatchPackageError {
            present(error)
        } catch {
            present(.invalidProject)
        }
    }

    func synchronizeWorkspace(projectID: UUID, reportsSuccess: Bool = false) {
        guard let item = items.first(where: { $0.id == projectID }),
              item.summary.schemaVersion >= 2,
              !isBusy else { return }
        isBusy = true
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                _ = try PatchProjectLibrary.synchronizeWorkspace(item: item)
                await self?.finishWorkspaceSynchronization(reportsSuccess: reportsSuccess)
            } catch let error as PatchPackageError {
                await self?.failOperation(error)
            } catch {
                await self?.failOperation(.invalidProject)
            }
        }
    }

    private func finishWorkspaceSynchronization(reportsSuccess: Bool) {
        reload()
        isBusy = false
        if reportsSuccess {
            alert = PatchStoreAlert(
                titleKey: "common.done",
                messageKey: "patch.workspace_synced_message"
            )
        }
    }

    private func runOperation(
        successMessageKey: String,
        operation: @escaping () throws -> Void
    ) {
        guard !isBusy else { return }
        isBusy = true
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try operation()
                await self?.finishOperation(successMessageKey: successMessageKey)
            } catch let error as PatchPackageError {
                await self?.failOperation(error)
            } catch {
                await self?.failOperation(.invalidProject)
            }
        }
    }

    private func requestPassword(pending: PendingUnlock) {
        pendingUnlock = pending
        passwordRequest = PatchPasswordRequest(
            summary: pending.summary,
            origin: pending.origin
        )
        isBusy = false
    }

    private func existingPackageURL(for packageID: UUID) -> URL? {
        items.first(where: { $0.id == packageID })?.packageURL
    }

    private nonisolated static func persistImportedPackage(
        data: Data,
        summary: PatchPackageSummary,
        existingURL: URL?,
        password: String? = nil,
        origin: PatchPackageOrigin? = nil
    ) throws -> PendingUnlock? {
        if let key = try PatchKeyStore.load(for: summary) {
            let decoded = try PatchPackageCodec.decode(data, contentKey: key)
            try PatchProjectLibrary.installImportedPackage(
                data: data,
                decoded: decoded,
                summary: summary,
                existingURL: existingURL,
                origin: origin
            )
            return nil
        }
        if summary.isPasswordProtected {
            guard let password else {
                return PendingUnlock(
                    data: data,
                    summary: summary,
                    existingURL: existingURL,
                    origin: origin
                )
            }
            let decoded = try PatchPackageCodec.decode(data, password: password)
            try PatchKeyStore.store(decoded.contentKey, for: summary)
            do {
                try PatchProjectLibrary.installImportedPackage(
                    data: data,
                    decoded: decoded,
                    summary: summary,
                    existingURL: existingURL,
                    origin: origin
                )
            } catch {
                try? PatchKeyStore.delete(for: summary)
                throw error
            }
            return nil
        }
        let decoded = try PatchPackageCodec.decode(data, password: nil)
        try PatchProjectLibrary.installImportedPackage(
            data: data,
            decoded: decoded,
            summary: summary,
            existingURL: existingURL,
            origin: origin
        )
        return nil
    }

    private func clearPendingUnlock() {
        pendingUnlock = nil
        passwordRequest = nil
        unlockErrorKey = nil
    }

    private func finishOperation(successMessageKey: String) {
        reload()
        isBusy = false
        alert = PatchStoreAlert(titleKey: "common.done", messageKey: successMessageKey)
    }

    private func failOperation(_ error: PatchPackageError) {
        isBusy = false
        present(error)
    }

    private func failUnlock(_ error: PatchPackageError) {
        isBusy = false
        // Keep the password sheet open so the user can retry.
        // Presenting an alert while dismissing the sheet swallows the message.
        if case .invalidPasswordOrCorruptedPackage = error {
            unlockErrorKey = "patch.error.wrong_password"
        } else {
            unlockErrorKey = error.localizationKey
        }
    }

    private func present(_ error: PatchPackageError) {
        alert = PatchStoreAlert(
            titleKey: "common.failed",
            messageKey: error.localizationKey,
            messageArgument: error.localizationArgument
        )
    }
}
