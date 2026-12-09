#!/usr/bin/env bash
# Offline check of the GCE pin's Node step: between the checkout and the install, the runner installs the Node in the
# pinned tree's .nvmrc with 03b-toolchain.sh's node_release, and the pin still answers the pinned sha.
#   bash lib/pin-node.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
cd "$tmp"
eval "$(sed -n '/^_gce_pin_runner_tree() {/,/^}/p' "$here/agent.sh")"
eval "$(sed -n "/^_PIN_FETCH_SH='/p" "$here/agent.sh")"
# A clone at the image's commit, with .nvmrc 24, and the pinned commit, with .nvmrc 26.
g() { git -c user.name=t -c user.email=t@example.com "$@"; }
r="$tmp/ws"; git init -q "$r"; echo v24.22.1 > "$r/.nvmrc"; g -C "$r" add .nvmrc; g -C "$r" commit -qm one
echo v26.13.1 > "$r/.nvmrc"; g -C "$r" commit -qam two; S="$(git -C "$r" rev-parse HEAD)"; g -C "$r" checkout -q HEAD~1
# The toolchain's node_release, stubbed: it records the version it was asked for.
mkdir -p "$tmp/sb/packer/scripts"
printf 'node_release() {\n  echo "node $1" >> %s/node.log\n}\n' "$tmp" > "$tmp/sb/packer/scripts/03b-toolchain.sh"
SANDBOX_ROOT="$tmp/sb"
# The runner: sudo runs the command as this user, and /workspace is the clone.
sudo() { [ "$1" = -u ] && shift 2; "$@"; }; export -f sudo
vm_exec() { shift; [ "$1" = test ] && return 0; printf '%s\n' "$3" > "$tmp/pin.cmd"; bash -c "${3//\/workspace/$r}"; }
LOG_DIR="$tmp"
FXA_WORKTREE_BASE=main FXA_PIN_SHA="$S" FXA_PIN_BRANCH=agent-x FXA_PIN_UNTRUSTED=1 _gce_pin_runner_tree r1 "$tmp" > "$tmp/out" 2>&1; rc=$?
check "the pin checks out the sha and answers it" "0|$S" "$rc|$(git -C "$r" rev-parse HEAD)"
check "node_release gets the pinned tree's .nvmrc, not the image's" "node v26.13.1" "$(cat "$tmp/node.log" 2>/dev/null)"
FXA_WORKTREE_BASE=main FXA_PIN_SHA="$S" FXA_PIN_BRANCH=agent-x _gce_pin_runner_tree r1 "$tmp" > /dev/null 2>&1
check "with a build, the Node step comes before yarn install" "yes" \
  "$(awk '/node_release "\$v"/ {n=NR} /yarn install --immutable/ {y=NR} END {print (n && y > n) ? "yes" : "no"}' "$tmp/pin.cmd")"
rm -f "$r/.nvmrc" "$tmp/node.log"; g -C "$r" rm -q --cached .nvmrc; g -C "$r" commit -qm three; S="$(git -C "$r" rev-parse HEAD)"
FXA_WORKTREE_BASE=main FXA_PIN_SHA="$S" FXA_PIN_BRANCH=agent-y FXA_PIN_UNTRUSTED=1 _gce_pin_runner_tree r1 "$tmp" > /dev/null 2>&1; rc=$?
check "a tree with no .nvmrc pins and installs no Node" "0|none" "$rc|$(cat "$tmp/node.log" 2>/dev/null || echo none)"
exit "$fail"
