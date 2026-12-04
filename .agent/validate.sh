#!/usr/bin/env bash
# Agent-facing GitOps validation. Wraps scripts/validate.sh, forwarding any
# options and extra kustomize paths straight through to it.
#
#   .agent/validate.sh                          # full run
#   .agent/validate.sh --fix                    # autofix style issues
#   .agent/validate.sh --only build,schema      # fast inner loop
#   .agent/validate.sh kubernetes/apps/base/foo # also build this path
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ ! -x "$ROOT/scripts/validate.sh" ]]; then
  echo "error: $ROOT/scripts/validate.sh is missing or not executable" >&2
  exit 1
fi

echo "=== 1. Repo validation (scripts/validate.sh) ==="
"$ROOT/scripts/validate.sh" "$@"

if command -v flux >/dev/null 2>&1; then
  if flux schema validate --help >/dev/null 2>&1; then
    echo ""
    echo "=== 3. flux schema validate kubernetes/ ==="
    flux schema validate kubernetes/
  fi
fi

echo ""
echo "=== GitOps manifests validated ==="
