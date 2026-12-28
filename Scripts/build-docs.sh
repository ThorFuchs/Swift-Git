#!/usr/bin/env bash
# Builds the DocC archive. A warning, such as a link that leads nowhere, fails the build.
#
#   bash Scripts/build-docs.sh [OUT]      OUT must be new or empty, by default a temporary directory
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-$(mktemp -d)}"
mkdir -p "$out"
[[ -z "$(ls -A "$out")" ]] || { echo "error: $out is not empty" >&2; exit 2; }
docc=(docc)
if [[ "$(uname)" == Darwin ]]; then docc=(xcrun docc); fi

log="$(swift package dump-symbol-graph --minimum-access-level public --skip-synthesized-members 2>&1)" || { echo "$log"; exit 1; }
graphs="$(sed -n 's/^Files written to //p' <<< "$log" | tail -1)"
[[ -d "$graphs" ]] || { echo "$log"; echo "error: no symbol graphs" >&2; exit 1; }
mkdir "$out/symbols"
cp "$graphs/Git.symbols.json" "$out/symbols/"
"${docc[@]}" convert Sources/Git/Git.docc --fallback-display-name Git --fallback-bundle-identifier swift-git.Git \
  --additional-symbol-graph-dir "$out/symbols" --output-path "$out/Git.doccarchive" --warnings-as-errors
echo "Documentation: $out"
