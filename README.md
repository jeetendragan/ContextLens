<img src="images/icon.png" width="84" alt="">

# Context Lens

Point at any name, company or term on your Mac, press **⌥\`**, and a card tells you what it is. It reads the page around your pointer to get the right one, searches the web, and lists its sources.

![Pointing at a name in an article opens a card about that person](images/lookup.jpg)

## What it does

- **Tap ⌥\`** to look up the word under your pointer, or whatever you've selected. It works in most apps, PDFs included. On a link, it opens the page in a preview.
- **Hold ⌥\`** to underline the people, companies, acronyms and jargon in the front window. Hover over one for its card.
- **Ask a follow-up** in the card, typed or spoken. Speech is turned into text on your Mac.
- **Preview sources** beside the card by hovering over them.
- **Stack cards** by looking up a word inside a card. Esc closes the top one, and dragging a card keeps it open.

## Install

You need macOS 14 or later, Apple's Command Line Tools 26 or later (`xcode-select --install`), and a [Claude API key](https://platform.claude.com/settings/keys). You pay Anthropic for what you use.

```bash
git clone https://github.com/jeetendragan/ContextLens.git
cd ContextLens
./build.sh && open "/Applications/Context Lens.app"
```

Then:

1. Paste your API key into the window that opens.
2. Allow **Accessibility** when macOS asks. Context Lens needs it to read the text under your pointer.
3. Optionally allow **Screen Recording**, which helps with PDFs, images and Chrome, and **Microphone**, for spoken follow-ups.

To remove it, quit the app, then delete `/Applications/Context Lens.app` and `~/Library/Application Support/Context Lens`.

### Keeping permissions across rebuilds

Without a signing certificate, macOS treats every build as a new app and asks for permissions again. To avoid that, create a self-signed code-signing certificate named `Context Lens Dev` in Keychain Access (Certificate Assistant › Create a Certificate). `build.sh` uses it automatically.

## Privacy

Context Lens reads the screen only when you press the shortcut. It has no server and no account.

| | |
|---|---|
| **Sent to Anthropic** | The text around your pointer, the app and window name, the page address, and a small screenshot around the pointer (you can turn this off). Holding the key sends the front window's visible text. |
| **Kept on your Mac** | Your API key, in a file only your account can read, and the usage stats shown in App Health. |
| **Never read** | The contents of password fields. |

## How it works

A global hotkey triggers a read of the screen through the macOS Accessibility API, with on-screen text recognition as a fallback for underlines. That context goes to Claude (Haiku 5.5 unless you pick another model) with web search, and the answer streams into a floating SwiftUI panel. It's a plain Swift package with no dependencies.

[CLAUDE.md](CLAUDE.md) has the architecture notes and the test hooks.

## License

[MIT](LICENSE)
