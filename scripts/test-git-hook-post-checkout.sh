#!/usr/bin/env bash
# Test harness for scripts/git-hooks/post-checkout. Run from anywhere:
#   bash scripts/test-git-hook-post-checkout.sh
# Needs git and jq; bd is replaced by a stub that records its calls.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $1" >&2; exit 1; }

export XDG_CONFIG_HOME="$TMP/config" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
PINS="$XDG_CONFIG_HOME/beads/trusted-endpoints.json"
LOG="$TMP/bd.log"
mkdir -p "$TMP/bin" "$XDG_CONFIG_HOME/beads"
# Stub bd: logs the env override and, like real bd, pins the confirmed host for $PWD.
cat > "$TMP/bin/bd" <<EOF
#!/bin/sh
echo "\${BEADS_DOLT_SERVER_HOST:-none}" >> "$LOG"
[ -n "\${BEADS_DOLT_SERVER_HOST:-}" ] || exit 1
k="\$(pwd -P)/.beads"
jq --arg k "\$k" --arg o "mysql://\$BEADS_DOLT_SERVER_HOST:3306" \
  '.workspaces[\$k]["dolt-server"] = \$o' "$PINS" > "$PINS.tmp" && mv -f "$PINS.tmp" "$PINS"
EOF
chmod +x "$TMP/bin/bd"
export PATH="$TMP/bin:$PATH"

MAIN="$TMP/repo"
git init -q "$MAIN" && cd "$MAIN" || fail "git init"
mkdir -p .beads scripts/git-hooks && echo '{}' > .beads/metadata.json
cp "$REPO_ROOT/scripts/git-hooks/post-checkout" scripts/git-hooks/
git add -A && git -c user.name=t -c user.email=t@t commit -qm init
git config core.hooksPath scripts/git-hooks
MAIN="$(pwd -P)"
pins() { printf '%s' "$1" > "$PINS"; }
pinned() { jq -r --arg k "$1/.beads" '.workspaces[$k]["dolt-server"] // empty' "$PINS"; }

# 1. New worktree copies the main checkout's pin and gets .beads 0700.
pins "{\"version\":1,\"workspaces\":{\"$MAIN/.beads\":{\"dolt-server\":\"mysql://db.example:3306\"}}}"
git worktree add -q "$TMP/wt1" 2>/dev/null || fail "worktree add"
WT1="$(cd "$TMP/wt1" && pwd -P)"
[ "$(pinned "$WT1")" = "mysql://db.example:3306" ] || fail "wt1 not pinned to main's host"
[ "$(stat -c %a "$WT1/.beads")" = 700 ] || fail "wt1 .beads not 0700"
[ "$(cat "$LOG")" = "db.example" ] || fail "bd not called once with main's host: $(cat "$LOG")"

# 2. An already-pinned worktree does not call bd again.
: > "$LOG"
(cd "$WT1" && git checkout -q --detach) || fail "checkout in wt1"
[ -s "$LOG" ] && fail "bd called for an already-pinned worktree"

# 3. No pin for the main checkout: nothing is trusted (committed config is not a source).
pins '{"version":1,"workspaces":{}}'
git worktree add -q "$TMP/wt2" 2>/dev/null || fail "worktree add wt2"
[ -s "$LOG" ] && fail "bd called without a main-checkout pin"
[ -z "$(pinned "$(cd "$TMP/wt2" && pwd -P)")" ] || fail "wt2 pinned without a source"

echo "PASS: post-checkout hook"
