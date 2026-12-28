#!/usr/bin/env bash
# Data-safe upgrade in SHARED mode. See update-itsm.sh.
set -euo pipefail
exec env MODE=shared bash "$(cd "$(dirname "$0")" && pwd)/update-itsm.sh" "$@"
