import Darwin
import Foundation

/// Descriptor-pinned `LibraryRootIdentity` checks shared across human editing and review
/// verification flows. Reads `(st_dev, st_ino)` and volume UUID directly from an already-pinned
/// directory file descriptor (`fstat` + `fgetattrlist`) without path re-resolution.
enum PinnedRootIdentityGuard {
    /// Captures the stable on-disk identity of an already-opened directory descriptor.
    /// Returns `nil` if `fd` is invalid or does not refer to a directory.
    static func captureIdentity(ofDirectoryFD fd: Int32) -> LibraryRootIdentity? {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        return LibraryRootIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino),
            volumeUUID: volumeUUID(forFD: fd)
        )
    }

    /// Returns `true` when `expectedIdentity` is `nil` (legacy record compatibility) or matches
    /// `liveRootIdentity`.
    static func matchesBoundRootIdentity(
        _ expectedIdentity: LibraryRootIdentity?,
        liveRootIdentity: LibraryRootIdentity
    ) -> Bool {
        guard let expectedIdentity else {
            return true
        }
        return expectedIdentity.matches(liveRootIdentity)
    }

    /// Returns `true` when `expectedIdentity` is `nil` (legacy record compatibility) or matches
    /// the identity captured directly from `pinnedRootFD`.
    static func matchesBoundRootIdentity(
        _ expectedIdentity: LibraryRootIdentity?,
        pinnedRootFD: Int32
    ) -> Bool {
        guard expectedIdentity != nil else {
            return true
        }
        guard let actualIdentity = captureIdentity(ofDirectoryFD: pinnedRootFD) else {
            return false
        }
        return matchesBoundRootIdentity(expectedIdentity, liveRootIdentity: actualIdentity)
    }

    /// Verifies that every available bound `LibraryRootIdentity` on `callerLibrary` and
    /// `authorizedLibrary` matches the identity of `pinnedRootFD`.
    /// Preserves `nil` legacy compatibility when neither record carries a bound identity.
    static func verifyBoundRootIdentity(
        callerLibrary: LibraryRecord,
        authorizedLibrary: LibraryRecord,
        pinnedRootFD: Int32,
        expectedLibraryID: UUID
    ) throws {
        let callerIdentity = callerLibrary.rootIdentity
        let authorizedIdentity = authorizedLibrary.rootIdentity
        guard callerIdentity != nil || authorizedIdentity != nil else {
            return
        }
        guard let actualIdentity = captureIdentity(ofDirectoryFD: pinnedRootFD),
              matchesBoundRootIdentity(callerIdentity, liveRootIdentity: actualIdentity),
              matchesBoundRootIdentity(authorizedIdentity, liveRootIdentity: actualIdentity) else {
            throw DocumentWriteError.rootIdentityChanged(libraryID: expectedLibraryID)
        }
    }

    /// Reads the persistent volume UUID directly from `fd` via `fgetattrlist(ATTR_VOL_UUID)`.
    private static func volumeUUID(forFD fd: Int32) -> String? {
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        attrList.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)

        var buffer = [UInt8](repeating: 0, count: 64)
        let status = buffer.withUnsafeMutableBytes { rawBuffer -> Int32 in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return Darwin.fgetattrlist(fd, &attrList, baseAddress, rawBuffer.count, 0)
        }
        guard status == 0 else {
            return nil
        }

        return buffer.withUnsafeBytes { rawBuffer -> String? in
            let headerSize = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
            let uuidSize = MemoryLayout<uuid_t>.size
            let minimumSize = headerSize + uuidSize
            guard rawBuffer.count >= minimumSize else {
                return nil
            }

            let returnedLength = rawBuffer.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            guard Int(returnedLength) >= minimumSize else {
                return nil
            }

            let returnedAttrs = rawBuffer.loadUnaligned(
                fromByteOffset: MemoryLayout<UInt32>.size,
                as: attribute_set_t.self
            )
            guard (returnedAttrs.volattr & attrgroup_t(ATTR_VOL_UUID)) != 0 else {
                return nil
            }

            let uuidBytes = rawBuffer[headerSize..<(headerSize + uuidSize)]
            guard uuidBytes.contains(where: { $0 != 0 }) else {
                return nil
            }

            let rawUUID = rawBuffer.loadUnaligned(fromByteOffset: headerSize, as: uuid_t.self)
            return UUID(uuid: rawUUID).uuidString
        }
    }
}
