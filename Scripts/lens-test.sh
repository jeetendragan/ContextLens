#!/bin/bash
# lens-test.sh <bundle-id> <text> [capture|lookup|select]  — locate text in an app and run Context Lens on it.
# "select" selects the text first (text views only), then runs a lookup.
D="$(dirname "$0")/../build.noindex/lens-debug"
B="$1"; T="$2"; M="${3:-lookup}"
"$D" closeall >/dev/null
osascript -e "tell application id \"$B\" to activate" >/dev/null; sleep 0.8
if [ "$M" = select ]; then P=$("$D" select "$B" "$T"); M=lookup; else P=$("$D" locate "$B" "$T"); fi
X=$(echo "$P" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("x",""))')
Y=$(echo "$P" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("y",""))')
[ -z "$X" ] && { echo "locate failed: $P"; exit 1; }
"$D" "$M" "$X" "$Y" "$B" | python3 -c '
import json,sys
d=json.load(sys.stdin)
c=d.get("capture",{})
print("outcome:",d.get("outcome"),"| error:",d.get("error"),"| at:",d.get("at",""))
print("capture: word=%r sel=%r link=%r app=%r" % (c.get("word"),(c.get("selection") or "")[:60],c.get("link"),c.get("app")))
if d.get("preview"): print("preview:",d["preview"])
if d.get("markdown"): print(d["markdown"])
if d.get("sources"): print("sources:",d["sources"])'
