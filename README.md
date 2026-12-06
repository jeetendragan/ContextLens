# Context Lens

Point at any text on your Mac, press **⌘`**, and a card pops up next to the cursor telling you what it is: who a person is and how prominent they are, what a company does, what a term means. It uses the surrounding page to pick the right meaning.

## How it works

1. **Hotkey**: a global Carbon hotkey (⌘`). It needs no permissions.
2. **Read the screen**: through the macOS Accessibility API it reads:
   - your selected text, if any (this takes priority),
   - the exact word and sentence under the cursor,
   - the window title, the URL (Safari and Chrome), and nearby text from the page.
   It turns on `AXManualAccessibility` for Chrome and Electron apps so their web content is readable. It skips password fields.
3. **Screenshot** (optional): a 640×320 crop around the cursor with a red ring marking the pointer. This covers PDFs, images and apps that don't expose text.
4. **Claude**: everything goes to the Messages API (Haiku 5.5 by default), with the server-side web search tool for current facts. The card streams in, sources appear as chips, and you can ask follow-ups in the box at the bottom.

## Build and run

Requirements: macOS 14 or later, and Xcode or the Command Line Tools (`xcode-select --install`).

```bash
cd ContextLens
chmod +x build.sh
./build.sh
open "build/Context Lens.app"
```

On first launch:
1. Paste your Claude API key in Settings (get one at https://platform.claude.com). It's stored in your Keychain.
2. Grant **Accessibility** (System Settings → Privacy & Security → Accessibility → enable Context Lens).
3. Optionally grant **Screen Recording** for the screenshot context.
4. Quit and reopen the app once after granting permissions.

A magnifier icon appears in the menu bar. Point at a name on any page and press ⌘`. Esc or a click elsewhere closes the card.

### Permissions across rebuilds
`build.sh` signs ad hoc by default, so macOS treats each rebuild as a new app and you'll need to re-enable Accessibility. To avoid that, create a self-signed code-signing certificate in Keychain Access (Certificate Assistant → Create a Certificate → Code Signing) and build with:
```bash
SIGN_ID="Your Cert Name" ./build.sh
```

## Project layout

| File | What it does |
|---|---|
| `App.swift` | Entry point, menu bar item, hotkey registration |
| `HotKey.swift` | Global hotkey (Carbon) |
| `ContextCapture.swift` | Accessibility: selection, word under cursor, URL, nearby text |
| `ScreenSnapshot.swift` | ScreenCaptureKit crop around the cursor |
| `ClaudeClient.swift` | Streaming Messages API client with web search |
| `Prompt.swift` | System prompt and card format |
| `Lens.swift` | Floating panel, view model, Markdown rendering |
| `Settings.swift` | API key (Keychain), model, toggles, permission status |

## Ideas for next steps
- Cache cards per entity so repeat lookups are instant
- Entity-specific cards (people: photo and links; companies: live ticker)
- A configurable hotkey
- Local entity linking (Wikidata) for a sub-second first paint before Claude responds
