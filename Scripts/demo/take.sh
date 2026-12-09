#!/bin/bash
# take.sh <lookup|underline|followup|preview> <out.mp4>: records one demo of Context Lens over the sample article.
# Needs debugHooks on, build.noindex/{Reader.app,lens-debug,stage-post} built, and nobody using the Mac.
cd "$(dirname "$0")/../.."
L=build.noindex/lens-debug; P=build.noindex/stage-post; APP=com.jeet.LensStage
DBG="$HOME/Library/Application Support/Context Lens/debug"
REC="${REC:-0 40 1008 888}"; T="${TERM1:-ASML}"
loc() { $L locate $APP "$1" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("x",0),d.get("y",0))'; }
card() { $L topcard | python3 -c "import json,sys;d=json.load(sys.stdin);f=d['frame'];print(f[0]+f[2]*$1,f[1]+f[3]*$2)"; }
export LENS_TIMEOUT=60
$L demo 1 >/dev/null; $L hloff >/dev/null; $L closeall >/dev/null
osascript -e "tell application id \"$APP\" to activate"; sleep 0.6
read X Y <<<"$(loc "$T")"; echo "target $X $Y"
$P pointer 620 640 1; sleep 0.5
case "$1" in
lookup)
  $L rec $REC $APP; sleep 1
  $P pointer $X $Y 900; sleep 1.2
  $P keys 'Press  ⌥ `'; sleep 0.5
  (sleep 0.8; $P keysoff) &
  $L lookup $X $Y > build.noindex/take.json; sleep 3.5
  ;;
underline)
  $L rec $REC $APP; sleep 0.8
  $P keys 'Hold  ⌥ `'; sleep 0.4
  $L highlight $APP > build.noindex/take.json; sleep 0.7; $P keysoff; sleep 2.2
  read X Y <<<"$(loc "${TERM2:-CoWoS}")"; $P pointer $X $Y 900; sleep 1.3
  $L hlopen "${TERM2:-CoWoS}" >> build.noindex/take.json; sleep 3
  ;;
followup)
  $L lookup $X $Y > build.noindex/take.json
  $P pointer $(card 0.45 0.93) 1; sleep 0.5
  $L rec $REC $APP; sleep 1.5
  $P keys "$ASK"; $L ask "$ASK" >/dev/null; sleep 1.5; $P keysoff
  for i in $(seq 40); do sleep 0.4; $L topcard | grep -q '"working" : false' && break; done
  $L topcard >> build.noindex/take.json; sleep 3.5
  ;;
preview)
  $L lookup $X $Y > build.noindex/take.json
  $P pointer $(card 0.5 0.84) 1; sleep 0.5
  $L rec $REC $APP; sleep 1.2
  $P pointer $(card 0.22 0.84) 700; sleep 1
  $L cardpreview "$URL"; sleep 6
  ;;
esac
$L recstop; cp "$DBG/rec.mp4" "$2"
$L appshot $REC $APP >/dev/null; cp "$DBG/shot.png" "${2%.mp4}.png"
$L hloff >/dev/null; $L closeall >/dev/null; $P hidepointer; ls -la "$2"
