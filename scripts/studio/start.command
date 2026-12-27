#!/bin/sh
set -eu
cd "$(dirname "$0")"
if [ "$#" -eq 0 ]; then
  if [ "$(uname -s)" = Darwin ]; then
    work="$HOME/Library/Application Support/CET/Transfers"
  else
    work="${XDG_DATA_HOME:-$HOME/.local/share}/cet/transfers"
  fi
  (umask 077; mkdir -p "$work")
  echo "本机传输目录 $work"
  set -- --workspace "$work" --docker --minutes 60 --open-browser
fi
for interpreter in .venv/bin/python ../.studio-python/bin/python python3 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
  if "$interpreter" -I -B -c 'import sys;sys.exit(sys.version_info<(3,11))' 2>/dev/null; then
    exec "$interpreter" -I -B cet_studio.py "$@"
  fi
done
echo "CET Studio 需要 Python 3.11 或以上版本。" >&2
exit 1
