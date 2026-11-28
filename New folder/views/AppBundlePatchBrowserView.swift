import SwiftUI
import UniformTypeIdentifiers
import Foundation

// MARK: - App Bundle patch model and isolated storage

struct AppBundlePatchItem: Codable, Identifiable {
    let id: UUID
    var name: String
    let bundleID: String
    let relativePath: String
    let replacementFilename: String
    let replacementData: Data
    let createdAt: Date
    var remoteFileID: String? = nil

    var project: PatchProject {
        PatchProject(
            id: id,
            name: name,
            bundleIdentifiers: [bundleID],
            rules: [
                PatchRule(
                    bundleID: bundleID,
                    relativePath: relativePath,
                    replacementFilename: replacementFilename,
                    replacementData: replacementData
                )
            ]
        )
    }
}

struct InstalledAppBundle: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let version: String
    let path: String
    var id: String { bundleID }
}

enum AppBundlePatchLibrary {
    private static func rootURL(fileManager: FileManager = .default) throws -> URL {
        guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw PatchPackageError.applyFailed
        }
        let root = documents.appendingPathComponent(".BundlePatches", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func libraryURL() throws -> URL {
        let url = try rootURL().appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func backupRootURL() throws -> URL {
        let url = try rootURL().appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func load(bundleID: String) -> [AppBundlePatchItem] {
        guard let root = try? libraryURL(),
              let urls = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
              ) else { return [] }
        return urls.filter { $0.pathExtension == "bundlepatch" }.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let item = try? JSONDecoder().decode(AppBundlePatchItem.self, from: data),
                  item.bundleID == bundleID else { return nil }
            return item
        }.sorted { $0.createdAt > $1.createdAt }
    }

    static func save(_ item: AppBundlePatchItem) throws {
        let url = try libraryURL().appendingPathComponent(item.id.uuidString).appendingPathExtension("bundlepatch")
        let data = try JSONEncoder().encode(item)
        try data.write(to: url, options: .atomic)
    }

    static func delete(_ item: AppBundlePatchItem) throws {
        if AppBundlePatchService.isApplied(projectID: item.id) {
            throw PatchPackageError.activePatchCannotBeDeleted
        }
        let url = try libraryURL().appendingPathComponent(item.id.uuidString).appendingPathExtension("bundlepatch")
        try FileManager.default.removeItem(at: url)
    }
}

// MARK: - App Bundle resolution and transactional apply / restore

enum AppBundlePatchService {
    static func installedApps(refresh: Bool = false) -> [InstalledAppBundle] {
        // A previous failed LaunchServices lookup is cached for up to 24 hours.
        // The App Bundle screen's reload button must invalidate that miss before
        // attempting discovery again; otherwise every retry immediately returns nil.
        if refresh {
            ContainerStore.refreshLaunchServicesSnapshot()
        }
        let snapshot = ContainerStore.launchServicesSnapshot()
        let metadata = ContainerStore.applicationBundleMetadataCatalog()
        let filesystemPaths = ContainerStore.applicationBundlePathCatalog()

        // Prefer the LaunchServices mapping when available, then merge in
        // independently discovered .app paths. This avoids making the entire
        // screen depend on a single CSStore parser/layout.
        var pathsByBundleID = filesystemPaths
        if let snapshot {
            for (bundleID, path) in snapshot.bundlePaths {
                if validatedBundlePath(path, expectedBundleID: bundleID) != nil {
                    pathsByBundleID[bundleID] = path
                }
            }
        }

        let apps = pathsByBundleID.compactMap { bundleID, rawPath -> InstalledAppBundle? in
            guard let path = validatedBundlePath(rawPath, expectedBundleID: bundleID) else { return nil }
            let info = metadata[bundleID]
            let name = snapshot?.displayName(forBundleID: bundleID)
                ?? info?.displayName
                ?? bundleID
            return InstalledAppBundle(
                bundleID: bundleID,
                name: name,
                version: info?.version ?? "",
                path: path
            )
        }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        log("app-bundle: discovered \(apps.count) apps (LaunchServices=\(snapshot?.bundlePaths.count ?? 0), filesystem=\(filesystemPaths.count))")
        return apps
    }

    static func isApplied(projectID: UUID) -> Bool {
        guard let backupRoot = try? AppBundlePatchLibrary.backupRootURL() else { return false }
        return PatchTransaction.latestReceipt(projectID: projectID, backupRoot: backupRoot) != nil
    }

    static func apply(_ item: AppBundlePatchItem) throws {
        let root = try resolveBundleRoot(bundleID: item.bundleID)
        try withBundleGrant(root: root, expectedBundleID: item.bundleID) {
            _ = try PatchTransaction.apply(
                project: item.project,
                backupRoot: try AppBundlePatchLibrary.backupRootURL(),
                containerResolver: { bundleID in
                    guard bundleID == item.bundleID else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
        // The transaction engine verifies replacement bytes before marking the journal applied.
        guard isApplied(projectID: item.id) else { throw PatchPackageError.applyFailed }
    }

    static func restore(_ item: AppBundlePatchItem, allowChangedTargets: Bool = false) throws {
        let backupRoot = try AppBundlePatchLibrary.backupRootURL()
        guard let receipt = PatchTransaction.latestReceipt(projectID: item.id, backupRoot: backupRoot) else {
            throw PatchPackageError.restoreFailed
        }
        let requiredIDs = try PatchTransaction.requiredBundleIdentifiers(for: receipt)
        guard requiredIDs == [item.bundleID] else { throw PatchPackageError.restoreFailed }
        let root = try resolveBundleRoot(bundleID: item.bundleID)
        try withBundleGrant(root: root, expectedBundleID: item.bundleID) {
            try PatchTransaction.restore(
                receipt: receipt,
                allowChangedTargets: allowChangedTargets,
                containerResolver: { bundleID in
                    guard bundleID == item.bundleID else {
                        throw PatchPackageError.targetAppUnavailable(bundleID)
                    }
                    return root
                }
            )
        }
    }

    private static func resolveBundleRoot(bundleID: String) throws -> URL {
        // LaunchServices can retain a stale bundle path after an app update,
        // reinstall, or container remap. Validate it before preferring it and
        // fall back to the live filesystem catalog when it is stale.
        let snapshotPath = ContainerStore.launchServicesSnapshot()?.bundlePaths[bundleID]
        let filesystemPath = ContainerStore.applicationBundlePathCatalog()[bundleID]

        if let rawPath = snapshotPath,
           let path = validatedBundlePath(rawPath, expectedBundleID: bundleID),
           FileManager.default.fileExists(atPath: path) {
            log("replacement: resolved bundle via LaunchServices id=\(bundleID) path=\(path)")
            return URL(fileURLWithPath: path, isDirectory: true)
        }

        if let rawPath = filesystemPath,
           let path = validatedBundlePath(rawPath, expectedBundleID: bundleID),
           FileManager.default.fileExists(atPath: path) {
            log("replacement: resolved bundle via filesystem catalog id=\(bundleID) path=\(path)")
            return URL(fileURLWithPath: path, isDirectory: true)
        }

        log("replacement: bundle root unresolved id=\(bundleID) snapshot=\(snapshotPath ?? "nil") filesystem=\(filesystemPath ?? "nil")")
        throw PatchPackageError.targetAppUnavailable(bundleID)
    }

    private static func validatedBundlePath(_ rawPath: String, expectedBundleID: String) -> String? {
        // Keep the spelling returned by the filesystem catalog for actual
        // file access. canonicalFileURL rewrites /var to /private/var, which
        // is useful for containment checks but may not be the accessible
        // spelling on every jailbreak / iOS filesystem configuration.
        let original = URL(fileURLWithPath: rawPath, isDirectory: true)
            .standardizedFileURL.path
        let canonical = PatchPathValidator.canonicalFileURL(
            URL(fileURLWithPath: original, isDirectory: true)
        ).path
        let allowedRoots = [
            "/var/containers/Bundle/Application/",
            "/private/var/containers/Bundle/Application/",
            "/Applications/",
            "/System/Applications/"
        ]
        let isAllowed = allowedRoots.contains { root in
            original.hasPrefix(root) || canonical.hasPrefix(root)
        }
        guard isAllowed,
              original.hasSuffix(".app"),
              !original.split(separator: "/").contains(".."),
              !expectedBundleID.isEmpty else {
            return nil
        }
        // LaunchServices / the filesystem catalog supplies the bundle-ID
        // mapping. Keep its original path so fileExists and later access use
        // the same path spelling that was successfully enumerated.
        return original
    }

    private static func withBundleGrant<T>(root: URL, expectedBundleID: String, operation: () throws -> T) throws -> T {
        // iOS 17/18 kernel backend already has filesystem access. Newer backends
        // must grant the actual .app root with write intent and retain the token
        // for the entire transaction. A successful grant is not treated as proof
        // of a successful patch; PatchTransaction performs the real write/verify.
        let handle: Int64
        if SandboxAccess.backend == .kernel {
            handle = -1
        } else {
            handle = try SandboxAccess.grantOrThrow(path: root.path, writable: true)
        }
        defer { SandboxAccess.release(handle) }

        let infoURL = root.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL) else {
            log("replacement: cannot read target Info.plist path=\(infoURL.path) backend=\(SandboxAccess.backend)")
            throw PatchPackageError.targetAppUnavailable(expectedBundleID)
        }
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              (plist["CFBundleIdentifier"] as? String) == expectedBundleID else {
            log("replacement: target Info.plist bundle id mismatch path=\(infoURL.path) expected=\(expectedBundleID)")
            throw PatchPackageError.targetAppUnavailable(expectedBundleID)
        }
        return try operation()
    }
}

// MARK: - App Bundle UI

struct AppBundlePatchBrowserView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [InstalledAppBundle] = []
    @State private var selectedApp: InstalledAppBundle?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchText = ""

    private var filteredApps: [InstalledAppBundle] {
        guard !searchText.isEmpty else { return apps }
        return apps.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.bundleID.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("App Bundle là thư mục .app của ứng dụng đã cài.", systemImage: "shippingbox")
                    Text("Thay đổi file trong Bundle có thể làm mất chữ ký ứng dụng và khiến ứng dụng không mở được.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                Section("Ứng dụng đã cài") {
                    ForEach(filteredApps) { app in
                        Button {
                            selectedApp = app
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.name).foregroundStyle(.primary)
                                Text(app.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                                Text(app.path).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Tìm ứng dụng")
            .navigationTitle("App Bundle Patch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        reload()
                    } label: {
                        if isLoading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }.disabled(isLoading)
                }
            }
            .onAppear { if apps.isEmpty { reload() } }
            .sheet(item: $selectedApp) { app in
                AppBundlePatchDetailView(app: app)
            }
            .alert("App Bundle", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func reload() {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = AppBundlePatchService.installedApps(refresh: true)
            DispatchQueue.main.async {
                apps = result
                isLoading = false
                if result.isEmpty {
                    errorMessage = "Không đọc được danh sách App Bundle. Hãy kiểm tra trạng thái cấp quyền và thử tải lại."
                }
            }
        }
    }
}

private struct AppBundlePatchDetailView: View {
    let app: InstalledAppBundle
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var licenseManager: LicenseManager
    @State private var patches: [AppBundlePatchItem] = []
    @State private var remoteFiles: [WorkerReplacementFile] = []
    @State private var showingPathPrompt = false
    @State private var showingBundlePicker = false
    @State private var targetPath = ""
    @State private var showingImporter = false
    @State private var pendingPath: String?
    @State private var isBusy = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(app.name).font(.headline)
                    Text(app.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(app.path).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                Section("File thay thế từ Server") {
                    if remoteFiles.isEmpty {
                        Text("Không có file thay thế đang bật cho ứng dụng này.").foregroundStyle(.secondary)
                    }
                    ForEach(remoteFiles) { file in
                        let downloaded = patches.first(where: { $0.remoteFileID == file.id })
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.name).font(.body.weight(.semibold))
                                    Text(file.relativePath).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    Text(ByteCountFormatter.string(fromByteCount: file.sizeBytes, countStyle: .file))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let downloaded {
                                    Toggle("Bật", isOn: Binding(
                                        get: { AppBundlePatchService.isApplied(projectID: downloaded.id) },
                                        set: { enabled in toggle(downloaded, enabled: enabled) }
                                    ))
                                    .labelsHidden()
                                    .disabled(isBusy)
                                } else {
                                    Button("Tải") { download(file) }
                                        .disabled(isBusy)
                                }
                            }
                        }
                    }
                }
                Section("Bundle Patch riêng") {
                    let localPatches = patches.filter { $0.remoteFileID == nil }
                    if localPatches.isEmpty {
                        Text("Chưa có patch cục bộ cho ứng dụng này.").foregroundStyle(.secondary)
                    }
                    ForEach(localPatches) { patch in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(patch.name).font(.body.weight(.semibold))
                                    Text(patch.relativePath).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Toggle("Bật", isOn: Binding(
                                    get: { AppBundlePatchService.isApplied(projectID: patch.id) },
                                    set: { enabled in toggle(patch, enabled: enabled) }
                                ))
                                .labelsHidden()
                                .disabled(isBusy)
                            }
                        }
                    }
                    .onDelete(perform: deletePatches)
                }
                Section {
                    Button {
                        showingBundlePicker = true
                    } label: {
                        Label("Duyệt .app để chọn vị trí", systemImage: "folder")
                    }.disabled(isBusy)
                    Button {
                        targetPath = ""
                        showingPathPrompt = true
                    } label: {
                        Label("Nhập đường dẫn thủ công", systemImage: "text.cursor")
                    }.disabled(isBusy)
                }
            }
            .navigationTitle("Bundle · \(app.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
            .onAppear {
                reload()
                Task { await loadRemoteFiles() }
            }
            .sheet(
                isPresented: $showingBundlePicker,
                onDismiss: {
                    if pendingPath != nil { showingImporter = true }
                }
            ) {
                AppBundlePathPickerView(rootPath: app.path) { relativePath in
                    targetPath = relativePath
                    pendingPath = relativePath
                    showingBundlePicker = false
                }
            }
            .alert("Đường dẫn trong .app", isPresented: $showingPathPrompt) {
                TextField("Ví dụ: Frameworks/ABC.framework/Info.plist", text: $targetPath)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Tiếp tục") {
                    do {
                        pendingPath = try PatchPathValidator.canonicalRelativePath(targetPath)
                        showingImporter = true
                    } catch {
                        errorMessage = "Đường dẫn không hợp lệ. Không được dùng đường dẫn tuyệt đối hoặc .."
                    }
                }
                Button("Hủy", role: .cancel) {}
            } message: {
                Text("Nhập đường dẫn tương đối tính từ thư mục .app.")
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.data, .item],
                allowsMultipleSelection: false
            ) { result in
                do {
                    guard let url = try result.get().first, let path = pendingPath else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let data = try Data(contentsOf: url)
                    let item = AppBundlePatchItem(
                        id: UUID(),
                        name: url.lastPathComponent,
                        bundleID: app.bundleID,
                        relativePath: path,
                        replacementFilename: url.lastPathComponent,
                        replacementData: data,
                        createdAt: Date()
                    )
                    try AppBundlePatchLibrary.save(item)
                    reload()
                } catch {
                    errorMessage = "Không thể nhập file patch: \(error.localizedDescription)"
                }
            }
            .alert("Bundle Patch", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func reload() {
        patches = AppBundlePatchLibrary.load(bundleID: app.bundleID)
    }

    private func loadRemoteFiles() async {
        do {
            remoteFiles = try await licenseManager.listReplacementFiles(bundleID: app.bundleID)
        } catch {
            errorMessage = "Không tải được File thay thế từ Server: \(error.localizedDescription)"
        }
    }

    private func download(_ file: WorkerReplacementFile) {
        guard !isBusy else { return }
        isBusy = true
        Task { @MainActor in
            do {
                let data = try await licenseManager.downloadReplacementFileData(fileID: file.id, bundleID: app.bundleID)
                guard let id = UUID(uuidString: file.id) else {
                    throw NSError(domain: "ReplacementFile", code: 1, userInfo: [NSLocalizedDescriptionKey: "ID file từ máy chủ không hợp lệ."])
                }
                let item = AppBundlePatchItem(
                    id: id,
                    name: file.name,
                    bundleID: app.bundleID,
                    relativePath: file.relativePath,
                    replacementFilename: file.assetName,
                    replacementData: data,
                    createdAt: Date(),
                    remoteFileID: file.id
                )
                try AppBundlePatchLibrary.save(item)
                reload()
                isBusy = false
            } catch {
                isBusy = false
                errorMessage = "Không tải được file thay thế: \(error.localizedDescription)"
            }
        }
    }

    private func toggle(_ patch: AppBundlePatchItem, enabled: Bool) {
        guard !isBusy else { return }
        isBusy = true
        Task { @MainActor in
            do {
                if enabled {
                    // Bundle patches use the same server-side license gate as
                    // App Data patches; local filesystem access alone is not authorization.
                    if let remoteFileID = patch.remoteFileID {
                        try await licenseManager.authorizeReplacementFileApply(
                            fileID: remoteFileID,
                            bundleID: patch.bundleID
                        )
                    } else {
                        try await licenseManager.authorizePatch(
                            action: "patch_apply",
                            patchID: patch.id.uuidString
                        )
                    }
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        if enabled {
                            try AppBundlePatchService.apply(patch)
                        } else {
                            try AppBundlePatchService.restore(patch)
                        }
                        DispatchQueue.main.async {
                            isBusy = false
                            reload()
                        }
                    } catch {
                        DispatchQueue.main.async {
                            isBusy = false
                            errorMessage = "Không thể \(enabled ? "bật" : "tắt") Bundle Patch. \(error.localizedDescription)"
                            reload()
                        }
                    }
                }
            } catch {
                isBusy = false
                errorMessage = "License không cho phép bật Bundle Patch: \(error.localizedDescription)"
            }
        }
    }

    private func deletePatches(at offsets: IndexSet) {
        let localPatches = patches.filter { $0.remoteFileID == nil }
        for index in offsets {
            let patch = localPatches[index]
            do {
                try AppBundlePatchLibrary.delete(patch)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        reload()
    }
}


// MARK: - Read-only .app path picker

private struct AppBundlePathPickerView: View {
    let rootPath: String
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [FileEntry] = []
    @State private var grantHandle: Int64 = -1
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(entries) { entry in
                    if entry.isDirectory {
                        NavigationLink(destination: AnyView(AppBundlePathDirectoryView(
                            rootPath: rootPath,
                            currentPath: entry.path,
                            onSelect: onSelect
                        ))) {
                            Label(entry.name, systemImage: "folder")
                        }
                    } else {
                        Button {
                            guard let relative = relativePath(entry.path) else {
                                errorMessage = "Đường dẫn nằm ngoài App Bundle."
                                return
                            }
                            onSelect(relative)
                        } label: {
                            Label(entry.name, systemImage: "doc")
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            .navigationTitle("Chọn vị trí trong .app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
            }
            .onAppear(perform: load)
            .onDisappear {
                if grantHandle >= 0 { SandboxAccess.release(grantHandle) }
                grantHandle = -1
            }
            .alert("Không thể duyệt App Bundle", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { dismiss() }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func load() {
        do {
            if SandboxAccess.backend != .kernel {
                grantHandle = try SandboxAccess.grantOrThrow(path: rootPath)
            }
            entries = try directoryEntries(at: rootPath)
        } catch {
            errorMessage = "Không có quyền đọc thư mục .app: \(error.localizedDescription)"
        }
    }

    private func relativePath(_ path: String) -> String? {
        let root = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        guard target.hasPrefix(root + "/") else { return nil }
        return String(target.dropFirst(root.count + 1))
    }
}

private struct AppBundlePathDirectoryView: View {
    let rootPath: String
    let currentPath: String
    let onSelect: (String) -> Void
    @State private var entries: [FileEntry] = []
    @State private var errorMessage: String?

    var body: some View {
        List {
            ForEach(entries) { entry in
                if entry.isDirectory {
                    NavigationLink(destination: AnyView(AppBundlePathDirectoryView(
                        rootPath: rootPath,
                        currentPath: entry.path,
                        onSelect: onSelect
                    ))) {
                        Label(entry.name, systemImage: "folder")
                    }
                } else {
                    Button {
                        let root = URL(fileURLWithPath: rootPath).standardizedFileURL.path
                        let target = URL(fileURLWithPath: entry.path).standardizedFileURL.path
                        guard target.hasPrefix(root + "/") else {
                            errorMessage = "Đường dẫn nằm ngoài App Bundle."
                            return
                        }
                        onSelect(String(target.dropFirst(root.count + 1)))
                    } label: {
                        Label(entry.name, systemImage: "doc")
                            .foregroundStyle(.primary)
                    }
                }
            }
        }
        .navigationTitle(URL(fileURLWithPath: currentPath).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            do { entries = try directoryEntries(at: currentPath) }
            catch { errorMessage = error.localizedDescription }
        }
        .alert("Lỗi đọc thư mục", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }
}

private func directoryEntries(at path: String) throws -> [FileEntry] {
    let urls = try FileManager.default.contentsOfDirectory(
        at: URL(fileURLWithPath: path, isDirectory: true),
        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
        options: []
    )
    return urls.compactMap { url in
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isSymbolicLink != true else { return nil }
        return FileEntry(
            name: url.lastPathComponent,
            path: url.path,
            isDirectory: values.isDirectory == true,
            size: Int64(values.fileSize ?? 0)
        )
    }.sorted {
        if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
        return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
    }
}


// MARK: - Server replacement files shown directly in the Location category

struct LocationReplacementFilesView: View {
    private let bundleID = "com.garena.ffvn"
    @ObservedObject var licenseManager: LicenseManager
    @State private var files: [WorkerReplacementFile] = []
    @State private var localItems: [AppBundlePatchItem] = []
    @State private var isLoading = false
    @State private var busyIDs: Set<String> = []
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 12) {
            if isLoading && files.isEmpty {
                ProgressView("Đang tải danh sách…")
                    .tint(.white)
                    .foregroundStyle(.white)
                    .padding(.vertical, 24)
            } else if files.isEmpty {
                Text("Chưa có file thay thế đang bật cho Free Fire VN.")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.vertical, 24)
            } else {
                ForEach(files) { file in
                    replacementRow(file)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task { await loadFiles() }
    }

    @ViewBuilder
    private func replacementRow(_ file: WorkerReplacementFile) -> some View {
        let item = localItems.first(where: { $0.remoteFileID == file.id })
        let applied = item.map { AppBundlePatchService.isApplied(projectID: $0.id) } ?? false
        HStack(spacing: 12) {
            Image(systemName: "location.fill")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Color.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 11))

            VStack(alignment: .leading, spacing: 4) {
                Text(file.name)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            Spacer(minLength: 4)
            if busyIDs.contains(file.id) {
                ProgressView()
                    .tint(.white)
                    .frame(width: 50, height: 30)
            } else {
                Button {
                    toggle(file, enabled: !applied)
                } label: {
                    ZStack {
                        Capsule()
                            .fill(applied ? Color.white : Color.white.opacity(0.2))
                            .frame(width: 50, height: 30)
                        Circle()
                            .fill(Color.black)
                            .frame(width: 24, height: 24)
                            .offset(x: applied ? 10 : -10)
                            .shadow(radius: 2)
                    }
                }
                .buttonStyle(.plain)
                .disabled(busyIDs.contains(file.id))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.45), lineWidth: 0.7))
    }

    @MainActor
    private func loadFiles() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            files = try await licenseManager.listReplacementFiles(bundleID: bundleID)
            localItems = AppBundlePatchLibrary.load(bundleID: bundleID)
        } catch {
            errorMessage = "Không tải được danh sách file: \(error.localizedDescription)"
        }
    }

    private func toggle(_ file: WorkerReplacementFile, enabled: Bool) {
        guard !busyIDs.contains(file.id) else { return }
        busyIDs.insert(file.id)
        errorMessage = nil
        Task { @MainActor in
            do {
                var item = localItems.first(where: { $0.remoteFileID == file.id })
                if enabled {
                    if item == nil {
                        let data = try await licenseManager.downloadReplacementFileData(
                            fileID: file.id,
                            bundleID: bundleID
                        )
                        guard let uuid = UUID(uuidString: file.id) else {
                            throw NSError(
                                domain: "ReplacementFile",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "ID file từ máy chủ không hợp lệ."]
                            )
                        }
                        let downloaded = AppBundlePatchItem(
                            id: uuid,
                            name: file.name,
                            bundleID: bundleID,
                            relativePath: file.relativePath,
                            replacementFilename: file.assetName,
                            replacementData: data,
                            createdAt: Date(),
                            remoteFileID: file.id
                        )
                        try AppBundlePatchLibrary.save(downloaded)
                        item = downloaded
                    }
                    guard let item else { throw PatchPackageError.applyFailed }
                    try await licenseManager.authorizeReplacementFileApply(
                        fileID: file.id,
                        bundleID: bundleID
                    )
                    try await Task.detached(priority: .userInitiated) {
                        try AppBundlePatchService.apply(item)
                    }.value
                } else {
                    guard let item else { throw PatchPackageError.restoreFailed }
                    try await Task.detached(priority: .userInitiated) {
                        try AppBundlePatchService.restore(item)
                    }.value
                }
                localItems = AppBundlePatchLibrary.load(bundleID: bundleID)
            } catch {
                errorMessage = "Không thể \(enabled ? "bật" : "tắt") \(file.name): \(error.localizedDescription)"
            }
            busyIDs.remove(file.id)
        }
    }
}
