#!/usr/bin/env bash
# The @osaas/cli that the entrypoint runs is installed into the image at the
# version pinned by OSAAS_CLI_VERSION (set once per Dockerfile), never @latest,
# and the entrypoint no longer uses npx (no npm registry call at container start).
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS: $1"; else echo "FAIL: $1 (expected '$3', got '$2')"; fail=1; fi; }

# No floating tag anywhere
check "no @latest in scripts or Dockerfiles" "$(grep -rn '@latest' "$root/scripts" "$root"/Dockerfile* | wc -l | tr -d ' ')" "0"

# Every Dockerfile pins the version once and installs the CLI from that ENV
for d in "$root"/Dockerfile*; do
  n=$(basename "$d")
  check "version pinned once in $n" "$(grep -c '^ENV OSAAS_CLI_VERSION=' "$d")" "1"
  check "$n installs @osaas/cli from OSAAS_CLI_VERSION" "$(grep -c 'npm install --global.*"@osaas/cli@${OSAAS_CLI_VERSION}"' "$d")" "1"
done

# The install RUN removes the npm cache in the same layer: a cached tarball under
# /root/.npm/_cacache fails the maker secret scan and the image is not published
for d in "$root"/Dockerfile*; do
  n=$(basename "$d")
  run=$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' "$d" | grep '^RUN .*npm install --global')
  ok=0
  if echo "$run" | grep -q 'npm cache clean --force' && echo "$run" | grep -q 'rm -rf /root/\.npm'; then ok=1; fi
  check "$n install RUN removes the npm cache" "$ok" "1"
done

# The entrypoint runs the installed binary by absolute path, with no npx
check "entrypoint has no npx call" "$(grep -v '^[[:space:]]*#' "$root/scripts/docker-entrypoint.sh" | grep -c 'npx')" "0"
check "entrypoint runs the installed osc by absolute path" "$(grep -c 'timeout 60s /usr/local/bin/osc web config-to-env' "$root/scripts/docker-entrypoint.sh")" "1"
exit $fail
