#!/usr/bin/env bash
# Makes the repositories in Tests/GitTests/Fixtures again, always with the same commits. Needs Git 2.48 or newer.
set -euo pipefail
cd "$(dirname "$0")/../Tests/GitTests"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=Test GIT_COMMITTER_NAME=Test
export GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_EMAIL=test@example.com
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
for format in sha1 sha256; do
  git init -q -b main --object-format="$format" --ref-format=files "$work/$format"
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
  rm -rf "Fixtures/$format" "Fixtures/$format-reftable"
  mkdir -p "Fixtures/$format/objects/pack"
  # Only what a reader needs.
  cp "$work/$format/.git/"{HEAD,config,packed-refs} "Fixtures/$format/"
  cp "$work/$format/.git/objects/pack/"*.{pack,idx} "Fixtures/$format/objects/pack/"

  # The same repository with its references in tables: a large one with several blocks and an index, and newer small ones.
  (
    cd "$work/$format"
    git refs migrate --ref-format=reftable
    for number in $(seq 1000 1299); do echo "create refs/heads/topic/$number main~1"; done | git update-ref --stdin
    git pack-refs --all
    export GIT_TEST_REFTABLE_AUTOCOMPACTION=false
    git branch -f topic/1100 main
    git branch -q -D topic/1200
    git symbolic-ref refs/heads/alias refs/heads/topic/1100
  )
  cp -R "Fixtures/$format" "Fixtures/$format-reftable"
  rm "Fixtures/$format-reftable/packed-refs"
  cp -R "$work/$format/.git/"{HEAD,config,reftable} "Fixtures/$format-reftable/"
  chmod -R u+w "Fixtures/$format" "Fixtures/$format-reftable"
done
