#!/bin/bash
# profiles/merino/boot.sh: the tools mozilla-services/merino-py needs (uv, moon, Rust), and its
# Python workspace installed from the lockfile. The team's image (image.sh) has the tools, the
# caches and rootless Docker already. The controller runs it once as root on the runner, detached, after the egress
# firewall. Each step is skipped when its result is there. Repo code runs only as agent.
# Log: /var/log/profile-boot.log. Done: /run/fxa-profile/ready, or failed.
set -uo pipefail
S=/home/agent/merino-py RH=/opt/rust/rustup CH=/opt/rust/cargo
R=/run/fxa-profile READY=/run/fxa-profile/ready FAIL=/run/fxa-profile/failed
install -d -m 755 -o root -g root "$R"; rm -f "$READY" "$FAIL"
step() { echo "$(date -u +%T) $*"; }
die() { step "FAILED: $*"; echo "$*" > "$FAIL"; chmod 644 "$FAIL"; exit 1; }
t0=$(date +%s)
[ -d "$S/.git" ] || die "no merino-py checkout at $S"

# The runner starts Redis and the Firestore emulator for the FxA stack; Merino's own services need ports 6379 and 9090.
systemctl stop redis-server firestore-emulator 2> /dev/null || true

step "packages"
pk="build-essential pkg-config libssl-dev xz-utils"
dpkg -s $pk > /dev/null 2>&1 || { apt-get update -q || apt-get update -q || true; DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade $pk; } > /dev/null || die "could not install the build packages"

# uv installs the Python that .python-version pins, so the runner's own python3 does not matter.
step "uv"
[ -x /usr/local/bin/uv ] || curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh > /dev/null 2>&1 \
  || die "could not install uv"

# The repo's .prototools pins moon; the GCE runners are arm64, Firecracker slots x86_64.
step "moon"
mv="$(sed -n 's/^moon *= *"\([0-9.]*\)".*/\1/p' "$S/.prototools" | head -1)"; [ -n "$mv" ] || die "no moon version in .prototools"
[ "$(/usr/local/bin/moon --version 2>/dev/null | awk '{print $NF}')" = "$mv" ] \
  || curl -fsSL "https://github.com/moonrepo/moon/releases/download/v$mv/moon_cli-$(uname -m)-unknown-linux-gnu.tar.xz" \
     | tar xJ -C /usr/local/bin --strip-components=1 --wildcards '*/moon' '*/moonx' || die "could not install moon $mv"
/usr/local/bin/moon --version > /dev/null 2>&1 || die "moon $mv does not run on $(uname -m)"

# uv sync compiles merino-ext (PyO3) with the toolchain that rust-toolchain.toml pins.
step "Rust"
want="$(sed -n 's/^channel *= *"\([0-9.]*\)".*/\1/p' "$S/rust-toolchain.toml" | head -1)"
ru() { RUSTUP_HOME=$RH CARGO_HOME=$CH "$CH/bin/rustup" "$@"; }
[ -x "$CH/bin/rustup" ] || curl -sSf https://sh.rustup.rs | RUSTUP_HOME=$RH CARGO_HOME=$CH sh -s -- -y -q --no-modify-path --profile minimal --default-toolchain none > /dev/null \
  || die "could not install rustup"
ru toolchain install "${want:-stable}" --profile minimal -c rustfmt -c clippy > /dev/null 2>&1 && ru default "${want:-stable}" > /dev/null 2>&1 \
  || die "could not install Rust ${want:-stable}"
chmod -R a+rX /opt/rust
step "rustc $(RUSTUP_HOME=$RH $CH/bin/rustc --version | cut -d' ' -f2)"

# Every agent shell finds the read-only toolchain, and keeps its own cargo registry.
grep -q '^# Merino: Rust' /etc/agent-env.sh 2>/dev/null || cat >> /etc/agent-env.sh <<ENV || die "could not write /etc/agent-env.sh"
# Merino: Rust for merino-ext (profiles/merino/boot.sh).
export RUSTUP_HOME=$RH CARGO_HOME=/home/agent/.cargo PATH=$CH/bin:\$PATH
ENV

# The base image points VIRTUAL_ENV at FxA's glean venv: uv warns, and mypy by hand then differs from the moon task.
grep -q '^# Merino: no FxA venv' /etc/agent-env.sh 2>/dev/null \
  || printf '# Merino: no FxA venv (profiles/merino/boot.sh).\nunset VIRTUAL_ENV\n' >> /etc/agent-env.sh || die "could not write /etc/agent-env.sh"

step "uv sync (Python from .python-version, and the merino-ext build; a few minutes)"
sudo -u agent -H bash -c "cd $S && source /etc/agent-env.sh && uv sync --frozen --all-groups --all-packages" < /dev/null > /var/log/merino-sync.log 2>&1 \
  || die "uv sync failed (see /var/log/merino-sync.log)"

echo "ready after $(( $(date +%s) - t0 ))s" > "$READY"; chmod 644 "$READY"
step "ready after $(( $(date +%s) - t0 ))s"
