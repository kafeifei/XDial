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

# Public-content & private-environment hygiene gate (assembled at runtime so
# this script never contains the literal tokens it rejects).
policy_term='g''fw'
policy_list="${policy_term}"'list'
policy_geo='geosite-'"${policy_term}"
community_source='lyc''8503'
enterprise_domain='xin''dong''\.com'
enterprise_address='139''\.196\.60\.210'
private_hosts='mbp''64k|imac''16k|256''a\.local|256''b\.local'
private_lab_ips='192\.168\.1\.(3|4|5|11|12|21|158|164|214)([^0-9]|$)|192\.168\.64\.'
restricted_phrase="$(printf '\350\242\253\345\242\231')"
misleading_phrase="$(printf '\345\242\231\347\273\231')"
ambiguous_phrase="$(printf '\346\261\241\346\237\223')"

forbidden_regex="${policy_term}|${policy_list}|${policy_geo}|${community_source}|${enterprise_domain}|${enterprise_address}|${private_hosts}|${private_lab_ips}|${restricted_phrase}|${misleading_phrase}|${ambiguous_phrase}"

scan_targets=(core cmd apple android tools .github AGENTS.md ARCHITECTURE.md README.md Makefile go.mod)
existing_targets=()
for t in "${scan_targets[@]}"; do
  if [ -e "$t" ]; then
    existing_targets+=("$t")
  fi
done

set +e
matches="$(
  grep -R -I -n -i -E \
    --exclude='go.sum' \
    --exclude='local.properties' \
    --exclude-dir='build' \
    --exclude-dir='.gradle' \
    --exclude-dir='.git' \
    --exclude-dir='*.xcodeproj' \
    --exclude-dir='*.xcworkspace' \
    --exclude-dir='*.xcframework' \
    -e "$forbidden_regex" \
    "${existing_targets[@]}" 2>/dev/null
)"
grep_rc=$?
set -e

if [ "$grep_rc" -gt 1 ]; then
  echo "error: public-content scan failed (rc=$grep_rc)" >&2
  exit "$grep_rc"
fi
if [ -n "$matches" ]; then
  echo "error: public-content gate rejected tracked/source content:" >&2
  printf '%s\n' "$matches" >&2
  exit 1
fi

# Geographic rule-set source check: only subscription import materialization
# (and subscription/legacy migration tests) may reference sing-geoip; core
# compiler and runtime must never implicitly depend on it.
public_geo_source='raw\.githubusercontent\.com/'"Sager"'Net/'"sing"'-geoip'
set +e
geo_matches="$(
  grep -R -I -n -i -E \
    --exclude-dir='build' \
    --exclude-dir='.git' \
    --exclude-dir='*.xcodeproj' \
    --exclude-dir='*.xcframework' \
    -e "$public_geo_source" \
    core cmd apple android/app/src 2>/dev/null
)"
geo_rc=$?
set -e
if [ "$geo_rc" -gt 1 ]; then
  echo "error: geographic source scan failed (rc=$geo_rc)" >&2
  exit "$geo_rc"
fi
if [ -n "$geo_matches" ]; then
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    file_path="${line%%:*}"
    case "$file_path" in
      core/subscription/*|core/legacy/migrate_test.go)
        ;;
      *)
        echo "error: implicit geographic rule-set source forbidden in: $file_path" >&2
        exit 1
        ;;
    esac
  done <<< "$geo_matches"
fi

echo "purity & public-content gate passed: zero patches, zero replace directives, zero private/forbidden tokens."
