# Context Lens — notes for Claude Code

## What this is
A macOS menu-bar app (Swift Package, no Xcode project). Point at any text on screen, press **⌘`**, and a floating card shows the most relevant info about the thing under the cursor (person → role/prominence/recent news; company → what it does/size/news; term → definition in context). Built for Jeet's own daily productivity first; Windows/mobile maybe later.

## Build & run
```bash
./build.sh && open "/Applications/Context Lens.app"
```
- Requires macOS 14+, Swift toolchain (Command Line Tools are enough).
- `build.sh` does `swift build -c release`, wraps the binary into `build.noindex/Context Lens.app` (.noindex keeps it out of Spotlight), installs it to `/Applications/Context Lens.app` (quitting the running copy; `NO_INSTALL=1` to skip) with `Resources/Info.plist` (LSUIElement), and ad-hoc signs it.
- Before rebuilding, quit the running app: `pkill -x ContextLens || true`.
- `build.sh` signs with the local self-signed identity "Context Lens Dev" when it exists (it does on Jeet's Mac), so Accessibility/Screen Recording grants survive rebuilds. Without it, ad-hoc signing forces a re-grant after every rebuild. Reset grants with `tccutil reset Accessibility com.jeet.ContextLens`.
- Logs: `/usr/bin/log stream --level info --predicate 'subsystem == "com.jeet.ContextLens"'` (os Logger `lensLog`, public fields; NSLog was redacted). Each hotkey press logs a `capture:` line with AX/screen-recording status; each answer logs `stop_reason`.

- App icon: `swift Scripts/make-icon.swift` renders it with CoreGraphics (warm gradient tile, white lens with sparkle) to `Resources/AppIcon.icns` + `Resources/AppIcon-preview.png`; build.sh copies the .icns into the bundle. Menu bar / card glyph is SF Symbol `sparkle.magnifyingglass`.

## Architecture (Sources/ContextLens)
- `App.swift` — @main entry, AppDelegate, status-bar menu, hotkey registration (re-registers on `.shortcutChanged`, pauses during `.shortcutRecording`), main window. Launching the app by hand or reopening it (Spotlight/Finder/Dock → `applicationShouldHandleReopen`) shows the window; login-item launches don't. The app switches to `.regular` activation policy while the window is open and back to `.accessory` on close.
- `Shortcut.swift` — user-configurable hotkey (Carbon keyCode + modifiers, stored as JSON in defaults `shortcut`, default ⌘`), labels via the keyboard layout, a table of known macOS conflicts, `HotKeyStatus` for registration failures.
- `HotKey.swift` — Carbon `RegisterEventHotKey` (⌘`, no permission needed).
- `ContextCapture.swift` — Accessibility API: selected text (priority) → element at cursor (`AXUIElementCopyElementAtPosition`) → exact word/sentence via `kAXRangeForPositionParameterizedAttribute` → window title, URL (`AXURL` on AXWebArea / `AXDocument`), nearby text by walking ancestors (time/node-budgeted). Sets `AXManualAccessibility` on Chrome/Electron. Skips secure text fields. Runs off the main thread.
- `ScreenSnapshot.swift` — ScreenCaptureKit 640×320pt crop around cursor (excludes our own windows), red ring marks pointer, JPEG. Needs Screen Recording permission; optional.
- `ClaudeClient.swift` — streaming Messages API (`anthropic-version: 2026-10-21`, no temperature/top_p), server tool `web_search_20250305` with `max_uses: 3`. Text before a `server_tool_use` block is treated as preamble and cleared.
- `Prompt.swift` — system prompt defining the card format (Markdown: `# Name`, `_type · identity_`, summary, 4–6 bullets). Screen text is treated as untrusted data.
- `Lens.swift` — LensController manages a stack of LensCards (each a non-activating floating NSPanel + LensViewModel). Hotkey over a card with text selected inside it opens a new card cascaded 32pt down-right on top (selection read via `copy:` + clipboard restore). Hotkey elsewhere replaces undragged cards. Esc closes the key/topmost card. Each card has an originPID (the app where the lookup started, inherited by stacked cards and previews): cards are hidden when another app activates and shown again when the origin app is frontmost (NSWorkspace didActivateApplication). No outside-click dismissal (per Jeet). A new lookup from outside the cards replaces undragged cards of the same origin app; dragging a card (header) pins it. LensViewModel (turns, follow-ups, sources from citations), SwiftUI LensView + line-based streaming Markdown renderer.
- `WebCard.swift` — hovering a source chip for 0.4s (`HoverArea`, an AppKit tracking area with `.activeAlways`, since SwiftUI hover doesn't fire in our non-activating panels while another app is active) opens the page in a floating WKWebView panel beside the card (right, else left, else cascaded). One unpinned preview per card; closing a card closes its previews. Cards and previews share the `StackCard` protocol in LensController's stack. ⌘` over a preview reads the page with JavaScript (`WebCard.inspect`: selection, caretRangeFromPoint word + its block, enclosing <a href>, title/URL/page text); links open another preview, words get a stacked card. Non-scriptable pages (PDFs) fall back to AX + copy. ⌘` with the pointer on a hyperlink in any app (AXLink + AXURL on the hit element or up to 5 ancestors, http/https only, no selection) opens that page in a preview at the pointer instead of a card. `URLSniffer` (ContextCapture.swift) also treats URL-shaped text as a link: a selection that is wholly a URL (line-wrapped PDF URLs joined; bare domains need www., a path or a common TLD; upgraded to https), or the URL token containing the hovered word. Inside our own cards, inline citation links ([label](url) in the card Markdown, see `MarkdownLinks`) open in a preview beside the card: on click (OpenURLAction), or on ⌘` when the pointer is on the link (AX link, or the line's only link / the link whose label holds the hovered word) or the selection equals a link label.
- `ContextCapture.swift` also has `Clipboard.capture` (copy + restore user clipboard) and `SelectionCopier` (synthetic ⌘C) used whenever AX reports no selection (Pages, WhatsApp, Catalyst/Electron apps), except in code editors that copy the whole line on ⌘C with no selection (VS Code, Cursor, Antigravity, Windsurf, Sublime, JetBrains, Zed). A hovered "word" not found in the surrounding text (UI labels like "Message") is dropped. Prompt tells Claude to resolve the specific real-world entity from chat/page context (e.g. a restaurant over a dictionary meaning) and never describe UI elements.
- `Settings.swift` — sectioned main window (NavigationSplitView): General (shortcut recorder with suggestions ⌘` ⌥` ⌃` ⌥⌘L and conflict warnings, launch at login via SMAppService, how-to), AI (key, model, web search), Cards & previews (screenshot, hover previews on/off + delay), Permissions (live status), About. API key in `~/Library/Application Support/Context Lens/anthropic-api-key` (0600), cached in memory; migrated once from the old Keychain item; fallback env `ANTHROPIC_API_KEY`. Not Keychain because without a team ID the data-protection keychain fails (-34018) and the legacy keychain re-prompts after every rebuild, model picker (default `claude-haiku-5-5` for speed), web-search and screenshot toggles, live permission status.

## Coordinates gotcha
`NSEvent.mouseLocation` is bottom-left origin (Cocoa); AX and CoreGraphics/ScreenCaptureKit use top-left origin of the primary display. Convert with `y = NSScreen.screens[0].frame.maxY - y`.

## Testing without the hotkey (debug harness)
- `Debug.swift`: opt-in (`defaults write com.jeet.ContextLens debugHooks -bool YES`, relaunch) distributed-notification commands: `locate|select <bundle> <text>`, `lookup|capture <x> <y> [bundle]`, `probe <x> <y>`, `closeall`. Results land in `~/Library/Application Support/Context Lens/debug/result.json`.
- Build the driver once: `swiftc -O Scripts/lens-debug.swift -o build.noindex/lens-debug`. Then `Scripts/lens-test.sh <bundle-id> <text> [capture|lookup|select]` activates the app, finds the text via AX, runs Context Lens there, and prints the capture + card. `lookup` calls the API (costs tokens); `capture` doesn't.
- The shell itself has no Accessibility permission; all AX work happens inside the app.

## Status / history
- Git repo (local only, one commit per feature). Verified by script on 2026-12-05: TextEdit (hover, selection, plain-text URLs), Safari (words, hyperlinks, URLs), Preview PDFs, cards (hover a word in a card → stacked card). Chrome hover: AX character positions often unavailable in background testing; we drop Chrome's bogus range-at-0 answer and let Claude pick from the element text. Needs a hands-on check.
- App-specific AX quirks: Chrome and Preview answer AXRangeForPosition with 0 (validated against AXBoundsForRange; fallback = per-word bounds, closest box). Chrome hit tests can stop at containers (walk down). Safari address bar keeps focus after opening a page (ignore focused one-line fields away from the pointer).

## Next ideas
- Cache cards per entity for instant repeat lookups.
- Entity-specific card layouts; configurable hotkey.
- Fast local first paint (Wikidata entity linking) before Claude streams in.
