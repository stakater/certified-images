#!/usr/bin/env bash
# cert-manager's three images share one deploy script: see that script.
exec "$(dirname "$0")/../../cert-manager-controller/smoke/deploy.sh"
