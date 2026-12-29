import CryptoKit
import Foundation

enum Checksum {
    static func sha256(of data: Data) -> [UInt8] { Array(SHA256.hash(data: data)) }

    /// Reads blocks until `read` returns 0. `checkpoint` is called before each of them.
    static func sha256(
        checkpoint: () throws -> Void, read: (UnsafeMutableRawBufferPointer) throws -> Int
    ) throws -> [UInt8] {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        while true {
            try checkpoint()
            let count = try read(buffer)
            if count == 0 { return Array(hash.finalize()) }
            hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        }
    }
}
