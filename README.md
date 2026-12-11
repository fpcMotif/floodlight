# Floodlight

Floodlight is a keyboard-first Spotlight alternative for macOS, written in
SwiftUI and powered by the [FFF Swift](https://github.com/vmg-dev/fff-swift)
package.

It searches files and folders with FFF's fuzzy ranking, live filesystem watcher,
query history, and frecency database. Native catalogs add applications and
System Settings. Floodlight also evaluates arithmetic, provides a web-search
fallback, supports Quick Look, and opens or reveals results without touching the
mouse.

## Features

- Global `⌘Space` invocation, with automatic `⌥Space` fallback while Apple's
  Spotlight still owns the shortcut
- Global `⇧⌘C` opens Clipboard History from any app, with automatic
  `⇧⌘Space` fallback
- FFF fuzzy search across files and folders
- Relative, absolute, and `~/` path queries with directory-only trailing-slash
  search
- Time-budgeted FFF content search when filename matches are sparse
- Live file and folder index updates
- Persistent FFF frecency and query history
- FFF-ranked application search via a package-marker index
- Native System Settings search
- Arithmetic with precedence, powers, percentages, and unit conversions
- Web-search fallback in the default browser
- Open, Finder reveal, Quick Look, copy, and drag actions
- Configurable indexing scope and manual index rebuild
- Multi-display placement, full-screen space support, and menu-bar access
- Optional launch at login

## Requirements

- macOS 14 or newer
- Xcode 27 or newer (Swift 6.4)

## Build and run

```sh
make run
```

Swift Package Manager downloads the versioned FFFKit XCFramework automatically.
Building Floodlight does not require Rust or a separate FFF checkout.

Create a signed ad-hoc application bundle:

```sh
make bundle
open .build/Floodlight.app
```

For normal use, install Floodlight at a stable app path:

```sh
make install
```

This installs to `~/Applications/Floodlight.app` with a stable designated code
requirement. Grant macOS file access to that installed copy once; the grant
persists on later launches and development rebuilds. Set
`FLOODLIGHT_INSTALL_DIR` to choose another install directory.

Run the test suite:

```sh
make test
```

## Make `⌘Space` belong to Floodlight

Floodlight tries `⌘Space` first and falls back to `⌥Space` when another macOS
feature owns the shortcut. Follow the
[Replace Spotlight guide](docs/src/content/docs/getting-started/replace-spotlight.mdx)
to use `⌘Space` and restore Spotlight later if needed.

## Keyboard controls

See the complete [keyboard shortcut
reference](docs/src/content/docs/guides/keyboard-shortcuts.mdx).

## Search scope and privacy

Floodlight indexes the current user's Downloads folder by default. Change the
scope with `⌘L`, or from the menu-bar flashlight. The main file
index uses FFF's native macOS scanner and file-system watcher. Startup, rebuild,
and scope changes wait until the new snapshot is searchable before results are
marked settled. Persistent FFF history, frecency data, and private app markers stay on the Mac under
`~/Library/Application Support/Floodlight`.

macOS privacy rules still apply. To search protected locations, grant Floodlight
Full Disk Access in System Settings → Privacy & Security. Return on a Clipboard
History entry pastes it into the app you came from; that keystroke needs
Floodlight under Accessibility in the same pane, and until it is granted the
footer says "Copy" and Return copies and closes instead.

## Current compatibility boundary

Floodlight currently covers local apps, files, folders, settings, calculations,
previews, and web handoff. See [sources not yet
integrated](docs/src/content/docs/guides/search.mdx#sources-not-yet-integrated)
for the current Contacts, Photos, Mail, Messages, and Spotlight metadata
boundaries.

## License

Floodlight is available under the [MIT License](LICENSE).
