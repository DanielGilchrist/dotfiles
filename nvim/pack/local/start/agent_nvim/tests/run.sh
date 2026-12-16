#!/bin/sh
cd "$(dirname "$0")/.." || exit 1
exec nvim --headless -u NONE -i NONE -n -l tests/run.lua "$@"
