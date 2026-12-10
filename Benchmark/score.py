#!/usr/bin/env python3
"""score.py <cases.json> <results.json> [more results…]: automatic checks on --eval runs. With several results it prints a table
comparing them. Accuracy still needs a person to read the cards."""
import json, re, sys
from statistics import median
cases = json.load(open(sys.argv[1]))
L = {c["id"]: c for c in cases["lookups"]}; U = {c["id"]: c for c in cases["underlines"]}
hit = lambda p, t: re.search(p, t, re.I | re.M)
def lookup(r):
    c, t = L[r["id"]], r["text"].strip()
    lines = [l for l in t.split("\n") if l.strip()]
    title = lines[0] if lines else ""
    bullets = sum(1 for l in lines if re.match(r"\s*[-*] \*\*", l))
    why = []   # what failed, in words
    if "error" in r or not t: why.append("no answer")
    topic = bool(hit(c["title"], title)) if c["title"] else True
    if not topic: why.append("wrong heading")
    facts = all(hit(p, t) for p in c["facts"]) and not any(hit(p, t) for p in c["not"])
    missing = [w for w in c.get("rows", []) if not hit(r"^\s*[-*] \*\*[^*]*" + w, t)]   # several things selected: each gets its own row
    why += ["no row for " + w.replace(".", "-") for w in missing]
    facts = facts and not missing
    if c["id"] == "unknown" and not all(hit(p, t) for p in c["facts"]): why.append("didn't admit it doesn't know")
    else: why += [f'doesn\'t mention {p.replace("|", " or ")}' for p in c["facts"] if not hit(p, t)]
    why += [f"mentions {p}" for p in c["not"] if hit(p, t)]
    layout = []
    if c["id"] != "unknown":
        if not title.startswith("# "): layout.append("no heading")
        if len(lines) < 2 or not lines[1].lstrip().startswith("_"): layout.append("no type line under the heading")
        if not min(3, len(c.get("rows") or [0] * 3)) <= bullets <= 6: layout.append(f"{bullets} facts instead of 3 to 6")
        if len(t.split()) > 160: layout.append(f"{len(t.split())} words, over the limit of 160")
    return dict(topic=topic, facts=facts, layout=not layout, error="error" in r or not t, why=why + layout)
def score(res):
    out = []
    for r in res["results"]:
        if r["id"] not in L and r["id"] not in U: continue
        if r["kind"] == "lookup":
            s = lookup(r); s["pass"] = s["topic"] and s["facts"] and s["layout"] and not s["error"]
        else:
            c = U[r["id"]]; got = {t[0].lower() for t in r.get("terms", [])}
            s = dict(found=sum(w.lower() in got for w in c["want"]), want=len(c["want"]),
                     wrong=[w for w in c["avoid"] if w.lower() in got], extra=sorted(got - {w.lower() for w in c["want"]}))
            s["pass"] = s["found"] >= 0.8 * s["want"] and not s["wrong"]
        out.append({**r, "score": s})
    return out, [o for o in out if o["kind"] == "lookup"], [o for o in out if o["kind"] == "underline"]
if len(sys.argv) > 3:
    print("| Model | Right subject | Right facts | Passed every check | Full card, median | Searched | Terms underlined |\n|---|---|---|---|---|---|---|")
    for f in sys.argv[2:]:
        res = json.load(open(f)); _, lk, un = score(res); n = len(lk)
        of = lambda k: f"{sum(o['score'][k] for o in lk)}/{n}"
        print(f"| {res['model']} | {of('topic')} | {of('facts')} | {of('pass')} | {median(o['total'] for o in lk):.1f} s | {sum(o['searched'] for o in lk)}/{n} | {sum(o['score']['found'] for o in un)}/{sum(o['score']['want'] for o in un)} |")
    sys.exit()
out, lk, un = score(json.load(open(sys.argv[2])))
for i in list(L) + list(U):
    rs = [o for o in out if o["id"] == i]
    print(f'{i:15}', sum(o["score"]["pass"] for o in rs), "/", len(rs), [{k: v for k, v in o["score"].items() if k != "pass"} for o in rs if not o["score"]["pass"]])
for k in ("topic", "facts", "layout", "pass"): print(k, sum(o["score"][k] for o in lk), "/", len(lk))
print("searched", sum(o["searched"] for o in lk), "| first", median(o["first"] for o in lk), "| total median", median(o["total"] for o in lk), "max", max(o["total"] for o in lk))
print("underline total median", median(o["total"] for o in un), "found", sum(o["score"]["found"] for o in un), "/", sum(o["score"]["want"] for o in un))
json.dump(out, open(sys.argv[2].replace(".json", "-scored.json"), "w"), indent=1)
