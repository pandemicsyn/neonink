import Darwin
import Foundation
@testable import NeonInkCore
import Synchronization
import Testing

struct ICloudDriveTests {
    private static let remote = ICloudMetadata(isUbiquitous: true, availability: .cloudOnly)
    private static let local = ICloudMetadata(isUbiquitous: true, availability: .local)

    private struct Fixture {
        let root: URL
        let library: LibraryRecord

        init() throws {
            let base = FileManager.default.temporaryDirectory
            let path = try #require(PinnedFileAccess.authorizedCanonicalRootComponents(for: base.path)?.canonicalPath)
            root = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let identity = try #require(LibraryRootIdentity.capture(at: root))
            library = LibraryRecord(displayName: "Test", rootPath: root.path, exclusions: ["private/**", "*.bak"],
                                    rootIdentity: identity)
        }

        func url(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: false) }

        func make(_ name: String) throws {
            let file = url(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func `local files and task isolation`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("Sub/Note.md")
        let drive = ICloudDrive(metadata: { _ in Self.remote })
        #expect(ICloudDrive.current.metadata(at: f.root).isLocal)
        #expect(ICloudDrive.current.metadata(in: f.library, relativePath: "Sub/Note.md").isLocal)
        await ICloudDrive.$current.withValue(drive) {
            let root = await Task { ICloudDrive.current.metadata(at: f.root) }.value
            #expect(root.isUbiquitous)
            #expect(ICloudDrive.current.metadata(in: f.library, relativePath: "Sub/Note.md").needsDownload)
        }
        #expect(!ICloudDrive.current.metadata(at: f.root).isUbiquitous)
        #expect(drive.metadata(in: f.library, relativePath: "ghost").availability == .missing)
    }

    @Test func `policy is nested and restored on error`() {
        func policy() -> Int32 { getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) }
        let original = policy()
        #expect(throws: ICloudDownloadError.failed) {
            try ICloudDrive.withoutMaterializing {
                try ICloudDrive.withoutMaterializing {
                    #expect(policy() == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
                }
                #expect(policy() == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
                throw ICloudDownloadError.failed
            }
        }
        #expect(policy() == original)
    }

    @Test func `denied paths never reach provider`() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("private/Note.md")
        try f.make("App.app/Note.md")
        try f.make("dir/file")
        try FileManager.default.createSymbolicLink(at: f.url("link"), withDestinationURL: f.url("dir"))
        try FileManager.default.createSymbolicLink(at: f.url("alias"), withDestinationURL: f.url("dir/file"))
        let drive = ICloudDrive(metadata: { _ in Issue.record("Unexpected provider call"); return Self.remote })
        for path in ["", "private/Note.md", "App.app/Note.md", "dir", "dir//file", "dir/./file", ".file.icloud",
                     "/file", "../file", "file\0.md", "file.bak", "link/file", "alias", "dir/file/"] {
            #expect(drive.metadata(in: f.library, relativePath: path).availability == .inaccessible, "Path: \(path)")
        }
        var unbound = f.library
        unbound.rootIdentity = nil
        #expect(drive.metadata(in: unbound, relativePath: "dir/file").availability == .inaccessible)
    }

    @Test func `only selected file downloads`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        try f.make("other.md")
        let starts = Mutex<[URL]>([])
        let drive = ICloudDrive(metadata: { url in
            starts.withLock { $0.contains(url) } ? Self.local : Self.remote
        }, startDownload: { url in starts.withLock { $0.append(url) } })
        for _ in 0..<2 {
            try await drive.download(in: f.library, relativePath: "note.md", isAuthorized: { true })
        }
        #expect(starts.withLock { $0 } == [f.url("note.md")])
        #expect(drive.metadata(at: f.url("other.md")).needsDownload)
    }

    @Test func `placeholder needs confirmation and yields to logical file`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make(".photo.png.icloud")
        #expect(ICloudDrive.logicalName(forPlaceholder: ".photo.png.icloud") == "photo.png")
        for bad in ["..hidden.icloud", "..icloud", ".a/b.icloud", ".x.icloud.txt"] {
            #expect(ICloudDrive.logicalName(forPlaceholder: bad) == nil)
        }
        #expect(ICloudDrive.system.metadata(in: f.library, relativePath: "photo.png").availability == .missing)
        let drive = ICloudDrive(metadata: { _ in Self.local }, startDownload: { url in
            #expect(url == f.url("photo.png"))
            try f.make("photo.png")
        })
        #expect(drive.metadata(in: f.library, relativePath: "photo.png").needsDownload)
        try await drive.download(in: f.library, relativePath: "photo.png", isAuthorized: { true })
        #expect(drive.metadata(in: f.library, relativePath: "photo.png").isLocal)
    }

    @Test func `join never restarts and times out`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        // Leave time to join and poll. An expired deadline would time out before any restart.
        let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .downloading) },
                                startDownload: { _ in Issue.record("Restarted a download already in progress") })
        await #expect(throws: ICloudDownloadError.timedOut) {
            try await drive.download(in: f.library, relativePath: "note.md", timeout: .milliseconds(500), isAuthorized: { true })
        }
    }

    @Test func `revoke before request`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        let drive = ICloudDrive(metadata: { _ in Self.remote })
        let allowed = Mutex(true)
        await #expect(throws: CancellationError.self) {
            try await drive.download(in: f.library, relativePath: "note.md") {
                allowed.withLock { old in defer { old = false }; return old }
            }
        }
    }

    @Test func `replacement during provider lookup fails closed`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        try f.make("replacement")
        let drive = ICloudDrive(metadata: { url in
            #expect(rename(f.url("replacement").path, url.path) == 0)
            return Self.remote
        })
        await #expect(throws: ICloudDownloadError.unavailable) {
            try await drive.download(in: f.library, relativePath: "note.md", isAuthorized: { true })
        }
    }

    @Test func `classify availability`() {
        let stale = ICloudMetadata(ubiquitous: true, status: .downloaded, downloading: true)
        #expect(stale.isLocal)
        #expect(!stale.needsDownload)
        #expect(stale.checkingDataless(true).needsDownload)
        #expect(ICloudMetadata(ubiquitous: true, status: .current, downloading: false).isLocal)
        #expect(ICloudMetadata(ubiquitous: true, status: .notDownloaded, downloading: false) == Self.remote)
        #expect(ICloudMetadata(ubiquitous: true, status: .notDownloaded, downloading: true).availability == .downloading)
        let pendingStatus = ICloudMetadata(ubiquitous: true, status: nil, downloading: false)
        #expect(pendingStatus.checkingDataless(false).isLocal)
        #expect(pendingStatus.checkingDataless(true).needsDownload)
        #expect(!ICloudMetadata(ubiquitous: true, status: nil, downloading: false, failed: true).isLocal)
        let other = ICloudMetadata(ubiquitous: false, status: nil, downloading: false).checkingDataless(true)
        #expect(!other.isLocal)
        #expect(!other.isUbiquitous)
        #expect(!other.needsDownload)
    }

    @Test func `cancel during wait`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        let drive = ICloudDrive(metadata: { _ in Self.remote }, startDownload: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let task = Task { try await drive.download(in: f.library, relativePath: "note.md", isAuthorized: { true }) }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func `replacement root cannot authorize request`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        let backup = f.root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: backup) }
        let drive = ICloudDrive(metadata: { _ in Self.remote })
        let calls = Mutex(0)
        await #expect(throws: ICloudDownloadError.unavailable) {
            try await drive.download(in: f.library, relativePath: "note.md") {
                if calls.withLock({ $0 += 1; return $0 }) == 2 {
                    do {
                        try FileManager.default.moveItem(at: f.root, to: backup)
                        try f.make("note.md")
                    } catch { Issue.record(error) }
                }
                return true
            }
        }
    }

    @Test func `provider failure and retry`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        let requests = Mutex(0)
        let drive = ICloudDrive(metadata: { _ in
            let count = requests.withLock { $0 }
            return ICloudMetadata(ubiquitous: true, status: count > 1 ? .current : .notDownloaded, downloading: false, failed: count == 1)
        }, startDownload: { _ in requests.withLock { $0 += 1 } })
        await #expect(throws: ICloudDownloadError.failed) {
            try await drive.download(in: f.library, relativePath: "note.md", isAuthorized: { true })
        }
        try await drive.download(in: f.library, relativePath: "note.md", isAuthorized: { true })
        #expect(requests.withLock { $0 } == 2)
        let denied = ICloudDrive(metadata: { _ in Self.remote }, startDownload: { _ in throw CocoaError(.fileReadUnknown) })
        await #expect(throws: ICloudDownloadError.failed) {
            try await denied.download(in: f.library, relativePath: "note.md", isAuthorized: { true })
        }
    }

    @Test func `install during inspection`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make(".note.md.icloud")
        let drive = ICloudDrive(metadata: { url in
            if url.lastPathComponent == ".note.md.icloud" {
                do {
                    try FileManager.default.moveItem(at: url, to: f.url("note.md"))
                } catch { Issue.record(error) }
                return Self.remote
            }
            return Self.local
        })
        try await drive.download(in: f.library, relativePath: "note.md", isAuthorized: { true })
    }

    @Test func `unknown status and inaccessible placeholder`() throws {
        #expect(ICloudMetadata(ubiquitous: true, status: nil, downloading: false).availability == .unavailable)
        #expect(ICloudMetadata(ubiquitous: true, status: nil, downloading: false, directory: true).isLocal)
        let f = try Fixture()
        defer { f.remove() }
        try f.make(".note.md.icloud")
        let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: false, availability: .inaccessible) })
        #expect(drive.metadata(in: f.library, relativePath: "note.md").availability == .inaccessible)
    }

    @Test func `revoke during wait`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("note.md")
        let authorized = Mutex(true)
        let drive = ICloudDrive(metadata: { _ in Self.remote }, startDownload: { _ in
            authorized.withLock { $0 = false }
        })
        await #expect(throws: CancellationError.self) {
            try await drive.download(in: f.library, relativePath: "note.md", isAuthorized: { authorized.withLock { $0 } })
        }
    }

    @Test func `reject replacement after placeholder installation`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make(".note.md.icloud")
        try f.make("replacement")
        let polls = Mutex(0)
        let drive = ICloudDrive(metadata: { url in
            if url.lastPathComponent == "note.md" {
                return polls.withLock { $0 > 1 } ? Self.local : Self.remote
            }
            return Self.remote
        }, startDownload: { _ in try f.make("note.md") })
        await #expect(throws: ICloudDownloadError.unavailable) {
            try await drive.download(in: f.library, relativePath: "note.md", timeout: .seconds(3)) {
                if FileManager.default.fileExists(atPath: f.url("note.md").path),
                   polls.withLock({ $0 += 1; return $0 }) == 2 {
                    #expect(rename(f.url("replacement").path, f.url("note.md").path) == 0)
                }
                return true
            }
        }
    }

    @Test func `mixed case paths respect volume and scope`() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let actual = "Images/foo.png"
        let link = "images/Foo.PNG"
        try f.make(actual)
        let sensitive = try #require(f.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames as Bool?)
        let local = ICloudDrive.system
        #expect(local.canonicalRelativePath(in: f.library, relativePath: actual) == actual)
        #expect(local.canonicalRelativePath(in: f.library, relativePath: link) == (sensitive ? nil : actual))
        let requested = Mutex<[URL]>([])
        let drive = ICloudDrive(metadata: { url in
            #expect(url == f.url(actual))
            return requested.withLock { $0.isEmpty } ? Self.remote : Self.local
        }, startDownload: { url in requested.withLock { $0.append(url) } })
        var excluded = f.library
        excluded.exclusions = ["Images/*.png"]
        #expect(drive.canonicalRelativePath(in: excluded, relativePath: link) == nil)
        try FileManager.default.createSymbolicLink(at: f.url("Alternate"), withDestinationURL: f.url("Images"))
        #expect(drive.canonicalRelativePath(in: f.library, relativePath: "alternate/Foo.PNG") == nil)
        if sensitive {
            #expect(drive.metadata(in: f.library, relativePath: link).availability == .missing)
            return
        }
        #expect(drive.metadata(in: f.library, relativePath: link).needsDownload)
        try await drive.download(in: f.library, relativePath: link, isAuthorized: { true })
        #expect(requested.withLock { $0 } == [f.url(actual)])
    }

    @Test func `mixed case legacy names use logical spelling`() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("Images/.Leaf.PDF.icloud")
        let sensitive = try #require(f.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames as Bool?)
        let drive = ICloudDrive(metadata: { url in
            #expect(url.lastPathComponent == ".Leaf.PDF.icloud")
            return Self.remote
        })
        let path = "images/leaf.pdf"
        #expect(drive.canonicalRelativePath(in: f.library, relativePath: path) == (sensitive ? nil : "Images/Leaf.PDF"))
        #expect(ICloudDrive.system.canonicalRelativePath(in: f.library, relativePath: path) == nil)
        var excluded = f.library
        excluded.exclusions = ["Images/Leaf.PDF"]
        #expect(drive.canonicalRelativePath(in: excluded, relativePath: path) == nil)
    }

    @Test func `reject finder alias before provider`() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("private/target.png")
        let bookmark = try f.url("private/target.png").bookmarkData(options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(bookmark, to: f.url("Alias.png"))
        let drive = ICloudDrive(metadata: { _ in Issue.record("Unexpected alias lookup"); return Self.remote })
        #expect(drive.canonicalRelativePath(in: f.library, relativePath: "Alias.png") == nil)
        #expect(drive.canonicalRelativePath(in: f.library, relativePath: "alias.PNG") == nil)
    }

    @Test func `mixed case link uses listed document identity`() throws {
        let f = try Fixture()
        defer { f.remove() }
        try f.make("Index.md")
        try f.make("Images/.Plan.md.icloud")
        let sensitive = try #require(f.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames as Bool?)
        let source = DocumentID(libraryID: f.library.id, relativePath: "Index.md")
        let target = DocumentID(libraryID: f.library.id, relativePath: "Images/Plan.md")
        let result = ICloudDrive.$current.withValue(ICloudDrive(metadata: { _ in Self.remote })) {
            LibraryFileSystem.resolveLink(href: "images/plan.md#demo", from: source, in: f.library)
        }
        #expect(result == (sensitive ? .missing(path: "images/plan.md") : .libraryDocument(target, fragment: "demo")))
    }
}
