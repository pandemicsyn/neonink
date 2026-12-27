import NeonInkCore
import SwiftUI

/// Pure selection and diagnostic logic for `LibrarySharingSettingsView`.
public enum LibrarySharingViewLogic {
    public static func syncedSelectedLevel(
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeErrorMessage: String?
    ) -> MCPAccessLevel {
        if isOffline || storeErrorMessage != nil {
            return .off
        }
        return grantStatus.effectiveLevel
    }

    static func reach(spending: Bool) -> String {
        let access = "This includes Claude Desktop and any app with the shared token. Replacing the token doesn’t change library access."
        guard spending else { return access }
        return access + " Agents can also spend your Exa credits here, even with Read Only access. Change this in Settings → Research."
    }

    public static func folderUnavailable(
        grantStatus: MCPGrantStatus,
        isOffline: Bool
    ) -> Bool {
        if isOffline {
            return true
        }
        if case .inactiveRootUnavailable = grantStatus {
            return true
        }
        return false
    }

    public static func canSave(
        selectedLevel: MCPAccessLevel, automaticReviewChanged: Bool = false,
        grantStatus: MCPGrantStatus,
        isOffline: Bool,
        storeErrorMessage: String?
    ) -> Bool {
        guard storeErrorMessage == nil else {
            return false
        }
        if folderUnavailable(grantStatus: grantStatus, isOffline: isOffline) && selectedLevel != .off {
            return false
        }
        if grantStatus.isBlocked {
            return true
        }
        return selectedLevel != grantStatus.effectiveLevel || (selectedLevel == .readWrite && automaticReviewChanged)
    }
}

struct LibrarySharingSettingsView: View {
    let store: AppStore
    let initialLibrary: LibraryRecord
    let onCancel: () -> Void

    @State private var automaticReview: Bool
    @State private var selectedLevel: MCPAccessLevel
    @State private var preview: LibraryAccessPreview?
    @State private var verificationFailed = false
    @State private var retry = 0
    @State private var showsPreview = false
    @State private var editingExclusions: LibraryRecord?
    @State private var confirmsReset = false
    @State private var saveError: String?

    init(store: AppStore, library: LibraryRecord, onCancel: @escaping () -> Void) {
        self.store = store
        initialLibrary = library
        self.onCancel = onCancel
        _automaticReview = State(initialValue: store.automaticReviewLibraryIDs.contains(library.id))
        _selectedLevel = State(initialValue: LibrarySharingViewLogic.syncedSelectedLevel(
            grantStatus: store.mcpGrantStatus(for: library.id),
            isOffline: store.offlineLibraryIDs.contains(library.id),
            storeErrorMessage: store.mcpAccessStoreErrorMessage
        ))
    }

    private var library: LibraryRecord { store.library(for: initialLibrary.id) ?? initialLibrary }
    private var status: MCPGrantStatus { store.mcpGrantStatus(for: library.id) }
    private var isOffline: Bool { store.offlineLibraryIDs.contains(library.id) }
    private var serving: Bool { store.agentServer.isRunning && !store.agentServer.isPaused && store.agentServer.enabled }
    private var current: MCPAccessLevel {
        LibrarySharingViewLogic.syncedSelectedLevel(
            grantStatus: status, isOffline: isOffline, storeErrorMessage: store.mcpAccessStoreErrorMessage
        )
    }

    private struct Request: Hashable {
        let scope: LibraryScopeID
        let unavailable: Bool
        let retry: Int
    }

    private var request: Request {
        Request(scope: LibraryScopeID(library),
                unavailable: store.library(for: library.id) == nil || store.mcpAccessStoreError != nil
                    || LibrarySharingViewLogic.folderUnavailable(grantStatus: status, isOffline: isOffline)
                    || library.pendingReviewReset != nil || editingExclusions != nil,
                retry: retry)
    }

    private var verified: LibraryAccessPreview? {
        guard !request.unavailable, let preview, preview.scope == request.scope else { return nil }
        return preview
    }

    private var savedAutomaticReview: Bool { store.automaticReviewLibraryIDs.contains(library.id) }
    private var automaticReviewChanged: Bool { automaticReview != savedAutomaticReview }

    private var canSave: Bool {
        guard selectedLevel == .off || verified != nil else { return false }
        return LibrarySharingViewLogic.canSave(
            selectedLevel: selectedLevel, automaticReviewChanged: automaticReviewChanged, grantStatus: status, isOffline: isOffline,
            storeErrorMessage: store.mcpAccessStoreErrorMessage
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Label("Agent access for \(library.displayName)", systemImage: "hand.raised")
                    .font(.title3.bold()).lineLimit(2)
                Text(library.rootPath).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }.padding(18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    warnings
                    Picker("Access for this library", selection: $selectedLevel) {
                        ForEach(MCPAccessLevel.allCases, id: \.self) { level in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(level.displayName).fontWeight(.medium)
                                Text(description(for: level)).font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 5)
                            .accessibilityLabel("\(level.displayName). \(description(for: level))")
                            .tag(level)
                            .disabled(level != .off && request.unavailable)
                        }
                    }
                    .pickerStyle(.radioGroup).labelsHidden()
                    .disabled(store.mcpAccessStoreError != nil)
                    if selectedLevel == .readWrite {
                        Toggle("Send every agent edit to Inbox", isOn: $automaticReview)
                            .disabled(request.unavailable)
                    }
                    if selectedLevel != .off {
                        Text(LibrarySharingViewLogic.reach(
                            spending: store.allowsAgentSpending(in: library.id)
                        ))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Always private", systemImage: "lock").font(.headline)
                        Text("Private notes, highlights, unsaved changes and approvals stay on this Mac. Only you can approve revisions or resolve threads. These permissions apply only to Neon Ink. Other tools may still have access to your files.")
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(.secondary)
                    }
                    scopeSection
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(minWidth: 580, idealWidth: 646, minHeight: 502, idealHeight: 570)
        .task(id: request) { await verify(request) }
        .onChange(of: current) { _, value in
            selectedLevel = value
            automaticReview = savedAutomaticReview
        }
        .onChange(of: savedAutomaticReview) { _, value in automaticReview = value }
        .onChange(of: store.mcpAccessStoreError) { _, _ in selectedLevel = .off }
        .onChange(of: isOffline) { _, offline in if offline { selectedLevel = .off } }
        .sheet(item: $editingExclusions, onDismiss: {
            store.refreshMCPAccessState()
            invalidatePreview()
        }) { snapshot in
            LibraryExclusionsEditorView(store: store, library: snapshot) { editingExclusions = nil }
        }
        .alert("Reset sharing settings?", isPresented: $confirmsReset) {
            Button("Reset Sharing Settings", role: .destructive) {
                if !store.resetAllMCPAccessGrants() { reportError() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Agent access is blocked because Neon Ink can’t read the saved permissions. Resetting clears permissions for every library. You can then share libraries again.")
        }
        .alert("Changes Couldn’t Be Saved", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(saveError ?? "") }
    }

    private func description(for level: MCPAccessLevel) -> String {
        switch level {
        case .off: "Agents cannot see this library through Neon Ink."
        case .readOnly: "Every connected agent can search and read included files, shared comments and their quotes."
        case .readWrite: "Every connected agent can also create and edit files, reply to shared comments and request review."
        }
    }

    @ViewBuilder
    private var warnings: some View {
        if let message = store.mcpAccessStoreErrorMessage {
            Label("\(message) All libraries stay private.", systemImage: "exclamationmark.triangle")
            if store.canResetMCPAccessGrants {
                Button("Reset Sharing Settings…") { confirmsReset = true }
            }
        } else if status.isBlocked || isOffline || library.pendingReviewReset != nil {
            Label("Access is blocked. Reconnect the original folder or turn off its saved permission.",
                  systemImage: "exclamationmark.triangle")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var scopeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(showsPreview ? "Hide local preview" : "Preview files and comments",
                       systemImage: "folder.badge.questionmark") { showsPreview.toggle() }
                    .buttonStyle(.link).disabled(verified == nil)
                Spacer()
                Button("Exclusions… (\(library.exclusions.count))") {
                    preview = nil
                    editingExclusions = library
                }
                .disabled(request.unavailable)
            }
            if let verified {
                Text("\(verified.documentCount) \(verified.documentCount == 1 ? "document" : "documents") · \(verified.sharedThreadCount) \(verified.sharedThreadCount == 1 ? "shared thread" : "shared threads")")
                    .font(.callout).foregroundStyle(.secondary)
                if showsPreview {
                    samples("Included", paths: verified.included)
                    samples("Excluded files and folders", paths: verified.excluded)
                    samples("Documents with shared comments", paths: verified.sharedThreadPaths)
                    Text("These lists show examples only. Hidden folders and symbolic links are excluded. Previewing won’t change access.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else if verificationFailed {
                Label("Couldn’t verify the folder or comments. New access is blocked.", systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Check Again") { invalidatePreview() }
            } else if !request.unavailable {
                ProgressView("Checking this folder locally…").controlSize(.small)
            }
        }
        .padding(12).background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10))
    }

    private func samples(_ title: String, paths: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            if paths.isEmpty { Text("None found").foregroundStyle(.secondary) }
            ForEach(paths, id: \.self) { path in
                Text(path).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(.vertical, 4)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if status.isBlocked && selectedLevel == .off {
                    Text("Remove saved \(status.configuredLevel.displayName) access")
                } else if selectedLevel == .readWrite && current == selectedLevel && automaticReviewChanged {
                    Text(automaticReview ? "Send every agent edit to Inbox" : "Send only review requests to Inbox")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(current == selectedLevel ? "No change · \(current.displayName)" : "\(current.displayName) → \(selectedLevel.displayName)")
                }
                if !serving {
                    Text("Server \(store.agentServer.statusText.lowercased()) · No live access")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
            Button(selectedLevel == .off ? "Turn Off Access" : "Save \(selectedLevel.displayName)") {
                guard canSave else { return }
                if store.setMCPAccessLevel(selectedLevel, for: library.id, preview: verified, automaticReview: automaticReview) {
                    onCancel()
                } else {
                    invalidatePreview()
                    reportError()
                }
            }.keyboardShortcut(.defaultAction).disabled(!canSave)
        }.padding(16)
    }

    private func reportError() {
        saveError = store.statusBanner?.kind == .warning ? store.statusBanner?.message : "Check the folder and try again."
    }

    private func invalidatePreview() {
        preview = nil
        retry += 1
    }

    private func verify(_ key: Request) async {
        preview = nil
        verificationFailed = false
        guard !key.unavailable else { return }
        do {
            let loaded = try await LibraryAccessPreview.load(library, comments: store.sharedCommentStore)
            guard !Task.isCancelled, request == key else { return }
            preview = loaded
        } catch {
            guard !Task.isCancelled, request == key else { return }
            verificationFailed = true
        }
    }
}
