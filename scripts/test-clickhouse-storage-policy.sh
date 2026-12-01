#!/usr/bin/env bash
# =============================================================================
# CI guard: assert ClickHouse storage policy keeps <local> BEFORE <s3>.
# Prevents the "S3-first" config accident (every raw part PUT to S3 → PUT storm).
# Exit 0 = safe, exit 1 = regression (block deploy).
#
# Usage:  ./scripts/test-clickhouse-storage-policy.sh [values-file ...]
#   defaults to all helm/values/*/tfo-*.yaml
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART="${REPO_ROOT}/helm/telemetryflow"
cd "${REPO_ROOT}"

# RTK (rust-token-killer) hook truncates `helm` stdout on dev machines, which would
# corrupt this check. Route through `rtk proxy` to get the raw stream when rtk exists;
# plain helm on CI.
helm_raw() {
  if command -v rtk >/dev/null 2>&1; then rtk proxy helm "$@"; else helm "$@"; fi
}

VALUES=("$@")
if [ ${#VALUES[@]} -eq 0 ]; then
  while IFS= read -r f; do VALUES+=("$f"); done < <(ls helm/values/*/tfo-*.yaml 2>/dev/null)
fi

fail=0
for vf in "${VALUES[@]}"; do
  echo "==> Checking storage policy with values: ${vf}"
  rendered="$(helm_raw template tfo "${CHART}" -f "${vf}" \
      --show-only templates/clickhouse/statefulset.yaml 2>/dev/null || true)"
  if [ -z "${rendered}" ]; then
    echo "    (statefulset not rendered for this values file — skipped)"
    continue
  fi

  # GUARD: Helm parses values as float64, so a bare large int (e.g. 104857600) renders
  # in scientific notation (1.048576e+08) which ClickHouse CANNOT parse → startup crash.
  # Any XML element value like <tag>1.2e+08</tag> is a bug (quote the value / use int64).
  sci="$(printf '%s\n' "${rendered}" | grep -nE '>[[:space:]]*[0-9]+\.[0-9]+e[+-]?[0-9]+[[:space:]]*<' || true)"
  if [ -n "${sci}" ]; then
    echo "    ❌ FLOAT64 BUG: config has scientific-notation number(s) ClickHouse can't parse:"
    printf '%s\n' "${sci}" | sed 's/^/        /'
    echo "       Fix: quote the value in values.yaml or add | int64 in the template."
    fail=1
  fi

  # Scope to the <storage_configuration> block (ignore the unrelated <profiles>/<users>
  # <default> elements), then compare first <local> vs <s3> inside the policy.
  policy="$(printf '%s\n' "${rendered}" | awk '/<storage_configuration>/{f=1} f; /<\/storage_configuration>/{f=0}')"
  if [ -z "${policy}" ]; then
    echo "    (no <storage_configuration> — ClickHouse S3 tiering disabled for this env — skipped)"
    continue
  fi

  # Match STANDALONE volume tags only (a line that is just <local> / <s3>), so the
  # INVARIANT comment — which mentions both tags on one line — can't skew the result.
  local_ln="$(printf '%s\n' "${policy}" | grep -nE '^[[:space:]]*<local>[[:space:]]*$' | head -1 | cut -d: -f1 || true)"
  s3_ln="$(printf '%s\n' "${policy}"    | grep -nE '^[[:space:]]*<s3>[[:space:]]*$'    | head -1 | cut -d: -f1 || true)"

  if [ -z "${local_ln}" ] || [ -z "${s3_ln}" ]; then
    echo "    (storage policy present but not a dual local/s3 tier — skipped)"
    continue
  fi
  if [ "${local_ln}" -lt "${s3_ln}" ]; then
    echo "    ✅ local-first OK (<local>@${local_ln} before <s3>@${s3_ln})"
  else
    echo "    ❌ ACCIDENT: <s3>@${s3_ln} is BEFORE <local>@${local_ln} — raw parts will PUT straight to S3!"
    echo "       Fix: put the <local> volume first in the 'default' policy."
    fail=1
  fi
done

if [ "${fail}" -ne 0 ]; then
  echo ""; echo "STORAGE POLICY CHECK: FAILED"; exit 1
fi
echo ""; echo "STORAGE POLICY CHECK: PASSED"
