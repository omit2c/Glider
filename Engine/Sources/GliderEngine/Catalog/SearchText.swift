import Foundation
import SQLite3

/// Compares text the way people read it: without letter case, and with every Unicode spelling of a
/// character being equal. Nothing folded is stored, so a newer Unicode version cannot make a catalog stale.
enum SearchText {
    static func fold(_ bytes: [UInt8]) -> [UInt8] {
        if bytes.allSatisfy({ $0 < 0x80 }) {
            return bytes.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }
        }
        let text = String(decoding: bytes, as: UTF8.self).folding(options: .caseInsensitive, locale: nil)
        return Array(text.precomposedStringWithCanonicalMapping.utf8)
    }

    private static func contains(_ text: [UInt8], _ part: [UInt8]) -> Bool {
        memmem(text, text.count, part, part.count) != nil
    }

    /// Adds `search_rank(parent, name, folded text)`: 2 if the name matches, 1 if only the path does, else 0.
    static func register(in handle: OpaquePointer) -> Int32 {
        let flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_DIRECTONLY
        return sqlite3_create_function_v2(handle, "search_rank", 3, flags, nil, { context, _, values in
            func bytes(_ index: Int) -> [UInt8] {
                let value = values![index]
                let start = sqlite3_value_blob(value)
                return Array(UnsafeRawBufferPointer(start: start, count: Int(sqlite3_value_bytes(value))))
            }
            let parent = bytes(0), name = bytes(1), text = bytes(2)
            let rank: Int32 = SearchText.contains(SearchText.fold(name), text) ? 2
                : SearchText.contains(SearchText.fold(Catalog.join(parent, name)), text) ? 1 : 0
            sqlite3_result_int(context, rank)
        }, nil, nil, nil)
    }
}
