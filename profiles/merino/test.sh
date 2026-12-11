#!/usr/bin/env bash
# Run by 'profile test merino' on the runner, as agent: Docker answers and the quality tasks pass (uv, moon, cargo).
set -euo pipefail
source /etc/agent-env.sh
docker info > /dev/null
cd /home/agent/merino-py && moon run ':#quality'
