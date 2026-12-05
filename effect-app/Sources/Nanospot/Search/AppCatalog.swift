import Foundation

struct InstalledApp: Equatable, Sendable {
    let path: String
    let title: String
    /// The title plus the bundle's CFBundleDisplayName and CFBundleName, each once.
    let names: [String]
}

enum AppCatalog {
    static var defaultFolders: [URL] {
        ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities"]
            .map { URL(fileURLWithPath: $0) }
            + [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
    }

    /// Every `*.app` directly inside each folder. A symlink counts when it points to a directory.
    static func scan(_ folders: [URL]) -> [InstalledApp] {
        let files = FileManager.default
        var seen = Set<String>()
        var apps: [InstalledApp] = []
        for folder in folders {
            let entries = (try? files.contentsOfDirectory(atPath: folder.path)) ?? []
            for entry in entries.sorted() where entry.hasSuffix(".app") && entry.count > 4 {
                let path = folder.appendingPathComponent(entry).path
                var isDirectory: ObjCBool = false
                guard files.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
                      seen.insert(path).inserted else { continue }
                apps.append(app(at: path))
            }
        }
        return apps
    }

    static func app(at path: String) -> InstalledApp {
        let display = FileManager.default.displayName(atPath: path)
        let title = display.hasSuffix(".app") ? String(display.dropLast(4)) : display
        let info = NSDictionary(contentsOfFile: (path as NSString).appendingPathComponent("Contents/Info.plist"))
        var names = [title]
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            guard let name = info?[key] as? String, !name.isEmpty,
                  !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
            names.append(name)
        }
        return InstalledApp(path: path, title: title, names: names)
    }
}
