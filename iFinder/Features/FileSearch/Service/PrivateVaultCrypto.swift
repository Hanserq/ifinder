import CryptoKit
import Foundation

/// Streaming chunked AES-256-GCM encryption (`IFV2`), recovery-key wrapping, and key generation
/// for iFinder's Private Vault. Stores opaque extensionless blobs with zero plaintext metadata.
nonisolated enum PrivateVaultCrypto {
    static let magic = Data("IFV2".utf8)
    static let formatVersion: UInt32 = 1
    static let chunkSize = 4 * 1024 * 1024
    static let headerByteCount = 4 + 4 + 4 + 12 // magic + version + chunkSize + baseNonce

    struct FileIntegrity: Equatable, Sendable {
        let byteSize: Int64
        let sha256Hex: String
    }

    struct WrappedKeyRecord: Codable, Equatable, Sendable {
        let version: Int
        let saltBase64: String
        let sealedKeyBase64: String
    }

    enum CryptoError: Error, LocalizedError {
        case invalidHeader
        case truncatedStream
        case corruptChunk
        case invalidKey
        case invalidRecoveryCode
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .invalidHeader: "Vault file header is unreadable or unsupported."
            case .truncatedStream: "Vault file is incomplete or truncated."
            case .corruptChunk: "Vault file integrity check failed."
            case .invalidKey: "Vault encryption key is invalid."
            case .invalidRecoveryCode: "Recovery code didn’t unlock this vault."
            case .verificationFailed: "Encrypted copy didn’t match the original file."
            }
        }
    }

    static func generateMasterKey() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    static func keyData(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    static func keyFromData(_ data: Data) throws -> SymmetricKey {
        guard data.count == 32 else { throw CryptoError.invalidKey }
        return SymmetricKey(data: data)
    }

    /// Generates a human-friendly 256-bit recovery code formatted in 4-char hex groups.
    static func generateRecoveryCode() -> String {
        let bytes = randomBytes(count: 32)
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        var groups: [String] = []
        groups.reserveCapacity(hex.count / 4)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex
            groups.append(String(hex[index..<next]))
            index = next
        }
        return groups.joined(separator: "-")
    }

    static func normalizeRecoveryCode(_ code: String) -> Data? {
        let cleaned = code.uppercased().filter { $0.isHexDigit }
        guard cleaned.count == 64 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let value = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            bytes.append(value)
            idx = next
        }
        return Data(bytes)
    }

    static func wrapMasterKey(_ masterKey: SymmetricKey, recoveryCode: String) throws -> WrappedKeyRecord {
        guard let recoveryBytes = normalizeRecoveryCode(recoveryCode) else {
            throw CryptoError.invalidRecoveryCode
        }
        let salt = randomBytes(count: 32)
        let wrappingKey = deriveWrappingKey(recoveryBytes: recoveryBytes, salt: salt)
        let sealed = try AES.GCM.seal(keyData(masterKey), using: wrappingKey)
        guard let combined = sealed.combined else { throw CryptoError.corruptChunk }
        return WrappedKeyRecord(
            version: 1,
            saltBase64: salt.base64EncodedString(),
            sealedKeyBase64: combined.base64EncodedString())
    }

    static func unwrapMasterKey(from record: WrappedKeyRecord, recoveryCode: String) throws -> SymmetricKey {
        guard let recoveryBytes = normalizeRecoveryCode(recoveryCode),
            let salt = Data(base64Encoded: record.saltBase64),
            let combined = Data(base64Encoded: record.sealedKeyBase64)
        else { throw CryptoError.invalidRecoveryCode }
        let wrappingKey = deriveWrappingKey(recoveryBytes: recoveryBytes, salt: salt)
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(combined: combined)
            let rawKey = try AES.GCM.open(box, using: wrappingKey)
            return try keyFromData(rawKey)
        } catch {
            throw CryptoError.invalidRecoveryCode
        }
    }

    private static func deriveWrappingKey(recoveryBytes: Data, salt: Data) -> SymmetricKey {
        let inputKey = SymmetricKey(data: recoveryBytes)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: Data("ifinder-private-vault-recovery-v1".utf8),
            outputByteCount: 32)
    }

    static func sealData(_ plaintext: Data, using key: SymmetricKey, aad: Data = Data()) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = sealed.combined else { throw CryptoError.corruptChunk }
        return combined
    }

    static func openData(_ combined: Data, using key: SymmetricKey, aad: Data = Data()) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw CryptoError.corruptChunk
        }
    }

    /// Streams `sourceURL` into `destinationURL` as chunked AES-256-GCM and returns plaintext hash/size.
    static func encryptFile(
        from sourceURL: URL,
        to destinationURL: URL,
        using key: SymmetricKey
    ) throws -> FileIntegrity {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CryptoError.corruptChunk }

        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer { try? writer.close() }

        let baseNonce = randomBytes(count: 12)
        var header = Data()
        header.reserveCapacity(headerByteCount)
        header.append(magic)
        appendUInt32BE(formatVersion, to: &header)
        appendUInt32BE(UInt32(chunkSize), to: &header)
        header.append(baseNonce)
        try writer.write(contentsOf: header)

        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var chunkIndex: UInt64 = 0
        var pendingChunk = try reader.read(upToCount: chunkSize) ?? Data()

        while true {
            let nextChunk = try reader.read(upToCount: chunkSize) ?? Data()
            let isLast = nextChunk.isEmpty
            hasher.update(data: pendingChunk)
            totalBytes += Int64(pendingChunk.count)

            let nonce = try makeChunkNonce(baseNonce: baseNonce, index: chunkIndex)
            let aad = makeChunkAAD(index: chunkIndex, isLast: isLast)
            let sealed = try AES.GCM.seal(pendingChunk, using: key, nonce: nonce, authenticating: aad)
            guard let combined = sealed.combined else { throw CryptoError.corruptChunk }
            var frameLen = Data()
            appendUInt32BE(UInt32(combined.count), to: &frameLen)
            try writer.write(contentsOf: frameLen)
            try writer.write(contentsOf: combined)

            if isLast { break }
            pendingChunk = nextChunk
            chunkIndex &+= 1
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return FileIntegrity(byteSize: totalBytes, sha256Hex: digest)
    }

    /// Decrypts a chunked `IFV2` file to `destinationURL`, verifying every chunk and EOF marker.
    @discardableResult
    static func decryptFile(
        from sourceURL: URL,
        to destinationURL: URL,
        using key: SymmetricKey
    ) throws -> FileIntegrity {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CryptoError.corruptChunk }

        do {
            let integrity = try streamDecrypt(from: sourceURL, using: key) { chunk, writer in
                try writer.write(contentsOf: chunk)
            } destinationURL: { destinationURL }
            return integrity
        } catch {
            try? fm.removeItem(at: destinationURL)
            throw error
        }
    }

    /// Verifies an encrypted blob decrypts completely and matches expected byte count + SHA-256 without writing plaintext to disk.
    static func verifyEncryptedFile(
        at sourceURL: URL,
        using key: SymmetricKey,
        expected: FileIntegrity
    ) throws {
        let actual = try streamDecryptNoOutput(from: sourceURL, using: key)
        guard actual == expected else { throw CryptoError.verificationFailed }
    }

    /// Decrypts a small encrypted blob straight into memory (used for images/small text with zero temp files).
    static func decryptToData(
        from sourceURL: URL,
        using key: SymmetricKey,
        maxBytes: Int64 = 64 * 1024 * 1024
    ) throws -> Data {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        let (baseNonce, _) = try readHeader(from: reader)
        var output = Data()
        var chunkIndex: UInt64 = 0
        while true {
            guard let frame = try readNextFrame(from: reader) else {
                throw CryptoError.truncatedStream
            }
            let atEOF = try reader.read(upToCount: 1) ?? Data()
            let isLast = atEOF.isEmpty
            let nonce = try makeChunkNonce(baseNonce: baseNonce, index: chunkIndex)
            let aad = makeChunkAAD(index: chunkIndex, isLast: isLast)
            do {
                let box = try AES.GCM.SealedBox(combined: frame)
                guard Data(box.nonce) == Data(nonce) else { throw CryptoError.corruptChunk }
                let plain = try AES.GCM.open(box, using: key, authenticating: aad)
                guard Int64(output.count) + Int64(plain.count) <= maxBytes else {
                    throw CryptoError.corruptChunk
                }
                output.append(plain)
            } catch {
                throw CryptoError.corruptChunk
            }
            if isLast { break }
            try reader.seek(toOffset: reader.offset() - 1)
            chunkIndex &+= 1
        }
        return output
    }

    private static func streamDecryptNoOutput(
        from sourceURL: URL,
        using key: SymmetricKey
    ) throws -> FileIntegrity {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        let (baseNonce, _) = try readHeader(from: reader)
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var chunkIndex: UInt64 = 0

        while true {
            guard let frame = try readNextFrame(from: reader) else {
                throw CryptoError.truncatedStream
            }
            let peek = try reader.read(upToCount: 1) ?? Data()
            let isLast = peek.isEmpty
            let nonce = try makeChunkNonce(baseNonce: baseNonce, index: chunkIndex)
            let aad = makeChunkAAD(index: chunkIndex, isLast: isLast)
            do {
                let box = try AES.GCM.SealedBox(combined: frame)
                guard Data(box.nonce) == Data(nonce) else { throw CryptoError.corruptChunk }
                let plain = try AES.GCM.open(box, using: key, authenticating: aad)
                hasher.update(data: plain)
                totalBytes += Int64(plain.count)
            } catch {
                throw CryptoError.corruptChunk
            }
            if isLast { break }
            try reader.seek(toOffset: reader.offset() - 1)
            chunkIndex &+= 1
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return FileIntegrity(byteSize: totalBytes, sha256Hex: digest)
    }

    private static func streamDecrypt(
        from sourceURL: URL,
        using key: SymmetricKey,
        write: (Data, FileHandle) throws -> Void,
        destinationURL: () -> URL
    ) throws -> FileIntegrity {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: destinationURL())
        defer { try? writer.close() }
        let (baseNonce, _) = try readHeader(from: reader)
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var chunkIndex: UInt64 = 0

        while true {
            guard let frame = try readNextFrame(from: reader) else {
                throw CryptoError.truncatedStream
            }
            let peek = try reader.read(upToCount: 1) ?? Data()
            let isLast = peek.isEmpty
            let nonce = try makeChunkNonce(baseNonce: baseNonce, index: chunkIndex)
            let aad = makeChunkAAD(index: chunkIndex, isLast: isLast)
            do {
                let box = try AES.GCM.SealedBox(combined: frame)
                guard Data(box.nonce) == Data(nonce) else { throw CryptoError.corruptChunk }
                let plain = try AES.GCM.open(box, using: key, authenticating: aad)
                hasher.update(data: plain)
                totalBytes += Int64(plain.count)
                try write(plain, writer)
            } catch {
                throw CryptoError.corruptChunk
            }
            if isLast { break }
            try reader.seek(toOffset: reader.offset() - 1)
            chunkIndex &+= 1
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return FileIntegrity(byteSize: totalBytes, sha256Hex: digest)
    }

    private static func readHeader(from reader: FileHandle) throws -> (Data, UInt32) {
        guard let header = try reader.read(upToCount: headerByteCount),
            header.count == headerByteCount
        else { throw CryptoError.invalidHeader }
        guard header.prefix(4) == magic else { throw CryptoError.invalidHeader }
        let version = readUInt32BE(header, at: 4)
        guard version == formatVersion else { throw CryptoError.invalidHeader }
        let storedChunkSize = readUInt32BE(header, at: 8)
        guard storedChunkSize > 0, storedChunkSize <= 64 * 1024 * 1024 else {
            throw CryptoError.invalidHeader
        }
        return (Data(header.suffix(12)), storedChunkSize)
    }

    private static func readNextFrame(from reader: FileHandle) throws -> Data? {
        guard let lenData = try reader.read(upToCount: 4), !lenData.isEmpty else { return nil }
        guard lenData.count == 4 else { throw CryptoError.truncatedStream }
        let frameLen = Int(readUInt32BE(lenData, at: 0))
        guard frameLen >= 28, frameLen <= 64 * 1024 * 1024 + 1024 else {
            throw CryptoError.corruptChunk
        }
        guard let frame = try reader.read(upToCount: frameLen), frame.count == frameLen else {
            throw CryptoError.truncatedStream
        }
        return frame
    }

    private static func makeChunkNonce(baseNonce: Data, index: UInt64) throws -> AES.GCM.Nonce {
        var bytes = [UInt8](baseNonce)
        var be = index.bigEndian
        withUnsafeBytes(of: &be) { raw in
            for i in 0..<8 {
                bytes[4 + i] ^= raw[i]
            }
        }
        return try AES.GCM.Nonce(data: bytes)
    }

    private static func makeChunkAAD(index: UInt64, isLast: Bool) -> Data {
        var aad = Data()
        aad.reserveCapacity(4 + 8 + 1)
        aad.append(magic)
        var be = index.bigEndian
        withUnsafeBytes(of: &be) { aad.append(contentsOf: $0) }
        aad.append(isLast ? 1 : 0)
        return aad
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let slice = data.dropFirst(offset).prefix(4)
        return slice.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return Data(bytes)
    }
}
