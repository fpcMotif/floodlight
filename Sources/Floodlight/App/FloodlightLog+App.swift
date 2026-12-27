import FloodlightEngine
import os

package extension FloodlightLog {
    static let pasteDelivery = logger(category: "paste-delivery")
    static let searchCoordinator = logger(category: "search-coordinator")
    static let resultActions = logger(category: "result-actions")
    static let appDelegate = logger(category: "app-delegate")
    static let launchAtLogin = logger(category: "launch-at-login")
    static let globalHotKey = logger(category: "global-hotkey")
}
