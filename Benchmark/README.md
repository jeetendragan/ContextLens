# Context Lens benchmark

How well does a model explain something you point at on your screen? Each case gives the model what Context Lens would see, such as a selection, the text around it and a screenshot, and checks the card it writes.

Every case is made up: the sentences were written for this test and the screenshots were drawn by `shots.swift`. One case is based on a public web page, reworded.

## Results

| Model | Right subject | Right facts | Passed every check | Full card, median | Searched | Terms underlined |
|---|---|---|---|---|---|---|
| claude-haiku-5-5 | 60/60 | 60/60 | 40/60 | 6.7 s | 50/60 | 54/57 |
| qwen3-vl:8b | 60/60 | 57/60 | 57/60 | 7.4 s | 60/60 | 51/57 |
| qwen3-vl:4b | 60/60 | 55/60 | 50/60 | 5.4 s | 58/60 | 48/57 |
| llama3.1:latest | 45/60 | 41/60 | 33/60 | 4.8 s | 52/60 | 38/57 |

Llama can't see pictures, so it fails the cases that only have one. Cards over the word limit fail "Passed every check", which is the only thing Claude fails on.

The automatic checks look at the subject, a few required facts and the layout. **They miss many wrong facts**, so read the cards in `results/` before trusting a model. Claude's answers are from 9 and 10 December 2026. Most came before the latest wording of the app's instructions, so they aren't an exact like-for-like comparison.

## Run it on another model

You need a Mac and [Ollama](https://ollama.com), with the model already downloaded. From the project folder:

```bash
swift build -c release
.build/release/ContextLens --eval Benchmark/cases.json Benchmark/results/my-model.json my-model:8b 3
python3 Benchmark/score.py Benchmark/cases.json Benchmark/results/my-model.json
```

The `3` is how many times to ask each case, since models answer differently each time. Answers already in the results file are kept and only missing ones are asked, so a run can be stopped and continued, and a paid model is paid for once. Changing a case asks it again.

Models named `claude-…` use the Claude key saved in the app, and cost money.

To compare models, give `score.py` several results files.

## Add a case

Cases are in `cases.json`. A lookup has:

- `word` or `selection`: what's pointed at, with the `sentence` around it. `page`, `window`, `url` and `app` are optional.
- `title`, `facts`, `not`: patterns the heading must match, the card must mention, and the card must not mention.
- `rows`: for several things selected at once, the ones that each need their own line.
- `picture`: true if the model gets only the screenshot.

Don't use real messages, names of private people, or screenshots of your own screen.
