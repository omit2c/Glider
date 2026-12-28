extension RuleProfile {
    /// Proposals only: every rule is off until the user turns on its profile.
    public static let builtIn = [development, xcode, python, temporaryFiles, macOS]

    public static let development = profile("development", "Development", folders: [
        "node_modules", "dist", "build", "target", ".gradle", ".next",
    ])
    public static let xcode = profile("xcode", "Xcode", folders: [".build", "DerivedData"])
    public static let python = profile("python", "Python", folders: [
        ".venv", "venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".tox",
    ], extensions: ["pyc"])
    public static let temporaryFiles = profile(
        "temporary", "Temporary files", extensions: ["tmp", "crdownload"], patterns: ["~$*", ".~lock.*#"]
    )
    public static let macOS = profile(
        "macos", "macOS", folders: [".Spotlight-V100", ".fseventsd", ".TemporaryItems", ".Trashes"], patterns: [".DS_Store"]
    )

    private static func profile(
        _ id: String, _ name: String, folders: [String] = [], extensions: [String] = [], patterns: [String] = []
    ) -> RuleProfile {
        let rules = folders.map { Rule(id: "\(id).folder.\($0)", isEnabled: false, kind: .folderName($0)) }
            + extensions.map { Rule(id: "\(id).extension.\($0)", isEnabled: false, kind: .fileExtension($0)) }
            + patterns.map { Rule(id: "\(id).pattern.\($0)", isEnabled: false, kind: .pattern($0)) }
        return RuleProfile(id: id, name: name, rules: rules)
    }
}
