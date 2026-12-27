import os

/// Canonical `os.Logger` registry for FloodlightEngine.
///
/// Every diagnostic logger and signpost in the package shares `subsystem` so
/// Console.app and `log stream --predicate 'subsystem == "com.floodlight.app"'`
/// capture cross-module flows under one filter. App-shell categories live in
/// `FloodlightLog+App.swift` so shell names never leak into the engine.
package enum FloodlightLog {
    package static let subsystem = "com.floodlight.app"

    package static func logger(category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    package static let clipboardHistory = logger(category: "clipboard-history")
    package static let sourceSearch = logger(category: "source-search")
}
