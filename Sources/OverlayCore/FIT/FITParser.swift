import Foundation

/// FITCore decodes and normalizes FIT data for every platform.
public final class FITParser {
    static let maximumFileSizeBytes = 64 * 1024 * 1024
    private let validateCRC: Bool

    public init(validateCRC: Bool = true) {
        self.validateCRC = validateCRC
    }

    public func parse(url: URL) throws -> TelemetrySeries {
        try parseActivity(url: url).series
    }

    public func parse(data: Data) throws -> TelemetrySeries {
        try parseActivity(data: data).series
    }

    public func parseActivity(url: URL) throws -> ParsedActivity {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        if let fileSize = values.fileSize, fileSize > Self.maximumFileSizeBytes {
            throw FITError.fileTooLarge(maximumBytes: Self.maximumFileSizeBytes, actualBytes: fileSize)
        }
        return try parseActivity(data: Data(contentsOf: url))
    }

    public func parseActivity(data: Data) throws -> ParsedActivity {
        guard data.count <= Self.maximumFileSizeBytes else {
            throw FITError.fileTooLarge(maximumBytes: Self.maximumFileSizeBytes, actualBytes: data.count)
        }
        guard data.count >= 14 else { throw FITError.fileTooSmall }
        return try FITCoreReader.parse(data, validateCRC: validateCRC)
    }
}
