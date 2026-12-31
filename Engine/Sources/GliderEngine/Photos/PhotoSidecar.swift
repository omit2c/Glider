import Foundation

/// A small XMP file next to a photo or video, for apps that do not know the lists of Glider.
///
/// It has what Photos shows now. The file next to it stays as it came from the camera, so its own date or place can be
/// another one. The name with the whole name of the file in front is the one that Immich, digiKam and darktable look for. It
/// also keeps a RAW file and its JPEG apart.
enum PhotoSidecar {
    static let ending = ".xmp"

    /// Returns nothing if there is nothing to say. The same item always gets the same contents.
    static func contents(of item: PhotoItem) -> Data? {
        var lines: [String] = []
        if let date = item.created.flatMap({ time($0, item.secondsFromGMT) }) {
            lines += ["<exif:DateTimeOriginal>\(date)</exif:DateTimeOriginal>", "<photoshop:DateCreated>\(date)</photoshop:DateCreated>"]
        }
        if let latitude = item.latitude, let longitude = item.longitude, abs(latitude) <= 90, abs(longitude) <= 180 {
            lines += [
                "<exif:GPSLatitude>\(angle(latitude, "N", "S"))</exif:GPSLatitude>",
                "<exif:GPSLongitude>\(angle(longitude, "E", "W"))</exif:GPSLongitude>",
            ]
        }
        if let caption = item.caption.map(escape), !caption.isEmpty {
            // Two names for the same, because a camera may have written one of them into the file.
            for name in ["dc:description", "tiff:ImageDescription"] {
                lines.append("<\(name)><rdf:Alt><rdf:li xml:lang=\"x-default\">\(caption)</rdf:li></rdf:Alt></\(name)>")
            }
        }
        let keywords = item.keywords.map(escape).filter { !$0.isEmpty }.sorted()
        if !keywords.isEmpty {
            let list = keywords.map { "<rdf:li>\($0)</rdf:li>" }.joined()
            lines += ["<dc:subject><rdf:Bag>\(list)</rdf:Bag></dc:subject>", "<digiKam:TagsList><rdf:Seq>\(list)</rdf:Seq></digiKam:TagsList>"]
        }
        // Other apps have stars and no hearts.
        if item.isFavorite { lines.append("<xmp:Rating>5</xmp:Rating>") }
        guard !lines.isEmpty else { return nil }
        return Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about=""
                xmlns:dc="http://purl.org/dc/elements/1.1/"
                xmlns:digiKam="http://www.digikam.org/ns/1.0/"
                xmlns:exif="http://ns.adobe.com/exif/1.0/"
                xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
                xmlns:tiff="http://ns.adobe.com/tiff/1.0/"
                xmlns:xmp="http://ns.adobe.com/xap/1.0/">
            \(lines.map { "   " + $0 }.joined(separator: "\n"))
              </rdf:Description>
             </rdf:RDF>
            </x:xmpmeta>

            """.utf8)
    }

    /// Nothing without a time zone. A guess would take the place of the right time inside the file.
    private static func time(_ date: Date, _ secondsFromGMT: Int?) -> String? {
        // Older ones can have seconds, which XMP does not know.
        guard let seconds = secondsFromGMT, let zone = TimeZone(secondsFromGMT: seconds / 60 * 60),
              (-62_100_000_000..<253_300_000_000).contains(date.timeIntervalSince1970) else { return nil }
        // Whole milliseconds, as everywhere else.
        let date = Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded() / 1_000)
        let isWhole = date.timeIntervalSince1970.rounded() == date.timeIntervalSince1970
        return date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: !isWhole, timeZone: zone))
    }

    /// Degrees and minutes, as XMP wants them.
    private static func angle(_ value: Double, _ positive: String, _ negative: String) -> String {
        // A millionth of a minute is 2 mm.
        let millionths = Int((abs(value) * 60_000_000).rounded()), minutes = millionths % 60_000_000
        return "\(millionths / 60_000_000)," + String(format: "%d.%06d", minutes / 1_000_000, minutes % 1_000_000) + (value < 0 ? negative : positive)
    }

    /// Also leaves out what no XML file may contain.
    private static func escape(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\t", "\n": result.unicodeScalars.append(scalar)
            case "\r": result += "&#13;"
            case _ where scalar.value < 0x20 || scalar.value == 0xFFFE || scalar.value == 0xFFFF: break
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension PhotoRole {
    /// Far away from the numbers of Photos.
    private static let sidecars = 1_000

    /// Movies of Live Photos belong to the photo, and nobody shows the files for editing.
    fileprivate var hasSidecar: Bool { [.photo, .video, .alternatePhoto, .editedPhoto, .editedVideo].contains(self) }
    var isSidecar: Bool { rawValue >= Self.sidecars }
    fileprivate var sidecar: PhotoRole { .init(rawValue: rawValue + Self.sidecars) }
    fileprivate var owner: PhotoRole { isSidecar ? .init(rawValue: rawValue - Self.sidecars) : self }
}

extension PhotoRegistry.Key {
    /// The key of the XMP file that belongs to this file.
    var sidecar: Self? { role.hasSidecar ? .init(role: role.sidecar, fileExtension: fileExtension, position: position) : nil }
    /// The file that this one describes, or the file itself.
    var owner: Self { .init(role: role.owner, fileExtension: fileExtension, position: position) }
}

extension PhotoRegistry.Place {
    var sidecar: Self? { (try? RelativePath(validating: path.bytes + Array(PhotoSidecar.ending.utf8))).map { .init(area: area, path: $0) } }
}
