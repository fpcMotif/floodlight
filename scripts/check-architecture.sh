#!/bin/sh
# Architecture gate: fast, deterministic structural invariants across Sources,
# Tests, scripts, and docs, backed by planted self-tests so no check can rot
# into a vacuous pass.
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROJECT_DIR=$(dirname "$SCRIPT_DIR")

. "$SCRIPT_DIR/tools.sh"

rg=$(resolve_ripgrep)

selftest_dir=$(mktemp -d)
trap 'rm -rf "$selftest_dir"' EXIT
trap 'rm -rf "$selftest_dir"; exit 130' INT
trap 'rm -rf "$selftest_dir"; exit 143' TERM

# Matches real Swift code on a line before any `//` comment and outside double-
# quoted string literals, so doc comments (`///`) and assertion failure strings
# never trigger identifier or reference checks.
CODE_PREFIX='^[ \t]*(?!//)(?:[^/\n"]|"(?:\\.|[^"\\])*"|/(?!/))*'

# ---------------------------------------------------------------------------
# (a) No `public` or `open` declarations in Sources/
# ---------------------------------------------------------------------------
ATTR='(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^()]*\))?\s+)*'
MODIFIER='(?:final|static|class|override|mutating|nonmutating|convenience|required|lazy|weak|unowned|indirect|dynamic|nonisolated|distributed|infix|prefix|postfix|actor)'
MODIFIERS="(?:${MODIFIER}\\s+)*"
KEYWORD='(?:func|var|let|class|struct|enum|protocol|typealias|init|subscript|extension|actor)'
PUBLIC_OPEN_PATTERN="^\\s*${ATTR}${MODIFIERS}\\b(public|open)\\b\\s+${MODIFIERS}\\b${KEYWORD}\\b"

check_no_public_open() {
    target_sources=$1
    set +e
    "$rg" --pcre2 --line-number --glob '*.swift' "$PUBLIC_OPEN_PATTERN" "$target_sources"
    rc=$?
    set -e
    case "$rc" in
        0)
            echo "check-architecture: found public/open declarations above — use 'package' instead" >&2
            return 1
            ;;
        1)
            return 0
            ;;
        *)
            echo "check-architecture: ripgrep failed (exit $rc)" >&2
            return 1
            ;;
    esac
}

# Helper: fails if PCRE2 `$1` matches anything in the remaining paths/args.
forbid_code_match() {
    rule_message=$1
    pattern=$2
    shift 2
    set +e
    "$rg" --pcre2 --line-number --glob '*.swift' "$pattern" "$@"
    rc=$?
    set -e
    case "$rc" in
        0)
            echo "check-architecture: $rule_message" >&2
            return 1
            ;;
        1)
            return 0
            ;;
        *)
            echo "check-architecture: ripgrep failed (exit $rc)" >&2
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# (b) Import & seam direction
# ---------------------------------------------------------------------------
check_import_and_seam_direction() {
    root=$1

    forbid_code_match \
        "FloodlightEngine must never import Floodlight" \
        "${CODE_PREFIX}\\bimport\\s+Floodlight\\b" \
        "$root/Sources/FloodlightEngine" || return 1

    forbid_code_match \
        "Sources/Floodlight and Tests/FloodlightTests must never import CFFF, FFFKit, or SQLite3" \
        "${CODE_PREFIX}\\bimport\\s+(CFFF|FFFKit|SQLite3)\\b" \
        "$root/Sources/Floodlight" "$root/Tests/FloodlightTests" || return 1

    forbid_code_match \
        "only FFFIndex.swift in Sources/ may import CFFF or FFFKit" \
        "${CODE_PREFIX}\\bimport\\s+(CFFF|FFFKit)\\b" \
        --glob '!**/FFFIndex.swift' \
        "$root/Sources" || return 1

    forbid_code_match \
        "Sources/Floodlight must never reference internal FFF types or FileSource" \
        "${CODE_PREFIX}\\b(FFFIndex|FFFSearchResult|FFFContentMatch|FFFIndexProgress|FFFIndexError|FileSource)\\b" \
        "$root/Sources/Floodlight" || return 1

    forbid_code_match \
        "Sources/Floodlight must never reference KeywordEngineCatalog.all or KeywordEngineCatalog.defaultEngine" \
        "${CODE_PREFIX}\\bKeywordEngineCatalog\\s*\\.\\s*(all|defaultEngine)\\b" \
        "$root/Sources/Floodlight" || return 1

    forbid_code_match \
        "SourceSearchEngine/FFFFileSource/ApplicationCatalog/SystemCatalog/Catalog must stay decoupled from synthetic & clipboard features" \
        "${CODE_PREFIX}\\b(Calculator|KeywordEngine|KeywordEngineRegistry|DirectLink|ClipboardHistoryStore)\\b" \
        "$root/Sources/FloodlightEngine/Search/SourceSearchEngine.swift" \
        "$root/Sources/FloodlightEngine/Search/FFFFileSource.swift" \
        "$root/Sources/FloodlightEngine/Search/ApplicationCatalog.swift" \
        "$root/Sources/FloodlightEngine/Search/SystemCatalog.swift" \
        "$root/Sources/FloodlightEngine/Search/Catalog.swift" || return 1

    forbid_code_match \
        "SelectedResultActionPerformer.swift must stay isolated from session, projection, source-search, and clipboard-store types" \
        "${CODE_PREFIX}\\b(SearchCoordinator|SearchResultProjection|SearchResultPublication|ClipboardHistoryStore|ClipboardSearch|SourceSearching|SourceSearchEngine)\\b" \
        "$root/Sources/Floodlight/Search/SelectedResultActionPerformer.swift" || return 1

    forbid_code_match \
        "SelectedResultActionPerformer.swift must be the sole recentStore.record( writer in Sources/" \
        "${CODE_PREFIX}\\brecentStore\\.record\\s*\\(" \
        --glob '!**/SelectedResultActionPerformer.swift' \
        "$root/Sources" || return 1

    if ! "$rg" --pcre2 --quiet "${CODE_PREFIX}\\brecentStore\\.record\\s*\\(" \
        "$root/Sources/Floodlight/Search/SelectedResultActionPerformer.swift"
    then
        echo "check-architecture: SelectedResultActionPerformer.swift must own recentStore.record(" >&2
        return 1
    fi

    forbid_code_match \
        'the "clipboard:" row-ID prefix literal may appear only in ClipboardSearch.swift across Sources/' \
        '^[ \t]*(?!//)(?:[^/\n]|/(?!/))*"clipboard:' \
        --glob '!**/ClipboardSearch.swift' \
        "$root/Sources" || return 1

    forbid_code_match \
        "ClipboardHistoryStore must not appear in UI/, SelectedResultActionPerformer.swift, SearchResultProjection.swift, or SearchCoordinator.swift" \
        "${CODE_PREFIX}\\bClipboardHistoryStore\\b" \
        "$root/Sources/Floodlight/UI" \
        "$root/Sources/Floodlight/Search/SelectedResultActionPerformer.swift" \
        "$root/Sources/Floodlight/Search/SearchResultProjection.swift" \
        "$root/Sources/Floodlight/Search/SearchCoordinator.swift" || return 1
}

# ---------------------------------------------------------------------------
# (c) Single atomic publication
# ---------------------------------------------------------------------------
STORED_PUB_FIELD_PATTERN='(?m)^[ \t]*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^()]*\))?[ \t\n]+)*(?:(?:package|internal|private|fileprivate)(?:\(set\))?[ \t]+)*var[ \t]+(results|selectedFilter|selectedID|isSearching|filterOptions|isDegraded)\b(?:[^\n={]*=|[ \t]*:[^\n={]*(?:\{[ \t\n]*(?:willSet|didSet)\b|\n[ \t]*(?!\{)))'

check_single_atomic_publication() {
    root=$1

    forbid_code_match \
        "SearchResultProjection and SearchResultPublication must stay out of FloodlightEngine" \
        "${CODE_PREFIX}\\b(SearchResultProjection|SearchResultPublication)\\b" \
        "$root/Sources/FloodlightEngine" || return 1

    set +e
    "$rg" --pcre2 --multiline --line-number \
        "$STORED_PUB_FIELD_PATTERN" \
        "$root/Sources/Floodlight/Search/SearchCoordinator.swift"
    rc=$?
    set -e
    case "$rc" in
        0)
            echo "check-architecture: publication-derived fields on SearchCoordinator.swift must never be stored vars" >&2
            return 1
            ;;
        1)
            return 0
            ;;
        *)
            echo "check-architecture: ripgrep failed (exit $rc)" >&2
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# (d) Every protocol in Sources/ has >= 2 conformances across Sources/ + Tests/
# ---------------------------------------------------------------------------
check_protocol_conformances() {
    root=$1
    protocols=$("$rg" --pcre2 --only-matching --no-filename \
        --replace '$1' --glob '*.swift' \
        '^[ \t]*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^()]*\))?[ \t]+)*(?:package[ \t]+|internal[ \t]+|private[ \t]+|fileprivate[ \t]+)?protocol[ \t]+([A-Za-z_][A-Za-z0-9_]*)\b' \
        "$root/Sources" | sort -u)

    if [ -z "$protocols" ]; then
        echo "check-architecture: found zero protocols in $root/Sources — protocol extraction broken" >&2
        return 1
    fi

    proto_failed=0
    for proto in $protocols; do
        count=$("$rg" --pcre2 --multiline --glob '*.swift' \
            "(?:class|struct|enum|actor|extension)\\s+[A-Za-z0-9_.<>]+\\s*:[^{]*\\b${proto}\\b" \
            "$root/Sources" "$root/Tests" | wc -l | tr -d ' ')
        if [ "$count" -lt 2 ]; then
            echo "check-architecture: protocol '$proto' has only $count conformance(s) across Sources+Tests (require >= 2)" >&2
            proto_failed=1
        fi
    done
    return "$proto_failed"
}

# ---------------------------------------------------------------------------
# (e) _Avoid_ domain vocabulary gate across Sources/ & Tests/
# ---------------------------------------------------------------------------
AVOID_IDENTIFIERS='SearchLifecycle|CoordinatorState|SearchTask|searchTask|SearchPipeline|searchPipeline|SearchProvider|SourceProvider|SearchBackend|CatalogBackend|LocalSearch|CatalogSearch|AILearning|ModelTraining|GlobalRecency|SearchRoot|SelectedFolder|IndexPath|SearchDelta|PartialUpdate|ResultBuilder|ResultPipeline|PublishedFields|ResultState|KeywordEngineSearch|BangSearch|PanelCommand|panelCommand|ItemCommand|WindowManager|WindowManagement|AppDelegateState|AssistantCommand|ProcessRequest|AssistantTask|assistantTask|HotKeyManager|HotkeyManager|KeyboardShortcutFramework|FailedSearch|PartialFailure|ClipboardCache|PasteboardManager|HistoryItem|ClipboardRow|PasteboardWatcher|ClipboardListener|PreviewSidebar|DetailView'

check_avoid_identifiers() {
    forbid_code_match \
        "found forbidden _Avoid_ identifier(s) above — use the domain model's canonical terms" \
        "${CODE_PREFIX}\\b(${AVOID_IDENTIFIERS})\\b" \
        "$@"
}

# ---------------------------------------------------------------------------
# (f) Inline `- <reason>` or `— <reason>` on every suppression comment
# ---------------------------------------------------------------------------
check_suppression_reasons() {
    suppressions=$("$rg" --pcre2 --line-number --glob '*.swift' \
        '//\s*(?:ast-grep-ignore:|periphery:ignore\b|swiftlint:disable\b)' \
        "$@" || true)
    [ -n "$suppressions" ] || return 0

    missing=$(printf '%s\n' "$suppressions" | grep -Ev '[[:space:]](-|—)[[:space:]]+[^[:space:]]' || true)
    if [ -n "$missing" ]; then
        printf '%s\n' "$missing" >&2
        echo "check-architecture: every ast-grep-ignore:, periphery:ignore, and swiftlint:disable must carry an inline '- <reason>'" >&2
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# (g) Concrete Catalog / FileSource types in Sources/ referenced in *PerformanceTests.swift
# ---------------------------------------------------------------------------
check_perf_test_coverage() {
    root=$1
    types=$("$rg" --pcre2 --only-matching --no-filename \
        --replace '$1' --glob '*.swift' \
        '(?:class|struct|enum|actor)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:[^{]*\b(?:Catalog|FileSource)\b' \
        "$root/Sources" | sort -u)

    if [ -z "$types" ]; then
        echo "check-architecture: found zero Catalog/FileSource types in $root/Sources" >&2
        return 1
    fi

    perf_failed=0
    for source_type in $types; do
        if ! "$rg" --pcre2 --quiet --glob '*PerformanceTests.swift' \
            "${CODE_PREFIX}\\b${source_type}\\b" "$root/Tests"
        then
            echo "check-architecture: '$source_type' conforms to Catalog/FileSource in Sources/ but is unreferenced in *PerformanceTests.swift" >&2
            perf_failed=1
        fi
    done
    return "$perf_failed"
}

# ---------------------------------------------------------------------------
# (h) Repository hygiene & Swift version parity
# ---------------------------------------------------------------------------
check_repo_hygiene() {
    root=$1

    xcode_artifacts=$(find "$root" \
        \( -path "$root/.git" -o -path "$root/.build" -o -path "$root/.tools" \
           -o -path "$root/.claude" -o -path "$root/.delta" -o -path "$root/.scratch" \
           -o -path "$root/docs/node_modules" \) -prune \
        -o \( -name '*.xcodeproj' -o -name '*.xcworkspace' \) -print)
    if [ -n "$xcode_artifacts" ]; then
        printf '%s\n' "$xcode_artifacts" >&2
        echo "check-architecture: *.xcodeproj / *.xcworkspace must not exist — Package.swift is the sole manifest" >&2
        return 1
    fi

    for script_file in "$root"/scripts/*.sh "$root/autoresearch.sh"; do
        if ! sh -n "$script_file"; then
            echo "check-architecture: POSIX sh syntax check failed on $script_file" >&2
            return 1
        fi
    done

    req_files=$(find "$root" \
        \( -path "$root/.git" -o -path "$root/.build" -o -path "$root/.tools" \
           -o -path "$root/.claude" -o -path "$root/.delta" -o -path "$root/.scratch" \
           -o -path "$root/docs/node_modules" \) -prune \
        -o -name 'requirements*.txt' -print)
    if [ -n "$req_files" ]; then
        printf '%s\n' "$req_files" >&2
        echo "check-architecture: requirements*.txt found — use standalone scripts without pip" >&2
        return 1
    fi

    if "$rg" --pcre2 --line-number --glob '!**/check-architecture.sh' '\bpip3?\s+install\b' \
        "$root/scripts" "$root/autoresearch.sh" "$root/Makefile" "$root/.github/workflows"
    then
        echo "check-architecture: pip install is forbidden in scripts, Makefile, and workflows" >&2
        return 1
    fi

    if [ ! -f "$root/docs/package-lock.json" ]; then
        echo "check-architecture: expected docs/package-lock.json to exist" >&2
        return 1
    fi

    extra_locks=$(find "$root" \
        \( -path "$root/.git" -o -path "$root/.build" -o -path "$root/.tools" \
           -o -path "$root/.claude" -o -path "$root/.delta" -o -path "$root/.scratch" \
           -o -path "$root/docs/node_modules" -o -path "$root/docs/dist" \) -prune \
        -o \( -name 'package-lock.json' -o -name 'yarn.lock' -o -name 'pnpm-lock.yaml' -o -name 'bun.lock*' \) -print |
        grep -Fxv "$root/docs/package-lock.json" || true)
    if [ -n "$extra_locks" ]; then
        printf '%s\n' "$extra_locks" >&2
        echo "check-architecture: docs/package-lock.json must be the single JS lockfile in the repository" >&2
        return 1
    fi

    swift_version=$(sed -n '1s|^// *swift-tools-version: *\([0-9][0-9]*\.[0-9][0-9]*\).*|\1|p' "$root/Package.swift")
    if [ -z "$swift_version" ]; then
        echo "check-architecture: could not parse swift-tools-version from $root/Package.swift" >&2
        return 1
    fi
    for doc_file in "$root/README.md" "$root/docs/src/content/docs/development/building.mdx"; do
        if ! grep -Fq "Swift $swift_version" "$doc_file"; then
            echo "check-architecture: $doc_file does not mention 'Swift $swift_version' (from Package.swift)" >&2
            return 1
        fi
    done
}

# ---------------------------------------------------------------------------
# Live repository checks
# ---------------------------------------------------------------------------
check_no_public_open "$PROJECT_DIR/Sources"
echo "check-architecture: no public/open declarations in Sources"

check_import_and_seam_direction "$PROJECT_DIR"
echo "check-architecture: import and module seam directions hold"

check_single_atomic_publication "$PROJECT_DIR"
echo "check-architecture: single atomic publication invariant holds"

check_protocol_conformances "$PROJECT_DIR"
echo "check-architecture: every protocol in Sources has >= 2 conformances"

check_avoid_identifiers "$PROJECT_DIR/Sources" "$PROJECT_DIR/Tests"
echo "check-architecture: no forbidden _Avoid_ identifiers in Sources or Tests"

check_suppression_reasons "$PROJECT_DIR/Sources" "$PROJECT_DIR/Tests"
echo "check-architecture: every lint/rule suppression carries an inline reason"

check_perf_test_coverage "$PROJECT_DIR"
echo "check-architecture: every Catalog and FileSource type is covered in *PerformanceTests.swift"

check_repo_hygiene "$PROJECT_DIR"
echo "check-architecture: repository hygiene and Swift version parity hold"

# ---------------------------------------------------------------------------
# Planted self-tests (in scratch outside the repo; every gate must be able to fail)
# ---------------------------------------------------------------------------
expect_fail() {
    label=$1
    expected_token=$2
    shift 2
    if out=$("$@" 2>&1); then
        echo "check-architecture: SELF-TEST FAILED ($label) — planted violation passed" >&2
        exit 1
    fi
    case "$out" in
        *"$expected_token"*) ;;
        *)
            echo "check-architecture: SELF-TEST FAILED ($label) — failure missed '$expected_token': $out" >&2
            exit 1
            ;;
    esac
}

# Build a minimal valid fixture tree for structural self-tests.
make_fixture_repo() {
    dest=$1
    rm -rf "$dest"
    mkdir -p \
        "$dest/Sources/FloodlightEngine/Search" \
        "$dest/Sources/Floodlight/Search" \
        "$dest/Sources/Floodlight/UI" \
        "$dest/Tests/FloodlightTests" \
        "$dest/Tests/FloodlightEngineTests" \
        "$dest/scripts" \
        "$dest/.github/workflows" \
        "$dest/docs/src/content/docs/development"

    cat > "$dest/Package.swift" <<'EOF'
// swift-tools-version: 6.4
EOF
    printf 'Requires Xcode 27 (Swift 6.4)\n' > "$dest/README.md"
    printf 'Requires Xcode 27 (Swift 6.4)\n' > "$dest/docs/src/content/docs/development/building.mdx"
    printf '{}\n' > "$dest/docs/package-lock.json"
    printf '#!/bin/sh\nexit 0\n' > "$dest/autoresearch.sh"
    printf '#!/bin/sh\nexit 0\n' > "$dest/scripts/sample.sh"
    printf 'all:\n\t@true\n' > "$dest/Makefile"
    printf 'name: ci\n' > "$dest/.github/workflows/ci.yml"

    cat > "$dest/Sources/FloodlightEngine/Search/FFFIndex.swift" <<'EOF'
import CFFF
final class FFFIndex {}
EOF
    for f in SourceSearchEngine FFFFileSource ApplicationCatalog SystemCatalog Catalog; do
        printf 'struct %sStub {}\n' "$f" > "$dest/Sources/FloodlightEngine/Search/${f}.swift"
    done
    cat > "$dest/Sources/FloodlightEngine/Search/Catalog.swift" <<'EOF'
package protocol Catalog {}
package final class ApplicationCatalog: Catalog {}
EOF
    cat > "$dest/Sources/Floodlight/Search/SelectedResultActionPerformer.swift" <<'EOF'
final class SelectedResultActionPerformer {
    func track() { recentStore.record("x") }
}
EOF
    cat > "$dest/Sources/Floodlight/Search/ClipboardSearch.swift" <<'EOF'
enum ClipboardSearch { static let prefix = "clipboard:" }
EOF
    printf 'enum SearchResultProjection {}\n' > "$dest/Sources/Floodlight/Search/SearchResultProjection.swift"
    cat > "$dest/Sources/Floodlight/Search/SearchCoordinator.swift" <<'EOF'
final class SearchCoordinator {
    var results: [Int] { [] }
    var isDegraded: Bool { false }
}
EOF
    printf 'struct SearchView {}\n' > "$dest/Sources/Floodlight/UI/SearchView.swift"
    cat > "$dest/Tests/FloodlightEngineTests/SearchPerformanceTests.swift" <<'EOF'
struct FakeCatalog: Catalog {}
func bench() { _ = ApplicationCatalog() }
EOF
    printf 'struct ShellTests {}\n' > "$dest/Tests/FloodlightTests/ShellTests.swift"
}

fx="$selftest_dir/repo"
make_fixture_repo "$fx"

# Baseline fixture must pass every check cleanly before we plant violations.
check_no_public_open "$fx/Sources"
check_import_and_seam_direction "$fx"
check_single_atomic_publication "$fx"
check_protocol_conformances "$fx"
check_avoid_identifiers "$fx/Sources" "$fx/Tests"
check_suppression_reasons "$fx/Sources" "$fx/Tests"
check_perf_test_coverage "$fx"
check_repo_hygiene "$fx"

# (a) Self-test: public/open caught, `case open(URL)` ignored.
printf 'enum Action { case open(Int) }\n' > "$selftest_dir/clean_open.swift"
check_no_public_open "$selftest_dir/clean_open.swift"
printf '@MainActor public final class Leak {}\n' > "$selftest_dir/leak_public.swift"
expect_fail "public-modifier" "public/open" check_no_public_open "$selftest_dir/leak_public.swift"

# (b) Self-tests: seam & import leaks.
make_fixture_repo "$fx"
printf 'import Floodlight\n' >> "$fx/Sources/FloodlightEngine/Search/SourceSearchEngine.swift"
expect_fail "engine-imports-shell" "FloodlightEngine must never import Floodlight" \
    check_import_and_seam_direction "$fx"

make_fixture_repo "$fx"
printf 'let bad = "clipboard:leak"\n' >> "$fx/Sources/Floodlight/Search/SearchResultProjection.swift"
expect_fail "clipboard-prefix-leak" "ClipboardSearch.swift" \
    check_import_and_seam_direction "$fx"

make_fixture_repo "$fx"
printf 'let store: ClipboardHistoryStore?\n' >> "$fx/Sources/Floodlight/Search/SearchCoordinator.swift"
expect_fail "coordinator-clipboard-store" "ClipboardHistoryStore" \
    check_import_and_seam_direction "$fx"

# (c) Self-test: stored `var isDegraded = false` on SearchCoordinator caught.
make_fixture_repo "$fx"
cat > "$fx/Sources/Floodlight/Search/SearchCoordinator.swift" <<'EOF'
final class SearchCoordinator {
    private(set) var isDegraded: Bool = false
}
EOF
expect_fail "stored-publication-var" "stored vars" \
    check_single_atomic_publication "$fx"

# (d) Self-test: single-conformance protocol caught.
make_fixture_repo "$fx"
cat > "$fx/Sources/Floodlight/Search/SingleAdapter.swift" <<'EOF'
protocol LonelySeam {}
struct OnlyImpl: LonelySeam {}
EOF
expect_fail "single-conformance-protocol" "LonelySeam" \
    check_protocol_conformances "$fx"

# (e) Self-test: _Avoid_ identifier caught in code, ignored in `//` comments.
printf '// PasteboardManager and panelCommand mentioned in rationale comment\nstruct ValidType {}\n' \
    > "$selftest_dir/avoid_comment.swift"
check_avoid_identifiers "$selftest_dir/avoid_comment.swift"
printf 'final class PasteboardManager {}\n' > "$selftest_dir/avoid_code.swift"
expect_fail "avoid-identifier" "_Avoid_" check_avoid_identifiers "$selftest_dir/avoid_code.swift"

# (f) Self-test: suppression without `- <reason>` caught; `-` and `—` accepted.
cat > "$selftest_dir/suppression_ok.swift" <<'EOF'
// swiftlint:disable:next force_cast - deterministic test fixture
// periphery:ignore — retained by Objective-C runtime
EOF
check_suppression_reasons "$selftest_dir/suppression_ok.swift"
printf '// ast-grep-ignore: search-path-no-full-sort\n' > "$selftest_dir/suppression_bad.swift"
expect_fail "suppression-no-reason" "inline '- <reason>'" \
    check_suppression_reasons "$selftest_dir/suppression_bad.swift"

# (g) Self-test: unbenchmarked Catalog caught.
make_fixture_repo "$fx"
cat >> "$fx/Sources/FloodlightEngine/Search/Catalog.swift" <<'EOF'
package final class UnbenchmarkedCatalog: Catalog {}
EOF
expect_fail "unbenchmarked-catalog" "UnbenchmarkedCatalog" \
    check_perf_test_coverage "$fx"

# (h) Self-test: Swift version drift caught.
make_fixture_repo "$fx"
printf 'Requires Swift 5.10\n' > "$fx/docs/src/content/docs/development/building.mdx"
expect_fail "swift-version-parity" "Swift 6.4" \
    check_repo_hygiene "$fx"

echo "check-architecture: self-tests passed (all 8 structural gates catch planted violations)"
