#!/usr/bin/env bash
# Usage: core-test-project.sh <simplexmq-dir> <output-file> [input-project]
#
# Writes a cabal project file that builds the core against a local (patched)
# simplexmq checkout instead of the upstream commit pinned in cabal.project.
# <simplexmq-dir> is written as given. [input-project] defaults to the
# repository's cabal.project.
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "usage: $0 <simplexmq-dir> <output-file> [input-project]" >&2
  exit 2
fi

simplexmq_dir=$1
output=$2
input=${3:-$(dirname "$0")/../../cabal.project}

if [ ! -d "$simplexmq_dir" ]; then
  echo "error: simplexmq directory not found: $simplexmq_dir" >&2
  exit 1
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# A stanza is its header line plus the indented lines that follow it.
SIMPLEXMQ_DIR=$simplexmq_dir awk '
  function flush() {
    if (stanza == "") return
    if (is_simplexmq) removed++
    else printf "%s", stanza
    stanza = ""
    is_simplexmq = 0
  }
  stanza != "" && /^[ \t]/ {
    stanza = stanza $0 "\n"
    if ($1 == "location:" && $2 == "https://github.com/simplex-chat/simplexmq.git") is_simplexmq = 1
    next
  }
  { flush() }
  /^source-repository-package[ \t]*$/ { stanza = $0 "\n"; next }
  /^packages:/ { print "packages: . " ENVIRON["SIMPLEXMQ_DIR"]; next }
  { print }
  END {
    flush()
    if (removed != 1) {
      printf "error: expected exactly one simplexmq source-repository-package stanza, found %d\n", removed > "/dev/stderr"
      exit 1
    }
  }
' "$input" > "$tmp"

cp "$tmp" "$output"
