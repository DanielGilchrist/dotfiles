#!/bin/sh
cd "$(dirname "$0")/.." || exit 1
home=$(mktemp -d) || exit 1
trap 'rm -rf "$home"' EXIT
export XDG_DATA_HOME="$home/data" XDG_STATE_HOME="$home/state" XDG_CACHE_HOME="$home/cache"
nvim --headless -u NONE -i NONE -n -l tests/run.lua "$@"
