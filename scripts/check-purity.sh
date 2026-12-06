#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if grep -Eq '^[[:space:]]*replace([[:space:]]|\()' go.mod; then
  echo "error: go.mod contains forbidden replace directive" >&2
  exit 1
fi

for forbidden in patches third_party vendor; do
  if [ -e "$forbidden" ]; then
    echo "error: forbidden directory '$forbidden' exists" >&2
    exit 1
  fi
done

echo "purity gate passed: zero patches, zero replace directives, zero vendored forks."
