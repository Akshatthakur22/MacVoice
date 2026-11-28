#!/bin/sh
# Records your own voice for both benchmark corpora, then runs the benchmark
# on it. Recordings stay in .build (git-ignored) and never leave this Mac.
# Usage: scripts/record_my_voice.sh [name]   (default name: Me)
set -eu
REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
NAME=${1:-Me}
OUT="$REPO_ROOT/.build/benchmark-audio/$NAME"
for corpus in dictation jargon; do
  echo "== $corpus sentences =="
  swift "$REPO_ROOT/scripts/record_voice.swift" "$REPO_ROOT/Benchmarks/$corpus.txt" "$OUT/$corpus"
done
echo
echo "Now measure accuracy on your voice:"
echo "  VOICES=$NAME LOCALE=en-IN scripts/run_benchmark.sh"
