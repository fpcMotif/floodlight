# Bloodlight

floodlight's file search and launcher window, written in Blood 0.0.22. It is a trial next to the Zig app and shares nothing with it at run time.

- `core/` is the file index and the fuzzy search. It reads and writes the same `FLIX` version 2 files as `core/src/index.zig`, with some columns of its own at the end, and ranks files exactly as `core/src/search.zig` does.
- `app/` is the window, in Blood `ui`. Control-Option-Space shows it, so Nanospot can keep Option-Space. Its index is in `~/Library/Application Support/Bloodlight`.
- The look is Apple's Liquid Glass, with the colours and sizes in `app/style.blood`, shared with zigder. `accent()` there is the one colour to change.
- Control-Option-C shows the clipboard history (`core/clips.blood`, `app/desk.blood`). It is one file that is only added to, with a checksum on every copy, mapped into memory instead of read. Copies from password managers that mark them private are not kept, and a deleted copy is wiped from the file at once. Return pastes into the app in front once Bloodlight is allowed under Privacy & Security > Accessibility. Until then it only copies.
- `./compare/clips.sh` times and measures it against floodlight's store, on made-up copies.
- `./check.sh` tests, builds and times everything. `./compare.sh` is the timing alone.

Not here yet: Quick Look, turning old pictures into AVIF, bringing over floodlight's history, web suggestions, watching for file changes (it rescans when you open it, at most once a minute) and settings.
