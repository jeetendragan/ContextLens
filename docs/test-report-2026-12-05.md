# Context Lens test run, 5 Dec 2026

Computer-use access wasn't granted, so I added a test hook to the app (off unless `debugHooks` is set) and drove lookups by script: it finds text on screen through accessibility and runs Context Lens at that point, just as if you pointed and pressed the hotkey. Test files: a TextEdit note, a PDF of it in Preview, and a small web page in Safari and Chrome. WhatsApp, Notes and chats were not touched.

## Results

| App | Scenario | Result |
|---|---|---|
| TextEdit | Hover a company, person, term, restaurant | Pass |
| TextEdit | Select a phrase ("re-Invent" → AWS re:Invent) | Pass |
| TextEdit | Hover a plain-text URL | Pass after fix (it was opening only the domain) |
| Card | Hover a word inside a card → stacked card | Pass after new feature (it used to require a selection) |
| Safari | Hover words, a hyperlink, a plain-text URL | Pass after fix (the address bar's text was taken as your selection) |
| Preview PDF | Hover words, a URL | Pass after fix (it always read the page's first word) |
| Chrome | Hyperlink under the pointer | Pass |
| Chrome | Hover a word | Partial. Chrome doesn't report which word is under the pointer in my background tests. Context Lens now sends the line under the pointer and Claude picks the likely target, which worked for "Los Tacos". Needs a quick hands-on check by you. |
| Screenshot path | | Not tested (Screen Recording is off for Context Lens) |

## Intent (the goal you set)
Cards now start from why you're probably looking something up. Examples from the runs:
- "compare Snowflake and Databricks pricing" → Databricks card about DBU pricing vs Snowflake credits (before: valuation and IPO talk).
- "Dinner Friday at Dhamaka" → booking windows, must-orders, price, and the date of the coming Friday.
- "p99 latency regressed after the gRPC change" → what p99 means and how to confirm the regression.
- Cards now always list sources (search results are shown when Claude doesn't cite inline).

## Commits (local, not pushed)
See `git log`: one commit per change, starting from a snapshot of the code as it was.

## Things for you
- A macOS permission prompt is probably waiting on screen ("… wants to control Google Chrome"), from one test command. Deny it: nothing needs it.
- Test tabs are open in Safari and Chrome (a local "Infra reading list" page), plus the test note in TextEdit and its PDF in Preview. Close them whenever.
- To turn the test hook off: `defaults delete com.jeet.ContextLens debugHooks`.
