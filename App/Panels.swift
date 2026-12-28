import AppKit
import UniformTypeIdentifiers

/// The system's folder picker. Choosing a folder there also gives Glider access to it.
@MainActor enum Panels {
    static func folders(_ prompt: String, message: String, several: Bool = false, from folder: URL? = nil) async -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = several
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = folder
        let answer: NSApplication.ModalResponse
        if let window = NSApp.keyWindow { answer = await panel.beginSheetModal(for: window) } else { answer = await panel.begin() }
        return answer == .OK ? panel.urls : []
    }

    static func newFile(named name: String, type: UTType) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        let answer: NSApplication.ModalResponse
        if let window = NSApp.keyWindow { answer = await panel.beginSheetModal(for: window) } else { answer = await panel.begin() }
        return answer == .OK ? panel.url : nil
    }

    static func folder(_ prompt: String, message: String, from folder: URL? = nil) async -> URL? {
        await folders(prompt, message: message, from: folder).first
    }
}
