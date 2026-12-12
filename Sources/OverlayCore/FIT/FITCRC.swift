import CRTOCore
import Foundation

/// Used by synthetic FIT fixture builders in the CLI and app test suites.
enum FITCRC {
    static func compute(_ bytes: Data) -> UInt16 {
        bytes.withUnsafeBytes { buffer in
            rto_fit_crc_v1(buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
    }
}
