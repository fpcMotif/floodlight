import AppKit

/// Presents the standard folder chooser used to pick a new search root.
/// Kept out of `SearchCoordinator` since modal window presentation is shell
/// concern, not search behavior.
@MainActor
enum RootPicker {
    static func choose(currentRoot: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to search"
        panel.message = "Floodlight will search this folder and keep results up to date."
        panel.prompt = "Choose Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = currentRoot

        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    /// Presents the chooser and starts committing the picked folder on `model`.
    static func chooseAndApply(to model: SearchCoordinator) {
        guard let selectedURL = choose(currentRoot: model.rootURL) else { return }
        model.changeRoot(to: selectedURL)
    }

    /// Presents the chooser and resolves to the committed `rootURL` only after
    /// `model.applyRoot` returns `true` (ADR 0007).
    static func chooseAndApplyCommitted(to model: SearchCoordinator) async -> URL? {
        await applyPickedRoot(choose(currentRoot: model.rootURL), to: model)
    }

    static func applyPickedRoot(_ selectedURL: URL?, to model: SearchCoordinator) async -> URL? {
        guard let selectedURL, await model.applyRoot(selectedURL) else { return nil }
        return model.rootURL
    }
}
