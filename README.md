<img src="images/icon.png" width="84" alt="">

# Context Lens

Point at any name, company or term on your Mac, press **⌥\`**, and a card tells you what it is. It reads the page around your pointer to get the right one, searches the web, and lists its sources.

![Pointing at a name in an article opens a card about that person](images/lookup.jpg)

## Why Context Lens

Reading the news, an article or an AI chat, you keep hitting words and sentences you don't quite get. Looking them up means a new tab, a search, or another question to the chatbot, and each one breaks your focus.

Context Lens keeps you where you are. Select the part you don't understand and press **⌥\`**, and a card explains it in context, right there. You don't have to type a question.

When a card searches the web, it cites its sources, and each one opens in a pop-up beside it. Select something in a card or a source to go a level deeper, as many times as you like, and ask follow-ups on any card. Esc closes the pop-ups one at a time, newest first.

The pop-ups stay with the window or tab you opened them from. Switch to another tab, window or app and they disappear; switch back and they're where you left them.

It's built for curious, lazy nerds who love a good rabbit hole.

Context Lens runs on the Claude API today. It can also use [an open source model](#using-an-open-source-model) on your own Mac, which is still being tested.

## What it does

- **Tap ⌥\`** to look up the word under your pointer, or whatever you've selected. It works in most apps, PDFs included. On a link, with nothing selected, it opens the link in your browser.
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

## Using an open source model

Context Lens can run on a model on your own Mac instead of Claude, with no API key. Install [Ollama](https://ollama.com/download), then in **Settings › AI** choose "Open source model on this Mac" and download one.

### Give it web search

Open source models can't search the web by themselves, so Context Lens searches for them. Choose how in **Settings › AI › Search with**, then press **Test**:

| Search | Setup | Cost |
|---|---|---|
| Wikipedia | None | Free |
| [SearXNG](https://docs.searxng.org) | Run `Scripts/setup-searxng.sh` once | Free |
| [Tavily](https://tavily.com) | None for light use, or a key | Free for light use |
| [Brave](https://brave.com/search/api/) | A key | See their pricing |
| [Exa](https://exa.ai) | A key | See their pricing |
| Any other search API | See below | Up to you |

For any other API, choose **Another search API** and copy its address from its documentation, with `{query}` where the search words go:

```
https://api.example.com/search?q={query}
```

If it needs a key, enter the name of the key header and the key. If it needs a POST, paste the JSON to send, such as `{"query": "{query}"}`. Context Lens finds the titles and links in the answer by itself. If a search fails, it uses Wikipedia.

SearXNG runs on your Mac while Context Lens needs it, and nothing starts at login. Your search words still go to the search engines it asks.

## Privacy

Context Lens reads the screen only when you press the shortcut. It has no server and no account.

| | |
|---|---|
| **Sent to Anthropic** | The text around your pointer, the app and window name, the page address, and a small screenshot around the pointer (you can turn this off). Holding the key sends the front window's visible text. |
| **Kept on your Mac** | Your API key, in a file only your account can read, and the usage stats shown in App Health. |
| **Never read** | The contents of password fields. |

## How it works

A global hotkey triggers a read of the screen through the macOS Accessibility API, with on-screen text recognition as a fallback for underlines. That context goes to Claude (Haiku 5.5 unless you pick another model) with web search, and the answer streams into a floating SwiftUI panel. It's a plain Swift package with no dependencies.

[CLAUDE.md](CLAUDE.md) has the architecture notes and the test hooks, and [Benchmark](Benchmark/) compares how well different models do.

## License

[MIT](LICENSE)
