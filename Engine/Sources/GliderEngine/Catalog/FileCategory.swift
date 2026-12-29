import UniformTypeIdentifiers

/// What kind of file something is, as people would sort their files.
public enum FileCategory: Hashable, Sendable, CaseIterable {
    case pictures, videos, audio, documents, code, archives, other

    /// Decided here, because macOS either does not know them without another app or sees something else in them.
    private static let known: [String: Self] = {
        let groups: [(Self, String)] = [
            (.pictures, "psd psb ai sketch fig xcf afphoto afdesign xmp aae"),
            (.videos, "mkv webm wmv flv mts m2ts"),
            (.audio, "ogg opus wma logicx band als"),
            (.documents, "pages numbers key doc docx xls xlsx ppt pptx odt ods odp md markdown tex bib epub mobi csv tsv one eml"),
            (.code, "ts tsx jsx mjs cjs vue svelte rs go kt kts dart lua r jl scala ex exs hs sql graphql ipynb toml ini lock map wasm css scss sass less html htm"),
            (.archives, "7z rar xz zst lz4 tgz txz iso img pkg deb rpm jar war whl"),
        ]
        return groups.reduce(into: [:]) { known, group in for type in group.1.split(separator: " ") { known[String(type)] = group.0 } }
    }()

    public init(fileExtension: String) {
        let name = fileExtension.lowercased()
        if let known = Self.known[name] {
            self = known
            return
        }
        guard !name.isEmpty, let type = UTType(filenameExtension: name), !type.isDynamic else {
            self = .other
            return
        }
        let groups: [(Self, [UTType])] = [
            (.pictures, [.image]), (.videos, [.movie, .video]), (.audio, [.audio]), (.archives, [.archive, .diskImage]),
            (.code, [.sourceCode, .script, .json, .xml, .yaml, .propertyList, .html]),
            (.documents, [.text, .pdf, .compositeContent, .spreadsheet, .presentation, .contact, .calendarEvent, .message]),
        ]
        self = groups.first { $0.1.contains(where: type.conforms) }?.0 ?? .other
    }

    /// Lower case. Empty for a hidden file such as `.zshrc` and for anything too long to be one.
    static func fileExtension(of name: [UInt8]) -> [UInt8] {
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > 0, name.count - dot <= 11 else { return [] }
        return name[(dot + 1)...].map { (65...90).contains($0) ? $0 + 32 : $0 }
    }
}
