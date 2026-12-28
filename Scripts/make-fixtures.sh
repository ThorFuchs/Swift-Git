#!/usr/bin/env bash
# Makes the repositories in Tests/GitTests/Fixtures again, always with the same commits.
set -euo pipefail
cd "$(dirname "$0")/../Tests/GitTests"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=Test GIT_COMMITTER_NAME=Test
export GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_EMAIL=test@example.com
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
for format in sha1 sha256; do
  git init -q -b main --object-format="$format" "$work/$format"
  (
    cd "$work/$format"
    mkdir -p content/posts
    echo one > content/posts/hello.md
    seq 2000 > numbers.txt
    git add -A && git commit -q -m one && git tag -a v1 -m one
    echo two > content/posts/hello.md
    echo end >> numbers.txt
    git add -A && git commit -q -m two
    git gc -q --aggressive
  )
  rm -rf "Fixtures/$format"
  mkdir -p "Fixtures/$format/objects/pack"
  # Only what a reader needs.
  cp "$work/$format/.git/"{HEAD,config,packed-refs} "Fixtures/$format/"
  cp "$work/$format/.git/objects/pack/"*.{pack,idx} "Fixtures/$format/objects/pack/"
  chmod -R u+w "Fixtures/$format"
done
