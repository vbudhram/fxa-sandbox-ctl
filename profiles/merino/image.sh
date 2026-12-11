#!/bin/bash
# profiles/merino/image.sh: what the fxa-dev-merino image adds to fxa-dev-base, so that merino-py's
# local services and integration tests run on a runner: rootless Docker for the agent user, the
# service images, and the tools and caches that boot.sh would otherwise fetch at each boot.
# Rootless on purpose: the daemon and the containers run as agent, so the egress firewall (by
# user) covers them, and the Docker socket is not root. Packer runs this once as root
# (packer/team.pkr.hcl), with boot.sh beside it. A failed self-test fails the build.
set -euo pipefail
D="$(cd "$(dirname "$0")" && pwd)" S=/home/agent/merino-py U="$(id -u agent)"
step() { echo "== $(date -u +%T) $*"; }
as_agent() { sudo -u agent -H bash -c "source /etc/agent-env.sh && cd $S && $1" < /dev/null; }

step "remove what only the FxA stack uses"
# About 26 GB: the checkouts and their caches. MySQL and the emulators stay: the runner's boot starts them.
rm -rf /home/agent/fxa /home/agent/firefox /home/agent/fxa-strapi /home/agent/ecosystem-platform \
  /home/agent/.mozbuild /home/agent/.yarn /home/agent/.nx /home/agent/.npm
df -h / | tail -1

step "Docker (rootless)"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
apt-get update -q > /dev/null
DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin \
  docker-ce-rootless-extras uidmap slirp4netns dbus-user-session > /dev/null
# No root daemon: its socket would be root for whoever reaches it, and its traffic skips the firewall.
systemctl disable --now docker.service docker.socket > /dev/null 2>&1 || true
grep -q '^agent:' /etc/subuid || usermod --add-subuids 100000-165535 --add-subgids 100000-165535 agent
# Ubuntu 24.04 refuses an unprivileged user namespace unless a profile allows the binary.
if [ -d /etc/apparmor.d ]; then
  cat > /etc/apparmor.d/usr.bin.rootlesskit <<'AA'
abi <abi/4.0>,
include <tunables/global>
/usr/bin/rootlesskit flags=(unconfined) {
  userns,
  include if exists <local/usr.bin.rootlesskit>
}
AA
  systemctl restart apparmor 2>/dev/null || true
fi
# The agent's systemd runs with no login, so its Docker daemon starts at boot.
loginctl enable-linger agent
systemctl start "user@$U.service"
grep -q '^# Merino: rootless Docker' /etc/agent-env.sh || cat >> /etc/agent-env.sh <<'ENV'
# Merino: rootless Docker (profiles/merino/image.sh).
export XDG_RUNTIME_DIR=/run/user/$(id -u) DOCKER_HOST=unix:///run/user/$(id -u)/docker.sock
ENV
# The base image's VIRTUAL_ENV is FxA's glean venv; boot.sh does the same for a runner from an older image.
grep -q '^# Merino: no FxA venv' /etc/agent-env.sh || printf '# Merino: no FxA venv (profiles/merino/image.sh).\nunset VIRTUAL_ENV\n' >> /etc/agent-env.sh
sudo -u agent -H bash -c "source /etc/agent-env.sh && dockerd-rootless-setuptool.sh install" < /dev/null
for _ in $(seq 30); do sudo -u agent -H bash -c "source /etc/agent-env.sh && docker info" > /dev/null 2>&1 && break; sleep 2; done
sudo -u agent -H bash -c "source /etc/agent-env.sh && docker info --format 'docker {{.ServerVersion}}, rootless: {{.SecurityOptions}}'" < /dev/null

step "merino-py tools and caches (boot.sh)"
sudo -u agent -H git clone -q https://github.com/mozilla-services/merino-py "$S"
bash "$D/boot.sh"
[ -f /run/fxa-profile/ready ] || { echo "ERROR: boot.sh did not get ready: $(cat /run/fxa-profile/failed 2>/dev/null)" >&2; exit 1; }

step "service images"
as_agent "docker compose --env-file dev/.env --file dev/docker-compose.yaml pull -q --ignore-buildable"
# The compose service and the integration tests each name this image. The pull keeps the base
# image's tag in the store: the integration tests build from it again at each run.
as_agent "set -a && . dev/.env && docker pull -q docker.elastic.co/elasticsearch/elasticsearch:\$STACK_VERSION"
as_agent "timeout 900 docker build -q --tag merino-elasticsearch:local dev/local_setup/elasticsearch && docker tag merino-elasticsearch:local merino-es01"

step "self-test: the quality tasks (they install the Cargo tools that moon pins)"
as_agent "command -v cargo > /dev/null" || { echo "ERROR: cargo is not on the agent's PATH" >&2; exit 1; }
as_agent "moon run ':#quality'" > /tmp/merino-image-quality.log 2>&1 || { grep -v annotation-unchecked /tmp/merino-image-quality.log | tail -40; exit 1; }

step "self-test: services, the server, one integration test file"
as_agent "timeout 900 moon run workspace:services-up" > /tmp/merino-image-services.log 2>&1 || { tail -30 /tmp/merino-image-services.log; exit 1; }
as_agent "nohup setsid uv run --frozen --no-sync fastapi run apps/merino/merino/main.py > /tmp/merino-image-server.log 2>&1 < /dev/null &"
for _ in $(seq 60); do [ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' localhost:8000/__heartbeat__)" = 200 ] && break; sleep 2; done
[ "$(curl -s -o /dev/null -m 5 -w '%{http_code}' 'localhost:8000/api/v1/suggest?q=test')" = 200 ] || { tail -30 /tmp/merino-image-server.log; echo "ERROR: Merino did not answer" >&2; exit 1; }
[ "$(curl -s -o /dev/null -m 5 -w '%{http_code}' localhost:9200)" = 200 ] || { echo "ERROR: Elasticsearch did not answer on :9200" >&2; exit 1; }
pkill -u agent -x fastapi || true
as_agent "moon run workspace:services-down -- -v" > /dev/null 2>&1
as_agent "MERINO_ENV=testing TESTCONTAINERS_RYUK_DISABLED=true timeout 600 uv run --frozen --no-sync pytest --config-file pyproject.toml -q -p no:cacheprovider \
  apps/merino/tests/integration/api/v1/curated_recommendations/engagement_backends/test_gcs_prior.py" 2>&1 | tail -15
as_agent 'docker ps -aq | xargs -r docker rm -f' > /dev/null

step "clean up"
# The controller clones the work repo at boot; the uv, cargo and Docker caches stay.
rm -rf "$S" /run/fxa-profile /tmp/merino-image-*.log
df -h / | tail -1
