#!/bin/bash
# Installs SearXNG, a free search server, for Context Lens's open source models. Nothing starts at login:
# Context Lens starts it when a lookup needs it, and only this Mac can reach it.
# Run it again to update. To remove it, delete the folder below.
set -euo pipefail
HOME_DIR="$HOME/Library/Application Support/Context Lens/searxng"
mkdir -p "$HOME_DIR"
cd "$HOME_DIR"

if [ -d src/.git ]; then
  git -C src pull -q --ff-only
else
  git clone -q --depth 1 https://github.com/searxng/searxng.git src
fi

if command -v uv >/dev/null; then
  [ -x venv/bin/python ] || uv venv -q --python 3.12 venv
  uv pip install -q --python venv/bin/python -r src/requirements.txt
else
  PY=""
  for p in python3.13 python3.12 python3.11 python3.10 python3; do
    if command -v "$p" >/dev/null && "$p" -c 'import sys; sys.exit(sys.version_info < (3, 10))'; then PY="$p"; break; fi
  done
  [ -n "$PY" ] || { echo "SearXNG needs Python 3.10 or later. Install uv (https://docs.astral.sh/uv) or Python, then run this again."; exit 1; }
  [ -x venv/bin/python ] || "$PY" -m venv venv
  venv/bin/python -m pip install -q -r src/requirements.txt
fi

if [ ! -f settings.yml ]; then
  (umask 077; cat > settings.yml <<YML
use_default_settings: true
general:
  instance_name: "Context Lens search"
search:
  formats: [html, json]   # Context Lens reads json
server:
  bind_address: "127.0.0.1"   # this Mac only
  port: 8917
  secret_key: "$(openssl rand -hex 32)"
  limiter: false
YML
)
fi

echo "SearXNG is ready. In Context Lens, choose it in Settings > AI > Search with, then press Test."
