#!/bin/bash
# vm-firecracker.sh: with FXA_FC_HOST set, runners whose name matches FXA_FC_NAMES
# (default: Slack sessions) are Firecracker slots on that host (infra/firecracker/fc),
# restored from a snapshot with the FxA stack running. Other runners stay GCE
# instances. Sourced by vm-gce.sh: ssh, put and pull are the GCE ones, pointed at
# the slot's routed address by a per-host ssh entry.
# The host runs on demand: a session's runner starts it when it is stopped
# (FXA_FC_INSTANCE in FXA_FC_ZONE), and the host powers itself off after 30 idle
# minutes (infra/firecracker/idle-stop.sh). When it cannot start, the runner is GCE.
[ -n "${FXA_FC_HOST:-}" ] || return 0
[ -n "${_FXA_VM_FC_LOADED:-}" ] && return 0
_FXA_VM_FC_LOADED=1
FXA_FC_INSTANCE="${FXA_FC_INSTANCE:-fxa-fc-spike}"
FXA_FC_ZONE="${FXA_FC_ZONE:-us-central1-a}"

_fc_ssh() {
  # shellcheck disable=SC2029  # the arguments are ours, expanded on purpose
  ssh -i "$FXA_GCE_SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o ConnectTimeout=20 "${USER}@${FXA_FC_HOST}" "$@"
}
_fc_raw() { _fc_ssh "sudo /usr/local/sbin/fc $*"; }
# A stopped host has no slots: say so at once, not after a 20 s ssh timeout.
_fc() { _fc_up && _fc_raw "$@"; }

# _fc_up   The host answers ssh. A stopped host drops the probe, so every call would
# wait the full 3 s: a miss is remembered for a minute.
_fc_up() {
  local down="${TMPDIR:-/tmp}/fxa-fc-down-${USER:-u}-${FXA_FC_HOST}"
  [ -f "$down" ] && [ $(( $(date +%s) - $(_mtime "$down") )) -lt 60 ] && return 1
  timeout 3 bash -c ": </dev/tcp/${FXA_FC_HOST}/22" 2>/dev/null && { rm -f "$down"; return 0; }
  touch "$down"; return 1
}

# _fc_wake   Start the stopped host and wait until fc answers: about 35 s measured.
# Any controller may start it; starting a running one changes nothing.
_fc_wake() {
  local end=$(( $(date +%s) + ${FXA_FC_WAKE_SECONDS:-150} ))
  echo "Starting the runner host..."
  local err
  err="$(_gce compute instances start "$FXA_FC_INSTANCE" --zone "$FXA_FC_ZONE" --quiet 2>&1 >/dev/null)" \
    || { echo "  The runner host did not start ($(printf '%s' "$err" | grep -v '^ *$' | tail -1)); using GCE." >&2; return 1; }
  while [ "$(date +%s)" -lt "$end" ]; do
    timeout 3 bash -c ": </dev/tcp/${FXA_FC_HOST}/22" 2>/dev/null && _fc_raw list >/dev/null 2>&1 \
      && { rm -f "${TMPDIR:-/tmp}/fxa-fc-down-${USER:-u}-${FXA_FC_HOST}"; return 0; }
    sleep 3
  done
  echo "  The runner host did not answer in ${FXA_FC_WAKE_SECONDS:-150}s; using GCE." >&2; return 1
}
# A runner created on GCE (it has a zone file) stays GCE, whatever its name: a
# session started before the spike was turned on must be deleted as an instance.
_fc_owns() {
  [ -f "${LOG_DIR}/$1.zone" ] && return 1
  # An Android run needs KVM inside the runner, which a Firecracker guest does not have.
  [ "${FXA_GCE_NESTED:-}" = 1 ] && return 1
  # A team with its own image: the slots are snapshots of the base image.
  [ "${FXA_TEAM_IMAGE:-}" = 1 ] && return 1
  # A team with no FxA stack: a slot has the FxA stack up, on ports the team's own services need.
  [ "${PIPE_NO_STACK:-}" = 1 ] && return 1
  case "$1" in ${FXA_FC_NAMES:-agent-*}) return 0 ;; *) return 1 ;; esac
}
_fc_slot_of() { _fc list | awk -F'\t' -v n="$(vm_name "$1")" '$2 == n { print $1 }'; }

# Keep the GCE versions under _gce_ names and dispatch on the runner name.
for _f in vm_exists vm_clone vm_start vm_is_running vm_stop vm_delete vm_list; do
  eval "$(declare -f "$_f" | sed "1s/^$_f /_gce_$_f /")"
  eval "$_f() { if _fc_owns \"\${1:-}\"; then _fc_$_f \"\$@\"; else _gce_$_f \"\$@\"; fi; }"
done
unset _f
# A new runner wakes a stopped host. One it cannot wake, or that finds every slot
# taken, is a GCE runner (its zone file keeps it GCE from then on).
vm_clone() {
  if _fc_owns "${1:-}" && { _fc_up || _fc_wake; }; then
    _fc_vm_clone "$@" && return 0
    echo "  No free slot on the runner host; using GCE." >&2
  fi
  _gce_vm_clone "$@"
}

_fc_vm_exists() { [ -n "$(_fc_slot_of "$1")" ]; }
_fc_vm_is_running() { _fc_vm_exists "$1"; }
# _fc_refresh_wait   A snapshot rebuild (the oneshot fc-refresh, "activating" while it runs) on the host: wait for it
# to end, so a restore never meets a half-built snapshot. Exit 1 when it runs past FXA_FC_REFRESH_WAIT seconds
# (default 15 min). A failed probe boots as before.
_fc_refresh_wait() {
  local end=$(( $(date +%s) + ${FXA_FC_REFRESH_WAIT:-900} )) said=""
  while [ "$(_fc_ssh 'systemctl is-active fc-refresh' 2>/dev/null)" = activating ]; do
    [ -n "$said" ] || { echo "  The runner host is rebuilding its snapshot; waiting for it to finish..."; said=1; }
    [ "$(date +%s)" -lt "$end" ] || { echo "  The snapshot rebuild ran past ${FXA_FC_REFRESH_WAIT:-900}s." >&2; return 1; }
    sleep 15
  done
}
_fc_vm_clone() {
  local name="$1" out t0; t0="$(date +%s)"
  _fc_refresh_wait || return 1
  echo "Restoring '$(vm_name "$name")' from the Firecracker snapshot on ${FXA_FC_HOST}..."
  out="$(_fc claim "$(vm_name "$name")")" || return 1
  printf 'Host %s\n  HostName %s\n' "$(vm_name "$name")" "${out#* }" > "${_GCE_SSH_HOSTS}/$(vm_name "$name")"
  # The slot answers ssh already; no gcloud first login.
  touch "${LOG_DIR}/${name}.ssh-ok"
  echo "  slot ${out%% *} at ${out#* } ($(( $(date +%s) - t0 ))s)"
}
# A slot has no stopped state: a stop drops it, and a start restores a new one.
_fc_vm_start() { _fc_vm_is_running "$1" || _fc_vm_clone "$1"; }
_fc_vm_stop() { _fc_vm_delete "$1"; }
_fc_vm_delete() {
  local name="$1" n="" list rc=0
  # A stopped host has no slots, so there is nothing to stop. Any other miss is an
  # error: a slot left behind keeps the host up (fc-idle-stop sees it in use).
  if _fc_up; then
    if list="$(_fc list)"; then
      n="$(printf '%s\n' "$list" | awk -F'\t' -v n="$(vm_name "$name")" '$2 == n { print $1 }')"
      [ -z "$n" ] || { echo "Stopping slot ${n} ($(vm_name "$name"))..."; _fc stop "$n" >/dev/null; } \
        || { echo "ERROR: could not stop slot ${n} on ${FXA_FC_HOST}" >&2; rc=1; }
    else echo "ERROR: could not list the slots on ${FXA_FC_HOST}" >&2; rc=1; fi
  else
    # Only a host GCE says is stopped has no slots: an error or RUNNING may leave one.
    local st; st="$(_gce compute instances describe "$FXA_FC_INSTANCE" --zone "$FXA_FC_ZONE" --format 'value(status)' 2>/dev/null)" || st=unknown
    case "$st" in TERMINATED|STOPPING|STOPPED|SUSPENDED) ;;
      *) echo "ERROR: the runner host ${FXA_FC_HOST} did not answer and GCE says '${st:-unknown}'; slot $(vm_name "$name") may be left" >&2; rc=1 ;;
    esac
  fi
  rm -f "${LOG_DIR}/${name}.ssh-ok"; _gce_ssh_forget "$name"
  return "$rc"
}
# The GCE list plus the slots, in the same name, status, age form; a slot row
# adds a fourth column, firecracker.
vm_list() {
  _gce_vm_list
  _fc list 2>/dev/null | awk -F'\t' '{ printf "%s\tRUNNING\t%s\tfirecracker\n", $2, $4 }' || true
}

# The snapshot refresh (infra/firecracker/refresh.sh) runs on the host from copies:
# fc_install puts the repo's versions there, so the host cannot drift from main.
fc_install() {
  local src dest
  for src in infra/firecracker/refresh.sh:/usr/local/sbin/fc-refresh packer/scripts/03b-toolchain.sh:/usr/local/share/fxa/03b-toolchain.sh \
             packer/scripts/09-fxa-services.sh:/usr/local/share/fxa/09-fxa-services.sh packer/scripts/15-firefox.sh:/usr/local/share/fxa/15-firefox.sh \
             packer/scripts/16-fxa-strapi.sh:/usr/local/share/fxa/16-fxa-strapi.sh; do
    dest="${src#*:}"; src="${SANDBOX_ROOT}/${src%%:*}"
    _fc_ssh "t=\$(mktemp) && cat > \$t && { sudo cmp -s \$t ${dest} || { sudo install -D -m 755 \$t ${dest} && echo 'installed ${dest}'; }; }; rc=\$?; rm -f \$t; exit \$rc" < "$src" || return 1
  done
}

# fc_status   The newest snapshot and the last refresh, as key=value lines. Each read
# is kept in SESSION_DIR/.fc-status, so the hourly alerts see it while the host is off.
fc_status() {
  local out
  out="$(_fc_ssh 'l=$(readlink -f /fc/snap/latest); echo "snapshot=${l##*/}"; echo "commit=$(cat "$l/commit")"
    echo "claude=$(cat "$l/claude-code" 2>/dev/null)"; echo "codex=$(cat "$l/codex" 2>/dev/null)"; echo "made=$(stat -c %Y "$l/commit")"
    # A host still on an older refresh.sh writes no status file: read systemd until then.
    if [ -f /fc/run/refresh.status ]; then echo "refresh=$(sed -n "s/^result=//p" /fc/run/refresh.status)"; echo "refresh_at=$(sed -n "s/^at=//p" /fc/run/refresh.status)"
    else echo "refresh=$(systemctl show fc-refresh -p Result --value)"; echo "refresh_at="; fi
    echo "ok_at=$(stat -c %Y /fc/run/refresh.ok 2>/dev/null)"')" || return 1
  # The alerts read this file: keep only plain key=value lines from the host.
  out="$(grep -E '^(snapshot|commit|claude|codex|made|refresh|refresh_at|ok_at)=[A-Za-z0-9 :._-]*$' <<< "$out" || true)"
  printf '%s\nread=%s\n' "$out" "$(date +%s)" > "${SESSION_DIR}/.fc-status"
  printf '%s\n' "$out"
}

# fc_refresh_maybe   Wake the stopped host for a refresh when main changed yarn.lock after the
# snapshot: else the first session after a quiet spell installs for 40 s or more. Once for each main.
fc_refresh_maybe() {
  _fc_up && return 0  # a running host refreshes on its own timer
  local snap root main mark="${SESSION_DIR}/.fc-refresh-main"
  snap="$(sed -n 's/^commit=\([0-9a-f]\{40\}\)$/\1/p' "${SESSION_DIR}/.fc-status" 2>/dev/null | head -1)"
  [ -n "$snap" ] || return 0
  root="$(worktree_repo_root 2>/dev/null)" || return 0
  _retry git -C "$root" fetch --quiet origin main >/dev/null 2>&1 || return 0
  main="$(git -C "$root" rev-parse origin/main 2>/dev/null)" || return 0
  [ "$(cat "$mark" 2>/dev/null)" != "$main" ] || return 0
  git -C "$root" diff --quiet "$snap" "$main" -- yarn.lock 2>/dev/null && return 0
  echo "$main" > "$mark"
  cmd_fc refresh
}

cmd_fc() {
  case "${1:-status}" in
    status)
      if _fc_up; then fc_status
      elif [ -f "${SESSION_DIR}/.fc-status" ]; then echo "# the runner host is stopped; last read:"; cat "${SESSION_DIR}/.fc-status"
      else echo "the runner host is stopped, and no status was read yet"; return 0; fi
      # The hours since the last good refresh, or since the snapshot was made: what snapshot_age counts.
      local t; t="$(sed -n 's/^ok_at=\([0-9][0-9]*\)$/\1/p' "${SESSION_DIR}/.fc-status" | head -1)"
      [ -n "$t" ] || t="$(sed -n 's/^made=\([0-9][0-9]*\)$/\1/p' "${SESSION_DIR}/.fc-status" | head -1)"
      [ -z "$t" ] || echo "age=$(( ($(date +%s) - t) / 3600 ))h" ;;
    log) [[ "${2:-80}" =~ ^[0-9]+$ ]] || { echo "Usage: fxa-sandbox-ctl fc log [lines]" >&2; return 1; }
      _fc_up || { echo "the runner host is stopped; fxa-sandbox-ctl fc refresh starts it" >&2; return 1; }
      _fc_ssh "sudo journalctl -u fc-refresh --no-pager -o cat -n ${2:-80}" | grep -vE '^ *[0-9]+:[0-9.]+ W ' || true ;;
    install) if _fc_up; then fc_install; else echo "the runner host is stopped; the refresh scripts install on the next fc refresh"; fi ;;
    refresh) { _fc_up || _fc_wake; } && fc_install && _fc_ssh 'sudo systemctl start --no-block fc-refresh' \
      && echo "refresh started; fxa-sandbox-ctl fc log follows it" ;;
    *) echo "Usage: fxa-sandbox-ctl fc status | log [lines] | install | refresh" >&2; return 1 ;;
  esac
}
