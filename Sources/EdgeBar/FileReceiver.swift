import CryptoKit
import EdgeBarCore
import Foundation

/// Streams incoming file uploads safely into the user-selected portal folder
/// (~/Downloads/Portal/<SenderName>/) with size caps, filename sanitization,
/// byte-offset resume, collision resolution, and SHA-256 verification.
final class FileReceiver: @unchecked Sendable {
    enum ReceiveError: Error, LocalizedError {
        case fileTooLarge(Int64)
        case insufficientStorage(Int64)
        case writeFailed(String)
        case checksumMismatch

        var errorDescription: String? {
            switch self {
            case .fileTooLarge(let maxBytes):
                "File exceeds maximum allowed size (\(ByteCountFormatter.string(fromByteCount: maxBytes, countStyle: .file)))"
            case .insufficientStorage(let needed):
                "Insufficient free disk space (\(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)))"
            case .writeFailed(let reason):
                "Could not write file: \(reason)"
            case .checksumMismatch:
                "File integrity checksum mismatch — partial upload discarded"
            }
        }
    }

    static func defaultDirectory() -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        return downloads.appendingPathComponent("Portal", isDirectory: true)
    }

    private let baseDirectory: URL
    private let senderSubdirectory: String?

    init(destinationDirectory: URL = FileReceiver.defaultDirectory(), senderName: String? = nil) {
        self.baseDirectory = destinationDirectory
        if let senderName, !senderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.senderSubdirectory = PortalFileSecurity.sanitizeFileName(senderName)
        } else {
            self.senderSubdirectory = nil
        }
    }

    var resolvedDirectory: URL {
        if let senderSubdirectory {
            return baseDirectory.appendingPathComponent(senderSubdirectory, isDirectory: true)
        }
        return baseDirectory
    }

    func existingPartialOffset(transferId: String, fileId: String, rawFileName: String) -> Int64 {
        let safeName = PortalFileSecurity.sanitizeFileName(rawFileName)
        let partURL = resumablePartURL(transferId: transferId, fileId: fileId, sanitizedName: safeName)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
              let size = attrs[.size] as? Int64 else {
            return 0
        }
        return max(0, size)
    }

    func beginStream(
        rawFileName: String,
        expectedSize: Int64,
        maxBytes: Int64,
        transferId: String? = nil,
        fileId: String? = nil,
        resumeFromOffset: Int64 = 0,
        expectedSha256: String? = nil
    ) throws -> IncomingFileStream {
        guard PortalFileSecurity.isAllowedFileSize(expectedSize, maxBytes: maxBytes) else {
            throw ReceiveError.fileTooLarge(maxBytes)
        }
        let targetDir = resolvedDirectory
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        if expectedSize > 0,
           let attrs = try? FileManager.default.attributesOfFileSystem(forPath: targetDir.path),
           let freeBytes = attrs[.systemFreeSize] as? Int64,
           freeBytes < Int64(Double(expectedSize - resumeFromOffset) * 1.05) {
            throw ReceiveError.insufficientStorage(expectedSize)
        }

        let safeName = PortalFileSecurity.sanitizeFileName(rawFileName)
        let partURL: URL
        if let transferId, !transferId.isEmpty {
            partURL = resumablePartURL(transferId: transferId, fileId: fileId ?? "0", sanitizedName: safeName)
        } else {
            partURL = targetDir.appendingPathComponent(".\(UUID().uuidString)-\(safeName).part")
        }

        if resumeFromOffset <= 0 || !FileManager.default.fileExists(atPath: partURL.path) {
            guard FileManager.default.createFile(atPath: partURL.path, contents: nil) else {
                throw ReceiveError.writeFailed("Unable to create temporary file")
            }
        }
        let handle = try FileHandle(forUpdating: partURL)
        var initialOffset: Int64 = 0
        if resumeFromOffset > 0 {
            let currentSize = try handle.seekToEnd()
            if Int64(currentSize) >= resumeFromOffset {
                try handle.truncate(atOffset: UInt64(resumeFromOffset))
                try handle.seek(toOffset: UInt64(resumeFromOffset))
                initialOffset = resumeFromOffset
            } else {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
            }
        }

        return IncomingFileStream(
            directory: targetDir,
            sanitizedName: safeName,
            partURL: partURL,
            handle: handle,
            expectedSize: expectedSize,
            maxBytes: maxBytes,
            initialOffset: initialOffset,
            expectedSha256: expectedSha256,
            keepPartialOnAbort: transferId != nil
        )
    }

    private func resumablePartURL(transferId: String, fileId: String, sanitizedName: String) -> URL {
        let safeTid = PortalFileSecurity.sanitizeFileName(transferId)
        let safeFid = PortalFileSecurity.sanitizeFileName(fileId)
        return resolvedDirectory.appendingPathComponent(".\(safeTid)-\(safeFid)-\(sanitizedName).part")
    }
}

final class IncomingFileStream: @unchecked Sendable {
    private let directory: URL
    private let sanitizedName: String
    private let partURL: URL
    private let handle: FileHandle
    private let expectedSize: Int64
    private let maxBytes: Int64
    private let expectedSha256: String?
    private let keepPartialOnAbort: Bool

    private(set) var bytesReceived: Int64
    private var finished = false

    init(
        directory: URL,
        sanitizedName: String,
        partURL: URL,
        handle: FileHandle,
        expectedSize: Int64,
        maxBytes: Int64,
        initialOffset: Int64 = 0,
        expectedSha256: String? = nil,
        keepPartialOnAbort: Bool = false
    ) {
        self.directory = directory
        self.sanitizedName = sanitizedName
        self.partURL = partURL
        self.handle = handle
        self.expectedSize = expectedSize
        self.maxBytes = maxBytes
        self.bytesReceived = initialOffset
        self.expectedSha256 = expectedSha256
        self.keepPartialOnAbort = keepPartialOnAbort
    }

    deinit {
        if !finished {
            try? handle.close()
            if !keepPartialOnAbort {
                try? FileManager.default.removeItem(at: partURL)
            }
        }
    }

    func append(_ data: Data) throws -> Int {
        let nextTotal = bytesReceived + Int64(data.count)
        guard PortalFileSecurity.isAllowedFileSize(nextTotal, maxBytes: maxBytes) else {
            deletePartialAndClose()
            throw FileReceiver.ReceiveError.fileTooLarge(maxBytes)
        }
        try handle.write(contentsOf: data)
        bytesReceived = nextTotal
        return PortalProgressMath.transferPercent(
            bytesReceived: bytesReceived,
            totalBytes: max(expectedSize, bytesReceived)
        )
    }

    func finalize() throws -> (url: URL, sha256: String) {
        try handle.synchronize()
        try handle.close()
        let actualSha = Self.computeSHA256(url: partURL)
        if let expected = expectedSha256?.lowercased(), !expected.isEmpty, actualSha != expected {
            try? FileManager.default.removeItem(at: partURL)
            finished = true
            throw FileReceiver.ReceiveError.checksumMismatch
        }
        let finalURL = PortalFileSecurity.uniqueDestinationURL(
            in: directory,
            sanitizedName: sanitizedName,
            fileExists: { FileManager.default.fileExists(atPath: $0.path) }
        )
        try FileManager.default.moveItem(at: partURL, to: finalURL)
        finished = true
        return (finalURL, actualSha)
    }

    func abort(preservePartialForResume: Bool = false) {
        guard !finished else { return }
        finished = true
        try? handle.close()
        if !(preservePartialForResume && keepPartialOnAbort) {
            try? FileManager.default.removeItem(at: partURL)
        }
    }

    private func deletePartialAndClose() {
        guard !finished else { return }
        finished = true
        try? handle.close()
        try? FileManager.default.removeItem(at: partURL)
    }

    static func computeSHA256(url: URL) -> String {
        guard let reader = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? reader.close() }
        var hasher = SHA256()
        while true {
            let data = (try? reader.read(upToCount: 256 * 1024)) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
