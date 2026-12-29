import CryptoKit
import Darwin
import Foundation

/// Streaming chunked AES-256-GCM encryption (`IFV2`), recovery-key wrapping, and key generation
/// for iFinder's Private Vault. Stores opaque extensionless blobs with zero plaintext metadata.
nonisolated enum PrivateVaultCrypto {
    static let magic = Data("IFV2".utf8)
    static let formatVersion: UInt32 = 1
    static let chunkSize = 4 * 1024 * 1024
    static let headerByteCount = 4 + 4 + 4 + 12 // magic + version + chunkSize + baseNonce
    static let maximumFrameBytes = 64 * 1024 * 1024 + 1024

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

    /// Create once and keep the descriptor. Never truncate a path that another process just created.
    static func exclusiveWriter(at destination: URL) throws -> FileHandle {
        let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Open a regular file without following symlinks or blocking on special nodes.
    private static func regularReader(at url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw CryptoError.invalidHeader
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Streams `sourceURL` into `destinationURL` as chunked AES-256-GCM and returns plaintext hash/size.
    static func encryptFile(
        from sourceURL: URL,
        to destinationURL: URL,
        using key: SymmetricKey
    ) throws -> FileIntegrity {
        let reader = try regularReader(at: sourceURL)
        defer { try? reader.close() }
        let writer = try exclusiveWriter(at: destinationURL)
        var finished = false
        defer {
            if !finished {
                try? writer.close()
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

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
            try Task.checkCancellation()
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

        try writer.synchronize()
        try writer.close()
        finished = true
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
        let writer = try exclusiveWriter(at: destinationURL)
        do {
            let integrity = try streamDecrypt(from: sourceURL, using: key, writer: writer)
            try writer.synchronize()
            try writer.close()
            return integrity
        } catch {
            try? writer.close()
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }

    /// Verifies an encrypted blob decrypts completely and matches expected byte count + SHA-256 without writing plaintext to disk.
    static func verifyEncryptedFile(
        at sourceURL: URL,
        using key: SymmetricKey,
        expected: FileIntegrity
    ) throws {
        let actual = try streamDecrypt(from: sourceURL, using: key, writer: nil)
        guard actual == expected else { throw CryptoError.verificationFailed }
    }

    /// Decrypts a small encrypted blob straight into memory (used for images/small text with zero temp files).
    static func decryptToData(
        from sourceURL: URL,
        using key: SymmetricKey,
        maxBytes: Int64 = 64 * 1024 * 1024
    ) throws -> Data {
        guard maxBytes >= 0 else { throw CryptoError.corruptChunk }
        let reader = try regularReader(at: sourceURL)
        defer { try? reader.close() }
        let (baseNonce, storedChunkSize) = try readHeader(from: reader)
        let headerFrameLimit = Int(storedChunkSize) + 28
        var output = Data()
        var chunkIndex: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let remaining = maxBytes - Int64(output.count)
            guard remaining >= 0 else { throw CryptoError.corruptChunk }
            let budgetFrameLimit = remaining >= Int64(Self.maximumFrameBytes - 28)
                ? Self.maximumFrameBytes
                : Int(remaining) + 28
            guard let frame = try readNextFrame(
                from: reader, maxFrameBytes: min(headerFrameLimit, budgetFrameLimit))
            else {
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

    /// The original writer emits fixed-size frames except for the last. Validate the
    /// declared size against the encrypted catalog before serving a partial media read.
    static func mediaChunk(
        at offset: Int64, length: Int64, from url: URL, using key: SymmetricKey
    ) throws -> (start: Int64, data: Data) {
        guard offset >= 0, offset < length else { throw CryptoError.truncatedStream }
        let file = try regularReader(at: url)
        defer { try? file.close() }
        let (baseNonce, width) = try readHeader(from: file)
        guard width == chunkSize else { throw CryptoError.invalidHeader }
        let stride = Int64(width)
        let index = offset / stride
        let start = index * stride
        let frames = 1 + (length - 1) / stride
        // Four bytes of frame length, twelve bytes of nonce and a sixteen-byte tag.
        let overhead = UInt64(headerByteCount) + UInt64(frames) * 32
        guard try file.seekToEnd() == UInt64(length) + overhead else { throw CryptoError.truncatedStream }
        try file.seek(toOffset: UInt64(headerByteCount) + UInt64(start) + UInt64(index) * 32)
        let count = min(stride, length - start)
        let expectedFrameBytes = Int(count) + 28
        guard let frame = try readNextFrame(from: file, maxFrameBytes: expectedFrameBytes),
            frame.count == expectedFrameBytes
        else {
            throw CryptoError.corruptChunk
        }
        let box = try AES.GCM.SealedBox(combined: frame)
        let nonce = try makeChunkNonce(baseNonce: baseNonce, index: UInt64(index))
        guard Data(box.nonce) == Data(nonce) else { throw CryptoError.corruptChunk }
        let aad = makeChunkAAD(index: UInt64(index), isLast: index == frames - 1)
        return (start, try AES.GCM.open(box, using: key, authenticating: aad))
    }

    private static func streamDecrypt(
        from sourceURL: URL, using key: SymmetricKey, writer: FileHandle?
    ) throws -> FileIntegrity {
        let reader = try regularReader(at: sourceURL)
        defer { try? reader.close() }
        let (baseNonce, storedChunkSize) = try readHeader(from: reader)
        let headerFrameLimit = Int(storedChunkSize) + 28
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var chunkIndex: UInt64 = 0

        while true {
            try Task.checkCancellation()
            guard let frame = try readNextFrame(from: reader, maxFrameBytes: headerFrameLimit) else {
                throw CryptoError.truncatedStream
            }
            let peek = try reader.read(upToCount: 1) ?? Data()
            let isLast = peek.isEmpty
            let nonce = try makeChunkNonce(baseNonce: baseNonce, index: chunkIndex)
            let aad = makeChunkAAD(index: chunkIndex, isLast: isLast)
            let box = try AES.GCM.SealedBox(combined: frame)
            guard Data(box.nonce) == Data(nonce) else { throw CryptoError.corruptChunk }
            let plain = try AES.GCM.open(box, using: key, authenticating: aad)
            hasher.update(data: plain)
            totalBytes += Int64(plain.count)
            try writer?.write(contentsOf: plain)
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

    private static func readNextFrame(
        from reader: FileHandle,
        maxFrameBytes: Int = maximumFrameBytes
    ) throws -> Data? {
        let limit = min(maxFrameBytes, maximumFrameBytes)
        guard limit >= 28 else { throw CryptoError.corruptChunk }
        guard let lenData = try reader.read(upToCount: 4), !lenData.isEmpty else { return nil }
        guard lenData.count == 4 else { throw CryptoError.truncatedStream }
        let frameLen = readUInt32BE(lenData, at: 0)
        guard frameLen >= 28, UInt64(frameLen) <= UInt64(limit) else {
            throw CryptoError.corruptChunk
        }
        let count = Int(frameLen)
        guard let frame = try reader.read(upToCount: count), frame.count == count else {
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
