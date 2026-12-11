#!/bin/sh
# Compiler gate: build every target with warnings promoted to errors.
#
# Warnings-as-errors is a flag here rather than a package setting so that an
# exploratory local `swift build` stays lenient — you can leave an unused
# variable in place while you are still thinking. Strict concurrency checking
# is the opposite: it lives in Package.swift, because a data race is not
# something to be lenient about while thinking.
#
# On macOS (`Darwin`), `swift build --build-tests` compiles every target and
# test bundle against the macOS SDK. On Linux agents/containers where AppKit,
# SwiftUI, and CFFF prebuilt xcframeworks are unavailable, we emit minimal
# ephemeral module interfaces in a scratch directory and compile
# `FloodlightEngine`, `FloodlightTestSupport`, and non-UI `Floodlight` shell
# sources under the exact Swift 6 strict-concurrency + `-warnings-as-errors`
# flags from `Package.swift`.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROJECT_DIR=$(dirname "$SCRIPT_DIR")

cd "$PROJECT_DIR"

os_name=$(uname -s)

if [ "$os_name" = "Darwin" ]; then
    if swift build --build-tests -Xswiftc -warnings-as-errors; then
        echo "check-build: builds clean with warnings-as-errors and strict concurrency"
        exit 0
    else
        echo "check-build: fix the diagnostics above — warnings are errors in the gate" >&2
        exit 1
    fi
fi

if [ "$os_name" != "Linux" ]; then
    echo "check-build: unsupported host OS '$os_name'" >&2
    exit 1
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "check-build: swiftc not found on PATH" >&2
    exit 1
fi

if [ ! -f /usr/include/sqlite3.h ]; then
    echo "check-build: /usr/include/sqlite3.h is required on Linux (install libsqlite3-dev)" >&2
    exit 1
fi

work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
trap 'rm -rf "$work_dir"; exit 130' INT
trap 'rm -rf "$work_dir"; exit 143' TERM

shims_dir="$work_dir/shims"
modules_dir="$work_dir/modules"
sqlite_dir="$work_dir/sqlite"
mkdir -p "$shims_dir" "$modules_dir" "$sqlite_dir"

cat > "$sqlite_dir/module.modulemap" <<'EOF'
module SQLite3 [system] {
    header "/usr/include/sqlite3.h"
    export *
}
EOF

cat > "$shims_dir/Darwin.swift" <<'EOF'
@_exported import Glibc

public func getrusage(_ who: __rusage_who, _ usage: UnsafeMutablePointer<rusage>!) -> Int32 {
    Glibc.getrusage(Int32(who.rawValue), usage)
}
EOF

cat > "$shims_dir/os.swift" <<'EOF'
import Foundation

public let osLogStringSectionName = "__TEXT,__oslogstring,cstring_literals"

public final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State
    public init(initialState: State) { self.state = initialState }
    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
    public func withLock<R>(_ keyPath: KeyPath<State, R>) -> R {
        lock.lock()
        defer { lock.unlock() }
        return state[keyPath: keyPath]
    }
}

public enum OSLogPrivacy: Sendable { case auto, `public`, `private`, sensitive }

public struct OSLogInterpolation: StringInterpolationProtocol, Sendable {
    public var storage = ""
    public init(literalCapacity: Int, interpolationCount: Int) {
        _ = interpolationCount
        storage.reserveCapacity(literalCapacity)
    }
    public mutating func appendLiteral(_ literal: String) { storage.append(literal) }
    public mutating func appendInterpolation<T>(
        _ value: @autoclosure @escaping () -> T,
        privacy: OSLogPrivacy = .auto
    ) {
        _ = privacy
        storage.append(String(describing: value()))
    }
}

public struct OSLogMessage: ExpressibleByStringInterpolation, ExpressibleByStringLiteral, Sendable {
    public init(stringLiteral value: String) { _ = value }
    public init(stringInterpolation: OSLogInterpolation) { _ = stringInterpolation }
}

public struct Logger: Sendable {
    public init(subsystem: String, category: String) { _ = (subsystem, category) }
    public func debug(_ message: OSLogMessage) { _ = message }
    public func info(_ message: OSLogMessage) { _ = message }
    public func notice(_ message: OSLogMessage) { _ = message }
    public func warning(_ message: OSLogMessage) { _ = message }
    public func error(_ message: OSLogMessage) { _ = message }
    public func fault(_ message: OSLogMessage) { _ = message }
}

public struct OSLog: Sendable {
    public struct Category: Sendable {
        public static let pointsOfInterest = Category()
        public init() {}
    }
    public init(subsystem: String, category: Category) { _ = (subsystem, category) }
    public init(subsystem: String, category: String) { _ = (subsystem, category) }
}

public struct OSSignpostID: Sendable, Equatable {
    public init(log: OSLog) { _ = log }
}

public enum OSSignpostType: Sendable { case begin, end, event }

public func os_signpost(
    _ type: OSSignpostType,
    log: OSLog,
    name: StaticString,
    signpostID: OSSignpostID
) {
    _ = (type, log, name, signpostID)
}
EOF

cat > "$shims_dir/CryptoKit.swift" <<'EOF'
import Foundation

public struct SHA256Digest: Sequence, Equatable, Sendable {
    public let bytes: [UInt8]
    public func makeIterator() -> IndexingIterator<[UInt8]> { bytes.makeIterator() }
}

public enum SHA256 {
    public static func hash<D: DataProtocol>(data: D) -> SHA256Digest {
        _ = data
        return SHA256Digest(bytes: [UInt8](repeating: 0, count: 32))
    }
}
EOF

cat > "$shims_dir/AppKit.swift" <<'EOF'
@_exported import Foundation

public final class NSRunningApplication: @unchecked Sendable {
    public let bundleURL: URL?
    public let localizedName: String?
    public let processIdentifier: Int32
    public let isTerminated: Bool
    public init(
        bundleURL: URL? = nil,
        localizedName: String? = nil,
        processIdentifier: Int32 = 0,
        isTerminated: Bool = false
    ) {
        self.bundleURL = bundleURL
        self.localizedName = localizedName
        self.processIdentifier = processIdentifier
        self.isTerminated = isTerminated
    }
    public func activate() -> Bool { false }
}

public final class NSWorkspace: @unchecked Sendable {
    public static let shared = NSWorkspace()
    public final class OpenConfiguration: @unchecked Sendable {
        public var activates = true
        public init() {}
    }
    public var runningApplications: [NSRunningApplication] { [] }
    public var frontmostApplication: NSRunningApplication? { nil }
    public func urlForApplication(withBundleIdentifier bundleIdentifier: String) -> URL? {
        _ = bundleIdentifier
        return nil
    }
    public func openApplication(
        at applicationURL: URL,
        configuration: OpenConfiguration,
        completionHandler: (@Sendable (NSRunningApplication?, (any Error)?) -> Void)? = nil
    ) {
        _ = configuration
        completionHandler?(NSRunningApplication(bundleURL: applicationURL), nil)
    }
    public func open(
        _ url: URL,
        configuration: OpenConfiguration,
        completionHandler: (@Sendable (NSRunningApplication?, (any Error)?) -> Void)? = nil
    ) {
        _ = configuration
        completionHandler?(NSRunningApplication(bundleURL: url), nil)
    }
    public func activateFileViewerSelecting(_ fileURLs: [URL]) { _ = fileURLs }
}

public final class NSPasteboard: @unchecked Sendable {
    public struct PasteboardType: RawRepresentable, Equatable, Hashable, Sendable {
        public let rawValue: String
        public init(_ rawValue: String) { self.rawValue = rawValue }
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let string = PasteboardType("public.utf8-plain-text")
        public static let fileURL = PasteboardType("public.file-url")
        public static let png = PasteboardType("public.png")
        public static let tiff = PasteboardType("public.tiff")
    }
    public static let general = NSPasteboard()
    public init() {}
    @discardableResult public func clearContents() -> Int { 1 }
    @discardableResult public func setData(_ data: Data?, forType dataType: PasteboardType) -> Bool {
        _ = (data, dataType)
        return true
    }
    @discardableResult public func setString(_ string: String, forType dataType: PasteboardType) -> Bool {
        _ = (string, dataType)
        return true
    }
    @discardableResult public func writeObjects(_ objects: [NSURL]) -> Bool { !objects.isEmpty }
    @discardableResult public func setPropertyList(_ plist: Any, forType dataType: PasteboardType) -> Bool {
        _ = (plist, dataType)
        return true
    }
}
EOF

cat > "$shims_dir/EngineLinuxStubs.swift" <<'EOF'
import Foundation

package final class ApplicationCatalog: Catalog, @unchecked Sendable {
    package init(
        recentStore: RecentStore = RecentStore(),
        blocklistStore: BlocklistStore = BlocklistStore(),
        deferDiscovery: Bool = false
    ) {
        _ = (recentStore, blocklistStore, deferDiscovery)
    }
    package func start() async throws {}
    package func refreshIfNeeded(
        minimumInterval: TimeInterval,
        forceDiscovery: Bool
    ) async throws -> Bool {
        _ = (minimumInterval, forceDiscovery)
        return false
    }
    package func immediatePage(for query: String, limit: Int) -> SearchItemPage {
        _ = (query, limit)
        return SearchItemPage(items: [], totalMatched: 0)
    }
}

private final class LinuxFileSourceStub: FileSource {
    func start() async throws {}
    func indexedItems(for query: String, limit: Int) async throws -> [SearchItem] {
        _ = (query, limit)
        return []
    }
    func contentItems(for query: String) async throws -> [SearchItem] {
        _ = query
        return []
    }
    func changeScope(to url: URL) async throws { _ = url }
    func rebuild() async throws {}
    func track(query: String, selectedURL: URL) { _ = (query, selectedURL) }
}

package extension SourceSearchEngine {
    init(
        rootURL: URL,
        storageURL: URL,
        applications: any Catalog,
        settings: any Catalog,
        logFilePath: String? = nil,
        logLevel: String = "info"
    ) {
        _ = (rootURL, storageURL, logFilePath, logLevel)
        self.init(
            files: LinuxFileSourceStub(),
            applications: applications,
            settings: settings
        )
    }
}
EOF

cat > "$shims_dir/ShellLinuxStubs.swift" <<'EOF'
import AppKit
import Foundation

@MainActor
final class PasteTargetDelivery {
    init(defaults: UserDefaults = .standard) { _ = defaults }
    func deliver() async {}
}

enum ClipboardFileReference {
    static let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
}
EOF

emit_shim_module() {
    mod_name=$1
    swiftc -whole-module-optimization -parse-as-library -c \
        -swift-version 6 \
        -module-name "$mod_name" \
        -emit-module \
        -emit-module-path "$modules_dir/${mod_name}.swiftmodule" \
        -o "$modules_dir/${mod_name}.o" \
        "$shims_dir/${mod_name}.swift"
}

for shim in Darwin os CryptoKit AppKit; do
    emit_shim_module "$shim"
done

set -- \
    -swift-version 6 \
    -warnings-as-errors \
    -package-name Floodlight \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -I "$modules_dir" \
    -I "$sqlite_dir"

engine_files=$(find "$PROJECT_DIR/Sources/FloodlightEngine" -name '*.swift' \
    ! -name 'FFFIndex.swift' \
    ! -name 'FFFFileSource.swift' \
    ! -name 'ApplicationCatalog.swift' | sort)

# shellcheck disable=SC2086
if ! swiftc -whole-module-optimization -parse-as-library -c "$@" \
    -module-name FloodlightEngine \
    -emit-module \
    -emit-module-path "$modules_dir/FloodlightEngine.swiftmodule" \
    -o "$modules_dir/FloodlightEngine.o" \
    $engine_files "$shims_dir/EngineLinuxStubs.swift"
then
    echo "check-build: FloodlightEngine failed strict Swift 6 compilation — warnings are errors in the gate" >&2
    exit 1
fi

test_support_files=$(find "$PROJECT_DIR/Tests/FloodlightTestSupport" -name '*.swift' \
    ! -name 'TestDoubles.swift' | sort)

# shellcheck disable=SC2086
if ! swiftc -whole-module-optimization -parse-as-library -c "$@" \
    -module-name FloodlightTestSupport \
    -emit-module \
    -emit-module-path "$modules_dir/FloodlightTestSupport.swiftmodule" \
    -o "$modules_dir/FloodlightTestSupport.o" \
    $test_support_files
then
    echo "check-build: FloodlightTestSupport failed strict Swift 6 compilation — warnings are errors in the gate" >&2
    exit 1
fi

shell_files=""
for f in $(find "$PROJECT_DIR/Sources/Floodlight/Search" -name '*.swift' \
    ! -name 'ClipboardCaptureService.swift' \
    ! -name 'ClipboardImageCapture.swift' | sort)
do
    if ! grep -Eq '^import (SwiftUI|Carbon|QuickLook|ApplicationServices|AVFoundation|ServiceManagement)\b' "$f"; then
        shell_files="$shell_files $f"
    fi
done

for extra_ui in \
    "$PROJECT_DIR/Sources/Floodlight/UI/ResultShowcase.swift" \
    "$PROJECT_DIR/Sources/Floodlight/UI/GlassAvailability.swift"
do
    if [ -f "$extra_ui" ] && ! grep -Eq '^import (SwiftUI|Carbon|QuickLook|ApplicationServices|AVFoundation|ServiceManagement)\b' "$extra_ui"; then
        shell_files="$shell_files $extra_ui"
    fi
done

# shellcheck disable=SC2086
if ! swiftc -parse-as-library -typecheck "$@" \
    -module-name Floodlight \
    $shell_files "$shims_dir/ShellLinuxStubs.swift"
then
    echo "check-build: Floodlight shell sources failed strict Swift 6 typecheck — warnings are errors in the gate" >&2
    exit 1
fi

# Self-test: ensure a bare static-method call from an instance method (the #1
# recurring compile defect in the Phase 3 ablation eval) fails this gate.
cat > "$work_dir/PlantedStaticCallBug.swift" <<'EOF'
struct PlantedStaticCallBug {
    static func fold(_ text: String) -> String { text }
    func run() -> String { fold("bad") }
}
EOF

if swiftc -parse-as-library -typecheck "$@" \
    -module-name PlantedCheck \
    "$work_dir/PlantedStaticCallBug.swift" >/dev/null 2>&1
then
    echo "check-build: SELF-TEST FAILED — planted bare static call passed typecheck" >&2
    exit 1
fi

echo "check-build: Linux Swift 6 strict typecheck passed (FloodlightEngine, FloodlightTestSupport, Floodlight search/model sources, warnings-as-errors)"
