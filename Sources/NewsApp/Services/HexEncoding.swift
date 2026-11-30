import Foundation

/// Lowercase-hex rendering for digest bytes. The `String(format: "%02x")`
/// per-byte shape it replaces routes every byte through CVarArg/NSString
/// formatting — roughly 50× slower, and the sync layer hashes every
/// read/starred article through it on launch staging and send batches.
enum HexEncoding {
    private static let digits = Array("0123456789abcdef".utf8)

    static func string<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
