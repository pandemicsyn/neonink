import CryptoKit
import Foundation

/// Bounded-memory streaming SHA-256 content revision hasher.
public enum DocumentRevisionHasher {
    public static let defaultChunkSize: Int = 64 * 1024 // 64 KiB
    public static let emptyContentRevision: String = sha256Hex(data: Data())

    /// Returns `true` when `revision` is a 64-character lowercase hexadecimal SHA-256 digest.
    public static func isValidRevision(_ revision: some StringProtocol) -> Bool {
        let utf8 = revision.utf8
        guard utf8.count == 64 else {
            return false
        }
        for byte in utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39 // '0'...'9'
            let isLowerHex = byte >= 0x61 && byte <= 0x66 // 'a'...'f'
            guard isDigit || isLowerHex else {
                return false
            }
        }
        return true
    }

    /// Computes a lowercase 64-character SHA-256 hex digest for in-memory bytes.
    public static func sha256Hex(data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return hexString(for: digest)
    }

    package static func hexString(for digest: SHA256.Digest) -> String {
        var output = String()
        output.reserveCapacity(64)
        for byte in digest {
            let high = hexDigits[Int(byte >> 4)]
            let low = hexDigits[Int(byte & 0x0F)]
            output.append(high)
            output.append(low)
        }
        return output
    }

    private static let hexDigits: [Character] = Array("0123456789abcdef")
}
