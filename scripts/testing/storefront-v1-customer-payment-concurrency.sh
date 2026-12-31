#!/usr/bin/env bash
set -euo pipefail
umask 077
exec python3 -B "$(dirname "$0")/task032/local.py" "$@"
