#!/usr/bin/env bash
# Offline check for the on-demand Firecracker host: the cached probe, the wake, and the GCE fallbacks.
#   bash lib/vm-firecracker.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
export TMPDIR="$tmp"
here="$(cd "$(dirname "$0")" && pwd)"
_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
LOG_DIR="$tmp/logs"; mkdir -p "$LOG_DIR"
# The GCE backend, as stubs; the file renames them _gce_* and dispatches.
for f in vm_exists vm_clone vm_start vm_is_running vm_stop vm_delete vm_list; do eval "$f() { echo gce-$f; }"; done
FXA_FC_HOST=10.0.0.9; source "$here/vm-firecracker.sh"
probes="$tmp/probes"
timeout() { echo x >> "$probes"; return 124; }   # the host drops the probe
check "a dropped probe: down" "1" "$(_fc_up; echo $?)"
_fc_up
check "a second call within the minute does not probe" "1" "$(wc -l < "$probes" | tr -d ' ')"
touch -t 202001010000 "$tmp"/fxa-fc-down-*
_fc_up
check "after a minute it probes again" "2" "$(wc -l < "$probes" | tr -d ' ')"
timeout() { echo x >> "$probes"; return 0; }      # the host is back
rm -f "$tmp"/fxa-fc-down-*
check "a host that answers is up, and clears the miss" "0|0" "$(_fc_up; echo $?)|$(ls "$tmp" | grep -c fxa-fc-down)"

# A start GCE refuses says why, so the fallback to GCE is not a mystery.
_gce() { echo "ERROR: (gcloud.compute.instances.start) ZONE_RESOURCE_POOL_EXHAUSTED" >&2; return 1; }
check "a refused start names the reason" "1" "$(_fc_wake 2>&1 >/dev/null | grep -c 'did not start (ERROR: (gcloud.compute.instances.start) ZONE_RESOURCE_POOL_EXHAUSTED)')"

# A session runner: up → a slot; down → wake, then a slot; no wake or no slot → GCE.
_fc_vm_clone() { echo fc-clone; }
_fc_up() { [ "$UP" = 1 ]; }; _fc_wake() { echo wake; [ "$WAKE" = 1 ]; }
check "host up: a slot" "fc-clone" "$(UP=1 vm_clone agent-a1 2>/dev/null)"
check "host down: wake, then a slot" "wake|fc-clone" "$(UP=0 WAKE=1 vm_clone agent-a1 2>/dev/null | paste -sd'|' -)"
check "host will not start: GCE" "wake|gce-vm_clone" "$(UP=0 WAKE=0 vm_clone agent-a1 2>/dev/null | paste -sd'|' -)"
_fc_vm_clone() { return 1; }
check "every slot taken: GCE" "gce-vm_clone" "$(UP=1 vm_clone agent-a1 2>/dev/null)"
check "a pipeline runner never wakes the host" "gce-vm_clone" "$(UP=0 WAKE=1 vm_clone fxa-auto-3 2>/dev/null)"
_fc_vm_clone() { echo fc-clone; }
check "an Android session never takes a slot, even with the host up" "gce-vm_clone" "$(FXA_GCE_NESTED=1 UP=1 vm_clone agent-a3 2>/dev/null)"
check "a team with its own image never takes a slot" "gce-vm_clone" "$(FXA_TEAM_IMAGE=1 UP=1 vm_clone agent-a4 2>/dev/null)"
check "a team with no FxA stack never takes a slot" "gce-vm_clone" "$(PIPE_NO_STACK=1 UP=1 vm_clone agent-a5 2>/dev/null)"
_fc_vm_clone() { return 1; }
touch "$LOG_DIR/agent-a2.zone"
check "a runner already on GCE stays there" "gce-vm_clone" "$(UP=1 vm_clone agent-a2 2>/dev/null)"

# A stop when the host has stopped itself: its slots are gone, so the stop succeeds.
vm_name() { echo "$1"; }; _gce_ssh_forget() { :; }; _gce() { echo TERMINATED; }
_fc() { echo "fc $*" >> "$tmp/fc-calls"; return 1; }
check "host down: the stop succeeds and asks the host nothing" "0|0" \
  "$(UP=0; (set -e; vm_stop agent-a1 >/dev/null); echo "$?|$( [ -f "$tmp/fc-calls" ] && wc -l < "$tmp/fc-calls" | tr -d ' ' || echo 0)")"
_fc() { case "$1" in list) printf '3\tagent-a1\tx\ty\n' ;; *) echo "fc $*" >> "$tmp/fc-calls" ;; esac; }
check "host up: the slot is stopped" "fc stop 3" "$(UP=1 vm_stop agent-a1 >/dev/null; cat "$tmp/fc-calls")"
# A slot that cannot be stopped is an error, not a quiet skip: it keeps the host up.
_fc() { case "$1" in list) printf '3\tagent-a1\tx\ty\n' ;; *) return 1 ;; esac; }
check "the host refuses the stop: the stop fails" "1" "$(UP=1 vm_stop agent-a1 >/dev/null 2>&1; echo $?)"
_fc() { return 1; }
check "the host answers but cannot list: the stop fails" "1" "$(UP=1 vm_stop agent-a1 >/dev/null 2>&1; echo $?)"
_gce() { echo RUNNING; }
check "the probe misses but GCE says the host runs: the stop fails" "1" "$(UP=0 vm_stop agent-a1 >/dev/null 2>&1; echo $?)"
_gce() { return 1; }
check "the probe misses and GCE cannot say: the stop fails" "1" "$(UP=0 vm_stop agent-a1 >/dev/null 2>&1; echo $?)"
# fc install sends the repo's refresh and toolchain scripts, each to its path on the host.
SANDBOX_ROOT="$(cd "$here/.." && pwd)"; sent="$tmp/sent"; : > "$sent"
_fc_ssh() { printf '%s %s\n' "$(grep -o '/usr/local/[a-z/.0-9-]*' <<< "$1" | head -1)" "$(cksum | cut -d' ' -f1)" >> "$sent"; }
fc_install
check "fc install sends the five scripts to their paths" \
  "/usr/local/sbin/fc-refresh $(cksum < "$SANDBOX_ROOT/infra/firecracker/refresh.sh" | cut -d' ' -f1)|/usr/local/share/fxa/03b-toolchain.sh $(cksum < "$SANDBOX_ROOT/packer/scripts/03b-toolchain.sh" | cut -d' ' -f1)|/usr/local/share/fxa/09-fxa-services.sh $(cksum < "$SANDBOX_ROOT/packer/scripts/09-fxa-services.sh" | cut -d' ' -f1)|/usr/local/share/fxa/15-firefox.sh $(cksum < "$SANDBOX_ROOT/packer/scripts/15-firefox.sh" | cut -d' ' -f1)|/usr/local/share/fxa/16-fxa-strapi.sh $(cksum < "$SANDBOX_ROOT/packer/scripts/16-fxa-strapi.sh" | cut -d' ' -f1)" \
  "$(paste -sd'|' "$sent")"
# refresh.sh puts the repo's fxa-start on the guest: the text 09-fxa-services.sh writes, with the auth server's oauth/token fix.
out="$( fc=fc; fc() { cat > "$tmp/fxa-start.sent"; }
  eval "$(grep -E '^fxa_start=|^\[ -n "\$fxa_start" \]|^"\$fc" ssh 0 .*fxa-start' "$SANDBOX_ROOT/infra/firecracker/refresh.sh" | sed "s#/usr/local/share/fxa/09-fxa-services.sh#$SANDBOX_ROOT/packer/scripts/09-fxa-services.sh#g")"; echo "rc=$?" )"
check "refresh installs the repo's fxa-start on the guest" "rc=0|yes|yes|yes" \
  "${out}|$(head -1 "$tmp/fxa-start.sent" | grep -q '^#!/bin/bash' && echo yes)|$(grep -q 'JWT_ACCESS_TOKENS_ENABLED: "false"' "$tmp/fxa-start.sent" && echo yes)|$(grep -qx 'FXASTART' "$tmp/fxa-start.sent" || echo yes)"
# fc status with the host off shows the last read, which the alerts also use.
SESSION_DIR="$tmp/s"; mkdir -p "$SESSION_DIR"; printf 'refresh=success\n' > "$SESSION_DIR/.fc-status"
_fc_up() { return 1; }
check "fc status with the host off shows the last read" "1" "$(cmd_fc status | grep -c '^refresh=success')"
# fc status keeps only well-formed key=value lines from the host: the alerts read this file.
_fc_ssh() { printf 'snapshot=20261011-1700\nclaude=2.1.296\nclaude made=a[$(id)]\nmade=a[$(id)]\nmade=1791738213\nrefresh=success\nok_at=1791738300\n'; }
fc_status >/dev/null
check "fc status drops lines that are not plain key=value" "snapshot=20261011-1700|claude=2.1.296|made=1791738213|refresh=success|ok_at=1791738300" \
  "$(grep -v '^read=' "$SESSION_DIR/.fc-status" | paste -sd'|' -)"
# A host on an older refresh.sh has no status file: fc status reads systemd's Result instead.
mkdir -p "$tmp/bin"; printf '#!/bin/sh\necho exit-code\n' > "$tmp/bin/systemctl"; chmod +x "$tmp/bin/systemctl"
_fc_ssh() { PATH="$tmp/bin:$PATH" bash -c "$1" 2>/dev/null; }
check "with no status file, fc status reads systemd's result" "refresh=exit-code" "$(fc_status | grep '^refresh=')"
# refresh.sh removes the clone's untracked files that git does not ignore, and keeps ignored and tracked ones.
g="$tmp/clone"; mkdir -p "$g/app/styles" && git -C "$g" init -q && echo node_modules > "$g/.gitignore" && echo t > "$g/kept.txt"
git -C "$g" add . && git -C "$g" -c user.email=t@example.com -c user.name=t commit -qm init
mkdir -p "$g/node_modules" && echo x > "$g/node_modules/dep.js" && echo y > "$g/app/styles/main.css"
out="$(cd "$g" && bash -c "$(grep -F 'git ls-files -o --exclude-standard |' "$SANDBOX_ROOT/infra/firecracker/refresh.sh")")"
check "refresh removes a stale untracked build file and says so" "removed untracked: app/styles/main.css|no|yes|yes" \
  "${out}|$([ -e "$g/app/styles/main.css" ] && echo yes || echo no)|$([ -e "$g/node_modules/dep.js" ] && echo yes || echo no)|$([ -e "$g/kept.txt" ] && echo yes || echo no)"
# refresh.sh's traps: a refresh stopped by a signal records a failure, not success.
{ echo 'outcome() { echo "$1" > "$OUT"; }'; grep -E "^trap 'outcome|^trap 'exit 143' TERM" "$SANDBOX_ROOT/infra/firecracker/refresh.sh"; echo 'sleep 5'; } > "$tmp/trap.sh"
set -m; OUT="$tmp/outcome" bash "$tmp/trap.sh" & tp=$!; set +m; sleep 1; kill -TERM -- "-$tp" 2>/dev/null || kill -TERM "$tp"; wait "$tp" 2>/dev/null
check "a refresh stopped by SIGTERM records a failure" "143" "$(cat "$tmp/outcome" 2>/dev/null)"
# fc log takes only a number of lines, before anything reaches the host; an empty journal is not an error.
_fc_up() { return 0; }; sent="$tmp/fclog"; : > "$sent"
_fc_ssh() { echo "$1" >> "$sent"; }
check "fc log refuses a line count that is not a number, and sends nothing" "1|0" "$(cmd_fc log '1; id' >/dev/null 2>&1; echo $?)|$(wc -l < "$sent" | tr -d ' ')"
check "fc log with an empty journal succeeds" "0" "$(cmd_fc log 20 >/dev/null 2>&1; echo $?)"
# fc status ends with the hours since the last good refresh.
_fc_ssh() { printf 'snapshot=s\nmade=%s\nok_at=%s\nrefresh=success\n' "$(( $(date +%s) - 90000 ))" "$(( $(date +%s) - 7200 ))"; }
check "fc status prints the hours since the last good refresh" "age=2h" "$(cmd_fc status | tail -1)"
# The guest's agent-init wait gives up when a unit failed, in refresh and in make-snapshot.
for f in refresh.sh make-snapshot.sh; do
  echo 1000 > "$tmp/clock"
  out="$( date() { n=$(cat "$tmp/clock"); echo $((n + 100)) > "$tmp/clock"; echo "$n"; }; sleep() { :; }
    fc=fc; fc() { printf 'failed\nactive\n'; }; g() { fc ssh 0 "$@"; }
    eval "$(grep '^w0=' "$SANDBOX_ROOT/infra/firecracker/$f")" 2>&1; echo "rc=$?" )"
  check "$f: a failed agent-init gives up and says which unit" "yes|yes" \
    "$(grep -q 'not done after 300s: failed active' <<< "$out" && echo yes)|$(grep -q 'rc=' <<< "$out" || echo yes)"
done
# refresh.sh skips only when fxa main, both pins and the toolchain script are all unchanged.
skip="$(grep '^\[ "\$new" = "\$cur" \]' "$SANDBOX_ROOT/infra/firecracker/refresh.sh")"
skips() { ( new=a cur=a cur_cc=1 CLAUDE_CODE_VERSION=1 cur_cx=2 CODEX_VERSION=2 ts=t cur_ts="$1"; eval "$skip"; echo build ) 2>/dev/null | tail -1; }
check "a changed toolchain script makes a new snapshot; an unchanged one skips" "build|snapshot is at main (a)" "$(skips old)|$(skips t)"
# The snapshot hash covers every file fc_install puts on the host, refresh.sh itself too.
ts_line="$(grep '^ts=' "$SANDBOX_ROOT/infra/firecracker/refresh.sh")"
missing=""; for d in $(declare -f fc_install | grep -o '/usr/local/[^ ;"]*' | sort -u); do
  case "$ts_line" in *"$d"*) ;; *) [[ "$d" == /usr/local/share/fxa/*.sh && "$ts_line" == *'/usr/local/share/fxa/*.sh'* ]] || missing+="$d "; esac
done
check "the snapshot hash covers every file fc_install installs" "" "$missing"
# refresh.sh keeps only plain versions from the guest's output, which it does not trust.
tc="$(printf '%s\n' 'claude 2.1.5' 'claude 1.0 $(touch x)' 'codex 0.9.1; rm -rf /' 'codex 0.20.0')"
eval "$(grep '^cc="$(sed' "$SANDBOX_ROOT/infra/firecracker/refresh.sh")"
check "refresh keeps only plain claude and codex versions" "2.1.5|0.20.0" "$cc|$cx"
# A stopped host wakes for a refresh only when main changed yarn.lock, and once for each main.
g="$tmp/g"; git init -q "$g"; git -C "$g" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m a
echo a > "$g/yarn.lock"; git -C "$g" add yarn.lock; git -C "$g" -c user.name=t -c user.email=t@example.com commit -q -m b
snap="$(git -C "$g" rev-parse HEAD)"; git -C "$g" update-ref refs/remotes/origin/main "$snap"
SESSION_DIR="$tmp/sd"; mkdir -p "$SESSION_DIR"; echo "commit=$snap" > "$SESSION_DIR/.fc-status"
worktree_repo_root() { echo "$g"; }; _retry() { :; }; _fc_up() { return 1; }; cmd_fc() { echo "refresh $1"; }
echo b > "$g/README"; git -C "$g" add README; git -C "$g" -c user.name=t -c user.email=t@example.com commit -q -m c
git -C "$g" update-ref refs/remotes/origin/main HEAD
check "main moved, yarn.lock did not: no wake" "" "$(fc_refresh_maybe)"
echo c > "$g/yarn.lock"; git -C "$g" -c user.name=t -c user.email=t@example.com commit -qam d
git -C "$g" update-ref refs/remotes/origin/main HEAD
check "yarn.lock changed: wake and refresh" "refresh refresh" "$(fc_refresh_maybe)"
check "the same main does not wake again" "" "$(fc_refresh_maybe)"
_fc_up() { return 0; }; rm -f "$SESSION_DIR/.fc-refresh-main"
check "a running host is left to its own timer" "" "$(fc_refresh_maybe)"

# A snapshot rebuild on the host: the restore waits for it, and gives up past the limit.
sleep() { :; }; states="$tmp/states"
_fc_ssh() { local s; s="$(head -1 "$states")"; sed -i.b 1d "$states"; echo "${s:-inactive}"; }
printf 'activating\nactivating\n' > "$states"
check "a rebuild that ends: wait once, then go on" "1|0" "$(_fc_refresh_wait > "$tmp/w"; rc=$?; echo "$(grep -c rebuilding "$tmp/w")|$rc")"
check "no rebuild: no wait" "0" "$(_fc_refresh_wait; echo $?)"
yes activating | head -200 > "$states"
check "a rebuild past the limit: give up" "1" "$(FXA_FC_REFRESH_WAIT=0 _fc_refresh_wait >/dev/null 2>&1; echo $?)"
_fc_ssh() { return 255; }
check "the probe fails: no wait" "0" "$(_fc_refresh_wait; echo $?)"
[ "$fail" = 0 ] && echo "all checks pass"; exit "$fail"
