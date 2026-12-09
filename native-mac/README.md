# Vellum Native · macOS

A side-by-side Swift/AppKit build. It does not replace the Electron app. The floating panel, title and metadata fields, menus, vault and autosave are native; the existing Muya live Markdown editor runs in a local `WKWebView` without Electron or a background server.

## Try it

1. Open `dist/Vellum Native.app` (unzip `Vellum-Native-0.2.9-mac-arm64.zip` first if needed). This local build is ad-hoc signed, not notarized.
2. Choose an existing Vellum folder or a separate folder for testing. If a v1 preferences file is present, the first-run dialog suggests its vault. The native app does not move notes or modify the old app's preferences. Avoid editing the same note in both versions at once.
3. Click Vellum in the Dock to reopen the panel. The menu-bar V is still available. `⌘.` shows/hides the panel, `⌘N` creates a note, and `⌘K` / `⌘P` opens the searchable library. Use `↑` / `↓` / `Return` to open a result; `Return` in the title goes to the body. `Esc` / `⌘W` puts the panel away. If Electron already owns `⌘.`, quit Electron, or set a different combination in the native panel's More menu.

In the note picker, `⌘⌫` asks for confirmation before moving the selected note to Trash.

An isolated preview opened with `--vault` leaves the system-wide shortcut alone unless launched with `--enable-global-shortcut`. Quit other Vellum copies before testing the shortcut in this mode.

The on-disk contract is unchanged: `.md` files, the existing frontmatter keys and timestamps, creation-time filenames, and one tab per nested list level when the editor writes Markdown. The editor receives only the body, not the title; each editor session is bound to one note. A conflict check refuses to overwrite a file that changed since opening. Use **Export Markdown** before **Reload Note from Disk** if you need to keep a conflicting draft.

**Not a full 1.0.6 clone.** The native version opens an iCloud Drive folder without migrating files automatically. It uses an existing location cache or manual location rather than querying location online. Electron-specific glass and blur settings aren't carried over. macOS 14+ is the build target; this package was compiled and exercised on Apple silicon only. Physical multi-monitor/full-screen Spaces and CJK IME need hands-on testing.

## Build and test

From the repository root with Node, the project's npm dependencies, and Xcode Command Line Tools:

```sh
npm ci
bash native-mac/build.sh
bash native-mac/test.sh
```

The test script builds and verifies the exact app bundle, tests the vault contract, and launches the bundle with a disposable vault under `.build/` to exercise AppKit search and the real WebKit editor. No live notes are used. Light, dark, search and narrow-window captures are in the printed test directory. See [DESIGN.md](DESIGN.md) for the palette, interaction and motion rules.
