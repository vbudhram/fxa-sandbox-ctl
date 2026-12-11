#!/bin/bash
# vm-gce.sh: the GCE implementation of the VM backend contract.
# One instance per run, no service account, no external IP, ssh through an IAP
# tunnel. VM_SSH_OPTS carries the ProxyCommand and vm_ip returns the instance
# name, so every `ssh -i key agent@$(vm_ip)` call site works unchanged.
# No shared filesystem: vm_put ships the run files, vm_pull_tree pulls the tree back.
[ -n "${_FXA_VM_GCE_LOADED:-}" ] && return 0
_FXA_VM_GCE_LOADED=1

if [ -z "${FXA_GCE_PROJECT:-}" ]; then
  echo "ERROR: FXA_VM_BACKEND=gce needs FXA_GCE_PROJECT." >&2
  return 1
fi
GCE_BOOT_TIMEOUT=300      # VM_BOOT_TIMEOUT is readonly and sized for Tart. Measured: 112 s to ssh.
GCE_CHECKOUT_TIMEOUT=600  # first-boot fetch over NAT plus lazy disk hydration; measured over 180 s

# The operator's ~/.ssh/google_compute_engine may carry a passphrase, which a
# non-interactive poll loop cannot answer. The backend uses its own key.
FXA_GCE_SSH_KEY="${FXA_GCE_SSH_KEY:-${HOME}/.ssh/fxa-sandbox-gce}"
[ -f "$FXA_GCE_SSH_KEY" ] || ssh-keygen -t ed25519 -f "$FXA_GCE_SSH_KEY" -N "" -q -C fxa-sandbox-gce

_gce() { gcloud --project "$FXA_GCE_PROJECT" --quiet --verbosity=error "$@"; }
# Each instance remembers the zone it landed in (stockouts move launches
# between zones), so every per-instance call reads that file, not the default.
# <instance> is the gce name (vm_name's output). With no zone file (a lost file, a runner another host launched), the instance is found by name, so a
# delete never asks the default zone and counts its "not found" as done while the VM bills elsewhere.
_vm_zone() {
  local f="${LOG_DIR}/${1#agent-}.zone" z
  cat "$f" 2>/dev/null && return 0
  z="$(_gce compute instances list --filter "name=$1" --format 'value(zone.basename())' 2>/dev/null | head -1 || true)"
  if [ -n "$z" ]; then printf '%s' "$z" > "$f" 2>/dev/null || true; printf '%s' "$z"; else printf '%s' "$FXA_GCE_ZONE"; fi
}
_gce_zones_csv() { printf '%s' "$FXA_GCE_ZONES" | tr ' ' ','; }
# _gce_zone instances <verb> <instance> [args]   |   _gce_zone ssh <instance> [args]
_gce_zone() {
  local sub="$1"; shift
  local inst; if [ "$sub" = "ssh" ]; then inst="$1"; else inst="$2"; fi
  _gce compute "$sub" "$@" --zone "$(_vm_zone "$inst")"
}
# gcloud compute ssh costs ~3 s a call. Only the boot probe needs it, to provision
# the host user and key; after that plain ssh through IAP takes ~1.5 s.
_gce_ssh() {
  local name="$1"; shift
  if [ -f "${LOG_DIR}/${name}.ssh-ok" ]; then
    local cmd=""; [ "${1:-}" = "--command" ] && cmd="$2"
    local err rc try; err="$(mktemp)"
    # An IAP tunnel often fails before login (no ssh banner). The command has
    # not run then, so a retry cannot run it twice. Any later failure is final.
    for try in 1 2 3; do
      rc=0
      # shellcheck disable=SC2086  # VM_SSH_OPTS is a list of flags, split on purpose
      ssh -i "$FXA_GCE_SSH_KEY" $VM_SSH_OPTS "${USER}@$(vm_name "$name")" "$cmd" 2>"$err" || rc=$?
      [ "$rc" = 255 ] && [ "$try" -lt 3 ] && grep -qE 'banner exchange|kex_exchange_identification|Connection closed by UNKNOWN' "$err" || break
      sleep $(( try * 3 ))
    done
    cat "$err" >&2; rm -f "$err"
    return "$rc"
  else
    local via=--tunnel-through-iap; [ "${FXA_GCE_SSH_DIRECT:-}" = 1 ] && via=--internal-ip
    # VM_SSH_OPTS's time limits: one hung IAP attempt held a boot wait for 2 h, not 300 s.
    local o lim=()
    for o in $(grep -oE '(ConnectTimeout|ServerAlive[A-Za-z]+)=[0-9]+' <<< "$VM_SSH_OPTS"); do lim+=("--ssh-flag=-o$o"); done
    _gce_zone ssh "$(vm_name "$name")" "$via" --ssh-key-file "$FXA_GCE_SSH_KEY" ${lim[@]+"${lim[@]}"} "$@"
  fi
}

# The call sites expand VM_SSH_OPTS unquoted, so an option with spaces cannot
# ride in it. The IAP ProxyCommand goes in a config file instead.
# FXA_GCE_SSH_DIRECT=1 on a host inside the VPC (the manager VM): runners by
# their private name, no IAP tunnel. Each mode keeps its own files, so a switch
# never reuses the other's entries.
_GCE_SSH_CONFIG="${LOG_DIR}/gce-ssh-config${FXA_GCE_SSH_DIRECT:+-direct}"
_GCE_SSH_HOSTS="${LOG_DIR}/gce-ssh-hosts${FXA_GCE_SSH_DIRECT:+-direct}"
mkdir -p "${LOG_DIR}" "${_GCE_SSH_HOSTS}"
# One file per host under gce-ssh-hosts/, pulled in by Include, so concurrent
# launches never rewrite a shared file (two did once, and a `cat` then copied its
# own output for 25 minutes). The wildcard is the default-zone fallback.
_gce_ssh_host_entry() {
  # Direct: the name resolves through the VM's DNS search domains.
  if [ "${FXA_GCE_SSH_DIRECT:-}" = 1 ]; then printf 'Host %s\n' "$1"; return; fi
  printf 'Host %s\n  ProxyCommand gcloud --project %s --verbosity=error compute start-iap-tunnel %%h 22 --listen-on-stdin --zone %s\n' \
    "$1" "$FXA_GCE_PROJECT" "$2"
}
if ! grep -q "^Include ${_GCE_SSH_HOSTS}/\*$" "$_GCE_SSH_CONFIG" 2>/dev/null; then
  # No ControlMaster: a master whose tunnel died queued every later ssh on its
  # socket for up to 53 min. One tunnel per call costs ~1.5 s.
  { printf 'Include %s/*\n' "$_GCE_SSH_HOSTS"; _gce_ssh_host_entry "${VM_PREFIX}-*" "$FXA_GCE_ZONE"; } > "$_GCE_SSH_CONFIG"
fi
VM_SSH_OPTS="${VM_SSH_OPTS} -F ${_GCE_SSH_CONFIG}"
# Direct only: one kept-open connection per runner and user, so a call costs
# about 16 ms instead of 440 (measured). Never through IAP (above). The path is
# the runner's name as given (%n), unique while it lives; vm_delete closes it.
if [ "${FXA_GCE_SSH_DIRECT:-}" = 1 ]; then
  mkdir -p "${HOME}/.ssh/cm" && chmod 700 "${HOME}/.ssh/cm"
  VM_SSH_OPTS="${VM_SSH_OPTS} -o ControlMaster=auto -o ControlPath=${HOME}/.ssh/cm/%r@%n -o ControlPersist=60"
fi

# ── Image management ───────────────────────────────────────────

# FXA_GCE_ZONES with the last zone that worked moved first: a stockout lasts hours.
_gce_zone_order() {
  local last zones="$FXA_GCE_ZONES"
  last="$(cat "${LOG_DIR}/last-good-zone" 2>/dev/null || true)"
  case " $zones " in *" $last "*) zones="$last $(printf '%s' "$zones" | tr ' ' '\n' | { grep -vx "$last" || true; } | tr '\n' ' ')" ;; esac
  printf '%s' "$zones"
}

vm_image_list()   { _gce compute images list --filter "family=${FXA_GCE_IMAGE}" --format 'value(name,creationTimestamp)'; }
vm_image_exists() { _gce compute images describe-from-family "$FXA_GCE_IMAGE" >/dev/null 2>&1; }
# vm_image_build [--android | --team <team>]   --android: the fxa-dev-android image (amd64, the
#   Android SDK, an emulator and a Fenix build), on an x86 build machine with a bigger disk.
#   --team: fxa-dev-<team>, the base image plus profiles/<team>/image.sh (packer/team.pkr.hcl).
vm_image_build() {
  local pkr=fxa-dev.pkr.hcl
  # The family is FXA_GCE_IMAGE, so a test build (fxa-dev-test) does not reach the live runners.
  local -a extra=(-var "vm_name=${FXA_GCE_IMAGE:-fxa-dev-base}") types=(c4a-highcpu-4 ${FXA_GCE_MACHINE_FALLBACK-t2a-standard-4})
  if [ "${1:-}" = --android ]; then
    extra=(-var "vm_name=${FXA_GCE_IMAGE_ANDROID}" -var source_image_family=ubuntu-2404-lts-amd64
           -var android=true -var "disk_size_gb=${FXA_GCE_DISK_GB_ANDROID}")
    types=("$FXA_GCE_MACHINE_TYPE_ANDROID" ${FXA_GCE_MACHINE_FALLBACK_ANDROID-})
  elif [ "${1:-}" = --team ]; then
    [[ "${2:-}" =~ ^[a-z][a-z0-9-]{1,30}$ ]] && [ -f "${SANDBOX_ROOT}/profiles/$2/image.sh" ] \
      || { echo "ERROR: image build --team needs a team with profiles/<team>/image.sh" >&2; return 1; }
    pkr=team.pkr.hcl extra=(-var "team=$2" -var "disk_size_gb=${FXA_GCE_DISK_GB:-50}")
  fi
  command -v packer &>/dev/null || { echo "ERROR: Packer not installed. Run: brew install hashicorp/tap/packer" >&2; return 1; }
  # Pipeline mode: the stricter rules, for the rare launch that cannot send its own guide.
  vm_guide_build pipeline > "${SANDBOX_ROOT}/packer/.vm-agent-guide.md" || return 1
  cd "${SANDBOX_ROOT}/packer"
  packer init "$pkr"
  # Only a stockout moves the build on: to the next zone, then to the runners' Arm
  # fallback type (c4a ran out in every us-central1 zone on 2026-10-03 and 10-08).
  local zone mt log; log="$(mktemp)"
  for mt in "${types[@]}"; do
    for zone in $(_gce_zone_order); do
      echo "Building in ${zone} on ${mt}..."
      # One statement, so errexit does not stop the stockout check below.
      local rc=0
      packer build -only 'googlecompute.*' -var "project=${FXA_GCE_PROJECT}" -var "zone=${zone}" \
        -var "machine_type=${mt}" -var "disk_type=$(_gce_disk_type "$mt")" ${extra[@]+"${extra[@]}"} "$pkr" 2>&1 | tee "$log" || rc=${PIPESTATUS[0]}
      [ "$rc" -eq 0 ] && { rm -f "$log"; return 0; }
      grep -q 'STOCKOUT\|does not have enough resources' "$log" || { rm -f "$log"; return 1; }
      echo "  ${zone} is stocked out for ${mt}; trying the next."
    done
  done
  rm -f "$log"
  echo "ERROR: every zone in FXA_GCE_ZONES is stocked out for every build machine type." >&2
  return 1
}

# ── VM lifecycle ───────────────────────────────────────────────

vm_exists() {
  local n z; n="$(vm_name "$1")"; z="${LOG_DIR}/${n#agent-}.zone"
  # No zone file: the by-name lookup already answers, so no describe follows it (launch asks twice).
  [ -f "$z" ] || { _vm_zone "$n" >/dev/null; [ -f "$z" ]; return; }
  _gce_zone instances describe "$n" >/dev/null 2>&1
}

# vm_clone <name>
#   Create the instance. It boots at once; vm_start is then a no-op. The run's
#   branch travels as instance metadata for the image's checkout unit.
#   FXA_GCE_IMAGE_FAMILY overrides the custom image, for smoke tests on stock Ubuntu.
vm_clone() {
  local name="$1"
  if vm_exists "$name"; then
    echo "ERROR: instance '$(vm_name "$name")' already exists. Stop it first or use a different name." >&2
    return 1
  fi
  local -a image_flags=(--image-family "$FXA_GCE_IMAGE")
  # --android sets FXA_GCE_NESTED: the emulator inside needs /dev/kvm.
  local -a nested=(); [ "${FXA_GCE_NESTED:-}" = 1 ] && nested=(--enable-nested-virtualization)
  # 0 means no run limit: the long-lived answer runner. Session and pipeline runners always get one.
  local -a run_limit=(--max-run-duration "${FXA_GCE_MAX_RUN_SECONDS}s" --instance-termination-action DELETE)
  [ "$FXA_GCE_MAX_RUN_SECONDS" = 0 ] && run_limit=()
  [ -n "${FXA_GCE_IMAGE_FAMILY:-}" ] && image_flags=(--image-family "$FXA_GCE_IMAGE_FAMILY" --image-project "${FXA_GCE_IMAGE_PROJECT:-ubuntu-os-cloud}")
  mkdir -p "${LOG_DIR}"
  # One zone holds about two of these; on a stockout move to the next zone in
  # the region and remember where the instance landed.
  # On a stockout everywhere, the next machine type: FXA_GCE_MACHINE_FALLBACK (Arm, so
  # the image fits), empty for none. c4a ran out in every us-central1 zone on 2026-10-03.
  local zone mt
  for mt in $FXA_GCE_MACHINE_TYPE ${FXA_GCE_MACHINE_FALLBACK-t2a-standard-4}; do
  for zone in $(_gce_zone_order); do
    echo "Creating GCE instance '$(vm_name "$name")' (${mt}, ${zone})..."
    # Only the host key logs in: a project-wide key reaches every VM, and the guest
    # agent gives each metadata key user passwordless sudo.
    if _gce compute instances create "$(vm_name "$name")" --zone "$zone" \
        --machine-type "$mt" \
        "${image_flags[@]}" \
        --boot-disk-type "$(_gce_disk_type "$mt")" --boot-disk-size "${FXA_GCE_DISK_GB:-50}GB" ${nested[@]+"${nested[@]}"} \
        --network "$FXA_GCE_NETWORK" --subnet "$FXA_GCE_NETWORK" --no-address \
        --tags fxa-runner \
        --no-service-account --no-scopes \
        ${run_limit[@]+"${run_limit[@]}"} \
        --metadata "fxa-branch=${FXA_GCE_BRANCH:-},fxa-base=${FXA_WORKTREE_BASE:-main},block-project-ssh-keys=TRUE,ssh-keys=${USER:-$(id -un)}:$(cat "${FXA_GCE_SSH_KEY}.pub")" \
        --labels "fxa-agent=${name},fxa-controller=$(hostname -s | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-' | cut -c1-63)" \
        > "${LOG_DIR}/${name}-vm.log" 2>&1; then
      [ "$mt" = "$FXA_GCE_MACHINE_TYPE" ] || echo "  Created as ${mt}: ${FXA_GCE_MACHINE_TYPE} is stocked out." >&2
      printf '%s' "$zone" > "${LOG_DIR}/${name}.zone"
      printf '%s' "$zone" > "${LOG_DIR}/last-good-zone"
      # The IAP ProxyCommand needs the zone too; a per-host entry wins over the wildcard.
      _gce_ssh_host_entry "$(vm_name "$name")" "$zone" > "${_GCE_SSH_HOSTS}/$(vm_name "$name")"
      # GCE deletes it at the run limit with no agent_stop: its tokens end 10 min after that.
      [ "$FXA_GCE_MAX_RUN_SECONDS" = 0 ] || ! declare -F run_tokens_deadline >/dev/null \
        || run_tokens_deadline "$name" "$(( $(date +%s) + FXA_GCE_MAX_RUN_SECONDS + 600 ))"
      return 0
    fi
    if grep -q 'ZONE_RESOURCE_POOL_EXHAUSTED' "${LOG_DIR}/${name}-vm.log"; then
      # Not an error yet: another zone or the fallback type usually works. all_zones_out below is one.
      echo "  ${zone} is stocked out for ${mt}; trying the next zone." >&2
      continue
    fi
    # A machine type not offered in a zone (t2a is not in us-central1-c) is a skip, not a failure.
    if grep -qiE "machineTypes/${mt}' was not found|machine type .*${mt}.* (is not|does not exist)|Invalid value for field 'resource.machineType'" "${LOG_DIR}/${name}-vm.log"; then
      continue
    fi
    # GCP's own transient faults ("Internal error. Please try again") are not ours.
    local transient='Internal error|try again|backendError|UNAVAILABLE|rateLimitExceeded|timed out|Connection reset'
    if grep -qiE "$transient" "${LOG_DIR}/${name}-vm.log"; then
      echo "  GCP failed to create it in ${zone} ($(grep -m1 -oiE "$transient" "${LOG_DIR}/${name}-vm.log")); trying the next zone." >&2
      _gce_capacity_error gce_transient "$name" "GCP failed to create a runner: $(grep -m1 -oiE "$transient" "${LOG_DIR}/${name}-vm.log")" "zone ${zone}"
      _gce compute instances delete "$(vm_name "$name")" --zone "$zone" --quiet >/dev/null 2>&1 || true
      sleep 5
      continue
    fi
    # Any other failure: the create may still have gone through server-side.
    _gce compute instances delete "$(vm_name "$name")" --zone "$zone" --quiet >/dev/null 2>&1 || true
    cat "${LOG_DIR}/${name}-vm.log" >&2; return 1
  done
  done
  local types="$FXA_GCE_MACHINE_TYPE"; [ -n "${FXA_GCE_MACHINE_FALLBACK-t2a-standard-4}" ] && types="$types and ${FXA_GCE_MACHINE_FALLBACK-t2a-standard-4}"
  echo "ERROR: every zone in FXA_GCE_ZONES (${FXA_GCE_ZONES}) is stocked out for ${types}." >&2
  _gce_capacity_error all_zones_out "$name" "every zone is stocked out for ${types}" "zones ${FXA_GCE_ZONES}"
  return 1
}

# _gce_disk_type <machine-type>   Hyperdisk for the families that take only it, else a balanced PD.
_gce_disk_type() { case "$1" in c4a-*|c4-*|c4d-*|n4-*|c3-*|c3d-*|x4-*) echo hyperdisk-balanced ;; *) echo pd-balanced ;; esac; }

# _gce_capacity_error <kind> <runner> <message> <detail>   Capacity failures go to the
# error log, so the dashboard counts them; a session runner's key is its name.
_gce_capacity_error() {
  declare -F errors_record >/dev/null || return 0
  local k=""; [[ "$2" =~ ^agent-[a-z0-9]{4,12}$ ]] && k="$2"
  errors_record vm "$1" "$k" "vm create" "$3" "$4"
}

# Machine shape is fixed by FXA_GCE_MACHINE_TYPE.
vm_configure() { :; }

# vm_start <name> <workspace_dir> <gitdir>
#   After a stop (agent_switch), start again. A fresh instance is already running.
vm_start() {
  local name="$1"
  vm_is_running "$name" && return 0
  _gce_zone instances start "$(vm_name "$name")" >/dev/null
}

vm_wait_ready() {
  local name="$1" timeout="${2:-$GCE_BOOT_TIMEOUT}" started
  started="$(date +%s)"
  echo "Waiting for ssh on '$(vm_name "$name")'..."
  while [ $(( $(date +%s) - started )) -lt "$timeout" ]; do
    if _gce_ssh "$name" --command true >/dev/null 2>&1; then
      echo "VM '$(vm_name "$name")' ready ($(( $(date +%s) - started ))s)"
      touch "${LOG_DIR}/${name}.ssh-ok"
      # The image's checkout unit must finish before anything touches /workspace.
      # A stock image (smoke tests) has no unit; is-enabled fails and we return.
      _gce_ssh "$name" --command 'systemctl is-enabled fxa-gce-checkout' >/dev/null 2>&1 || return 0
      echo "Waiting for fxa-gce-checkout..."
      local deadline=$(( $(date +%s) + GCE_CHECKOUT_TIMEOUT ))
      while [ "$(date +%s)" -lt "$deadline" ]; do
        _gce_ssh "$name" --command 'systemctl is-active fxa-gce-checkout' 2>/dev/null | grep -q '^active$' && return 0
        sleep 5
      done
      echo "ERROR: fxa-gce-checkout did not finish in ${GCE_CHECKOUT_TIMEOUT}s" >&2
      return 1
    fi
    sleep 5
  done
  echo "ERROR: no ssh on '$(vm_name "$name")' after ${timeout}s" >&2
  return 1
}

# vm_exec <name> <cmd...>
#   Same argv contract as `tart exec`: runs as root inside the instance.
vm_exec() {
  local name="$1"; shift
  if [ -n "${_VM_BATCH:-}" ]; then printf 'sudo %s\n' "$(printf '%q ' "$@")" >> "$_VM_BATCH"; return 0; fi
  _gce_ssh "$name" --command "sudo $(printf '%q ' "$@")"
}

# Each ssh through IAP costs about 1.5 s, and boot setup made about fourteen.
# Only calls whose output and status nobody reads belong in a batch.
vm_batch_start() { _VM_BATCH="$(mktemp)"; }
vm_batch_flush() {
  local name="$1" f="${_VM_BATCH:-}" rc=0
  _VM_BATCH=""
  [ -s "$f" ] && { _gce_ssh "$name" --command "bash -s" < "$f" >/dev/null 2>&1 || rc=$?; }
  rm -f "$f"
  # 255 is ssh failing to connect; anything else is a queued command's status,
  # which each caller used to ignore with || true.
  [ "$rc" -ne 255 ]
}

vm_exec_as_agent() {
  local name="$1"; shift
  _gce_ssh "$name" --command "sudo -u agent -i bash -c $(printf '%q' "$*")"
}

# vm_put <name> <local-tar> <remote-dir>
#   Build the tar gzipped, with COPYFILE_DISABLE=1 or macOS adds ._* AppleDouble files.
vm_put() {
  local name="$1" tar="$2" dir="$3"
  # Files must belong to the agent, or tee cannot open the transcript it writes.
  # Extract as the agent, so nothing needs a chown: a chown -R here walked the
  # whole clone, node_modules included, and cost most of a launch's shipping time.
  _gce_ssh "$name" --command "sudo -u agent mkdir -p '${dir}' && sudo -u agent tar -xzf - -C '${dir}'" < "$tar"
}

# vm_pull_tree <name> <remote-dir> <local-dir>
#   Everything not excluded here goes through worktree_filtered_status, like a Tart tree.
# One pass, retried after 3 s when the tunnel drops. The tree is read for a PR
# only after the handoff, when the agent has stopped writing; a convergence loop
# on a live tree cost three full pulls per poll.
vm_pull_tree() {
  local name="$1" remote="$2" local_dir="$3" i rc=1
  local key="${LOG_DIR}/ssh/${name}/id_ed25519"
  # CI and hook config stay on the runner unless the ticket asks for them (finish honours the same flag).
  local -a tooling=(--exclude .github --exclude .circleci --exclude .husky)
  # bash 3.2: "${tooling[@]}" on an empty array is unbound under set -u, hence the ${x[@]+...} form.
  [ "${FXA_ALLOW_TOOLING_EDITS:-}" = "1" ] && tooling=()
  [ "${FXA_ALLOW_CI_EDITS:-}" = "1" ] && [ "${FXA_ALLOW_TOOLING_EDITS:-}" != "1" ] && tooling=(--exclude .husky)
  for i in 1 2 3; do
    # --safe-links: a pulled symlink that points outside the tree is dropped, not committed.
    # shellcheck disable=SC2086  # VM_SSH_OPTS is a list of flags, split on purpose
    rsync -a --delete --safe-links --timeout=60 --exclude .git --exclude node_modules --exclude external/l10n \
      --exclude .nx --exclude dist --exclude coverage ${tooling[@]+"${tooling[@]}"} \
      -e "ssh -i ${key} ${VM_SSH_OPTS}" \
      "${VM_SSH_USER}@$(vm_ip "$name"):${remote%/}/" "${local_dir%/}/" 2>/dev/null && return 0
    rc=$?; sleep 3
  done
  return "$rc"
}

# ssh resolves the instance name through the ProxyCommand.
# vm_forward <name> <local_port> <remote_port>   A loopback-only port forward
# through IAP, in the foreground.
vm_forward() {
  # shellcheck disable=SC2086  # VM_SSH_OPTS is a list of flags
  exec ssh -i "$FXA_GCE_SSH_KEY" $VM_SSH_OPTS -N -o ExitOnForwardFailure=yes \
    -L "127.0.0.1:${2}:127.0.0.1:${3}" "${USER}@$(vm_name "$1")"
}

vm_ip() { vm_name "$1"; }

# One instance list answers every vm_is_running for 20 s. A snapshot asks this
# a dozen times, and each describe through gcloud costs about two seconds.
_GCE_RUNNING=""; _GCE_RUNNING_AT=0
_gce_list_running() {
  _gce compute instances list --zones "$(_gce_zones_csv)" --filter "name~^${VM_PREFIX}- AND status=RUNNING" --format 'value(name)' 2>/dev/null
}
vm_is_running() {
  local now out; now="$(date +%s)"
  if [ $(( now - _GCE_RUNNING_AT )) -ge 20 ]; then
    # A failed list is not "none running": that misread marked live sessions
    # stopped and skipped saving their work. Retry once, then answer "running".
    if out="$(_gce_list_running)" || { sleep 3; out="$(_gce_list_running)"; }; then
      _GCE_RUNNING="$(printf '%s' "$out" | tr '\n' ' ')"; _GCE_RUNNING_AT="$now"
    else
      echo "WARN: could not list the runners; treating $(vm_name "$1") as running." >&2
      return 0
    fi
  fi
  case " $_GCE_RUNNING " in *" $(vm_name "$1") "*) return 0 ;; *) return 1 ;; esac
}

vm_stop() {
  echo "Stopping instance '$(vm_name "$1")'..."
  _gce_zone instances stop "$(vm_name "$1")" >/dev/null 2>&1 || true
}

vm_delete() {
  local name="$1"
  echo "Deleting instance '$(vm_name "$name")'..."
  # A delete is safe to repeat, and "not found" means done. A failed one keeps
  # the zone file, so the retry the warning names finds the instance.
  local out try
  for try in 1 2 3; do
    if out="$(_gce_zone instances delete "$(vm_name "$name")" 2>&1)" || grep -qiE 'not found|notFound' <<< "$out"; then
      rm -f "${LOG_DIR}/${name}.pid" "${LOG_DIR}/${name}-vm.log" "${LOG_DIR}/${name}.zone" "${LOG_DIR}/${name}.ssh-ok"
      _gce_ssh_forget "$name"
      return 0
    fi
    [ "$try" -lt 3 ] && sleep $(( try * 5 ))
  done
  echo "WARN: delete failed for $(vm_name "$name"); it is still billing. Retry: fxa-sandbox-ctl --backend gce stop ${name}" >&2
}

# Drop the per-host ssh entry, or the file grows one block per run forever.
_gce_ssh_forget() {
  rm -f "${_GCE_SSH_HOSTS}/$(vm_name "$1")"
  # A later runner may reuse the name (a ticket's next run): close this one's connections.
  local cm
  for cm in "${HOME}/.ssh/cm/"*"@$(vm_name "$1")"; do
    [ -S "$cm" ] && ssh -o ControlPath="$cm" -O exit _ >/dev/null 2>&1; rm -f "$cm"
  done
}

# vm_gc: remove state files whose instance is gone. A leftover .meta makes
# freeslots and the dashboard treat the slot as owned. A .meta under 10 min old
# may belong to a clone still in flight, so it stays.
vm_gc() {
  local f name running; running="$(vm_list 2>/dev/null | cut -f1)"
  for f in "${LOG_DIR}"/*.meta; do
    [ -e "$f" ] || continue
    name="$(basename "$f" .meta)"
    printf '%s\n' "$running" | grep -qx "$(vm_name "$name")" && continue
    [ $(( $(date +%s) - $(_mtime "$f") )) -lt 600 ] && continue
    rm -f "$f" "${LOG_DIR}/${name}.zone" "${LOG_DIR}/${name}.ssh-ok"; _gce_ssh_forget "$name"
    echo "$name gc (no instance)"
  done
}

# name, status, and age in seconds. The age is what the dashboard flags.
# `instances list` takes --zones, not --zone, so it does not go through _gce_zone.
vm_list() {
  local n st ts
  _gce compute instances list --zones "$(_gce_zones_csv)" --filter "name~^${VM_PREFIX}-" \
       --format 'value(name,status,creationTimestamp)' 2>/dev/null \
  | while IFS=$'\t' read -r n st ts; do
      printf '%s\t%s\t%s\n' "$n" "$st" "$(( $(date +%s) - $(_epoch_of "$ts" 2>/dev/null || echo 0) ))"
    done || true
}

# A spike: Slack session runners as Firecracker slots when FXA_FC_HOST is set.
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/vm-firecracker.sh"
