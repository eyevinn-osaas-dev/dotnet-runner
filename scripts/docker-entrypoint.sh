#!/bin/bash
set -e

PORT=${PORT:-8080}
WORK_DIR="/usercontent/app"

# Start loading server to show build status
node /runner/loading-server.js &
LOADING_PID=$!

cleanup() {
  kill $LOADING_PID 2>/dev/null || true
}
trap cleanup EXIT

# Hide a platform-written file from `git status` without touching tracked files.
exclude_from_git_status() {
  local repo_dir="$1" name="$2" excl
  excl="$(git -C "$repo_dir" rev-parse --git-path info/exclude 2>/dev/null)" || return 0
  [ -n "$excl" ] || return 0
  # git prints this path relative to the -C directory, not to this script's cwd (/runner)
  case "$excl" in /*) ;; *) excl="$repo_dir/$excl" ;; esac
  mkdir -p "$(dirname "$excl")" 2>/dev/null || return 0
  grep -qxF "$name" "$excl" 2>/dev/null || echo "$name" >> "$excl" 2>/dev/null || true
}

# Write commit metadata to a well-known file for platform visibility
write_commit_info() {
  local repo_dir="$1"
  if [ -d "$repo_dir/.git" ]; then
    local sha shortSha msg author date recentCommits
    sha=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null) || return 0
    shortSha=$(git -C "$repo_dir" rev-parse --short HEAD 2>/dev/null) || return 0
    msg=$(git -C "$repo_dir" log -1 --format='%s' 2>/dev/null) || return 0
    author=$(git -C "$repo_dir" log -1 --format='%an' 2>/dev/null) || return 0
    date=$(git -C "$repo_dir" log -1 --format='%aI' 2>/dev/null) || return 0
    recentCommits=$(git -C "$repo_dir" log -5 --format='%H' 2>/dev/null | while read -r c_sha; do
      jq -n \
        --arg sha "$c_sha" \
        --arg shortSha "$(git -C "$repo_dir" rev-parse --short "$c_sha" 2>/dev/null)" \
        --arg message "$(git -C "$repo_dir" log -1 --format='%s' "$c_sha" 2>/dev/null)" \
        --arg author "$(git -C "$repo_dir" log -1 --format='%an' "$c_sha" 2>/dev/null)" \
        --arg date "$(git -C "$repo_dir" log -1 --format='%aI' "$c_sha" 2>/dev/null)" \
        '{sha:$sha,shortSha:$shortSha,message:$message,author:$author,date:$date}'
    done | jq -s '.' 2>/dev/null) || recentCommits='[]'
    jq -n \
      --arg sha "$sha" \
      --arg shortSha "$shortSha" \
      --arg message "$msg" \
      --arg author "$author" \
      --arg date "$date" \
      --argjson recentCommits "$recentCommits" \
      '{sha:$sha,shortSha:$shortSha,message:$message,author:$author,date:$date,recentCommits:$recentCommits}' \
      > "$repo_dir/.commit-info.json" 2>/dev/null || true
    exclude_from_git_status "$repo_dir" .commit-info.json
    echo "Commit info: $(jq -r '.shortSha + " - " + .message' "$repo_dir/.commit-info.json" 2>/dev/null || echo 'unavailable')"
  fi
}

# ---- Clone phase ----
SOURCE_URL="${SOURCE_URL:-$GITHUB_URL}"
if [[ -z "$SOURCE_URL" ]]; then
  echo "ERROR: SOURCE_URL (or GITHUB_URL) is required" >&2
  kill $LOADING_PID 2>/dev/null || true
  exec node /runner/loading-server.js error-page.html failed
fi

# Extract branch from URL fragment
BRANCH=""
if [[ "$SOURCE_URL" == *"#"* ]]; then
  BRANCH="${SOURCE_URL#*#}"
  SOURCE_URL="${SOURCE_URL%%#*}"
fi

# Always parse host, path, and protocol from SOURCE_URL so that they are
# available for the credential-scrub step regardless of which auth path is taken.
GIT_HOST="${SOURCE_URL#*://}"
GIT_HOST="${GIT_HOST%%/*}"   # keep only the hostname (may include user:pass@ for Gitea)
# Variant with any embedded credentials stripped — used for the persisted
# remote URL so that PATs never leak into .git/config.
# When SOURCE_URL has no credentials this is identical to GIT_HOST.
GIT_HOST_PUBLIC="${GIT_HOST##*@}"
GIT_PATH="/${SOURCE_URL#*://*/}"
[[ "/${SOURCE_URL}" == "${GIT_PATH}" ]] && GIT_PATH="/"
PROTOCOL="${SOURCE_URL%%://*}"

# Build auth args for git clone. Credentials are passed via a scoped
# http.<url>/.extraheader config override rather than embedded in the clone
# URL, so they never appear in process args, in git's own error output, or
# in .git/config.
GIT_TOKEN="${GIT_TOKEN:-$GITHUB_TOKEN}"
GIT_AUTH_ARGS=()
if [[ -n "$GIT_TOKEN" ]]; then
  AUTH_B64=$(printf '%s' "x-access-token:${GIT_TOKEN}" | base64 | tr -d '\n')
  GIT_AUTH_ARGS=(-c "http.${PROTOCOL}://${GIT_HOST_PUBLIC}/.extraheader=AUTHORIZATION: basic ${AUTH_B64}")
elif [[ "$GIT_HOST" != "$GIT_HOST_PUBLIC" ]]; then
  # Gitea: SOURCE_URL pre-embeds user:pass@host — reuse as Basic-Auth pair.
  # Use %@* (single %, shortest suffix from the right / last "@") to match
  # the ##*@ convention used for GIT_HOST_PUBLIC elsewhere in this script —
  # a password containing a literal "@" must not be truncated.
  CREDS="${GIT_HOST%@*}"
  AUTH_B64=$(printf '%s' "$CREDS" | base64 | tr -d '\n')
  GIT_AUTH_ARGS=(-c "http.${PROTOCOL}://${GIT_HOST_PUBLIC}/.extraheader=AUTHORIZATION: basic ${AUTH_B64}")
fi

git_scrub_stderr() {
  "$@" 2> >(sed -r 's/gh[pso]_[A-Za-z0-9]{20,}/[REDACTED]/g; s/([Bb]asic )[A-Za-z0-9+\/=]{8,}/\1[REDACTED]/g' >&2)
}

rm -rf "$WORK_DIR"
if [[ -n "$BRANCH" ]]; then
  git_scrub_stderr git "${GIT_AUTH_ARGS[@]}" clone --branch "$BRANCH" --depth 1 "${PROTOCOL}://${GIT_HOST_PUBLIC}${GIT_PATH}" "$WORK_DIR"
else
  git_scrub_stderr git "${GIT_AUTH_ARGS[@]}" clone --depth 1 "${PROTOCOL}://${GIT_HOST_PUBLIC}${GIT_PATH}" "$WORK_DIR"
fi

# Ensure the persisted remote URL is credential-free — belt-and-braces, since
# the clone URL never carried credentials to begin with.
git -C "$WORK_DIR" remote set-url origin "${PROTOCOL}://${GIT_HOST_PUBLIC}${GIT_PATH}"

write_commit_info "$WORK_DIR"

# ---- Sub-path support ----
BUILD_DIR="$WORK_DIR"
if [[ -n "$SUB_PATH" ]]; then
  BUILD_DIR="$WORK_DIR/$SUB_PATH"
fi

# ---- Config service phase ----
if [[ -z "${OSC_ENV:-}" && -n "${OSC_MCP_URL:-}" ]]; then
  _extracted=$(echo "$OSC_MCP_URL" | sed -n 's|.*\.svc\.\([a-z]*\)\.osaas\.io.*|\1|p')
  OSC_ENV=${_extracted:-prod}
fi

# BEGIN runner-refresh
# Exchange the long-lived runner refresh token for a fresh 1h access token.
# On success the app receives the fresh 1h PAT as OSC_ACCESS_TOKEN and the
# original token as OSC_REFRESH_TOKEN; config-to-env authenticates with the
# fresh PAT too (config_access_token itself stays unexported). On every
# failure path the app keeps the original OSC_ACCESS_TOKEN.
config_access_token=""
if [[ -n "${OSC_ACCESS_TOKEN:-}" && -n "${OSC_ENV:-}" ]]; then
  refresh_http=""
  refresh_json=""
  refresh_ok=0
  refresh_skip_export=0
  for refresh_attempt in 1 2 3; do
    refresh_out_file=$(mktemp)
    # The request body is read from a 0600 temp file so the token never
    # appears in curl's argv (visible in the pod process list).
    refresh_body_file=$(mktemp)
    chmod 600 "$refresh_body_file"
    printf '{"token":"%s"}' "$OSC_ACCESS_TOKEN" > "$refresh_body_file"
    curl -s --max-time 10 -w "\n%{http_code}" -X POST \
      "https://token.svc.${OSC_ENV}.osaas.io/runner-token/refresh" \
      -H "Content-Type: application/json" \
      --data @"$refresh_body_file" > "$refresh_out_file" 2>/dev/null || true
    refresh_resp=$(cat "$refresh_out_file") || refresh_resp=""
    rm -f "$refresh_out_file" "$refresh_body_file"
    refresh_http=$(printf '%s\n' "$refresh_resp" | tail -n 1) || refresh_http=""
    refresh_json=$(printf '%s\n' "$refresh_resp" | sed '$d') || refresh_json=""
    # Definitive answers (200, 401) stop the retries; 5xx/timeouts are retried.
    if [ "$refresh_http" = "200" ] || [ "$refresh_http" = "401" ]; then
      break
    fi
    if [ "$refresh_attempt" -lt 3 ]; then
      sleep 3
    fi
  done

  if [ "$refresh_http" = "200" ]; then
    config_access_token=$(printf '%s' "$refresh_json" | jq -r '.token // empty' 2>/dev/null) || config_access_token=""
    if [ -n "$config_access_token" ]; then
      refresh_ok=1
      echo "[CONFIG] Refreshed access token via runner refresh token"
    fi
  elif [ "$refresh_http" = "401" ]; then
    refresh_code=$(printf '%s' "$refresh_json" | jq -r '.code // empty' 2>/dev/null) || refresh_code=""
    case "$refresh_code" in
      refresh_token_expired|refresh_token_revoked)
        echo "[CONFIG] WARNING: runner refresh token is $refresh_code" >&2
        refresh_skip_export=1
        ;;
      refresh_token_invalid)
        echo "[CONFIG] WARNING: OSC_ACCESS_TOKEN is not a runner refresh token, exchange skipped" >&2
        refresh_skip_export=1
        ;;
    esac
  fi
  if [ "$refresh_ok" -eq 0 ] && [ "$refresh_skip_export" -eq 0 ]; then
    echo "[CONFIG] WARNING: runner token exchange failed (HTTP '${refresh_http}'), using the original token" >&2
  fi
  if [ "$refresh_skip_export" -eq 0 ]; then
    export OSC_REFRESH_TOKEN="$OSC_ACCESS_TOKEN"
  fi
  # Must come after the OSC_REFRESH_TOKEN export above, which captures the
  # original token.
  if [ "$refresh_ok" -eq 1 ]; then
    export OSC_ACCESS_TOKEN="$config_access_token"
  fi
fi
# END runner-refresh

# BEGIN config-load
if [[ -n "$OSC_ACCESS_TOKEN" && -n "$CONFIG_SVC" ]]; then
  echo "[CONFIG] Loading environment variables from config service '$CONFIG_SVC'"
  # NOTE: this script runs under `set -e`. The command is the condition of an
  # `if`, so a non-zero exit (including 124 from `timeout`) does not abort the
  # script before the failure handling below runs. Every `x=$(... | grep ...)`
  # has an explicit `|| x=""` for the same reason: grep exits 1 on no match.
  # stderr goes to a separate file so an npm warning on stderr never turns an
  # empty store into a failure.
  # Bounded retry (Eyevinn/web-runner#85, decision A4): at most 7 attempts,
  # waits 5 10 20 40 60 (the last repeats), 240 s wall-clock cap from the first
  # attempt. Wall clock comes from `date +%s`, not $SECONDS.
  config_waits=(5 10 20 40 60 60)
  config_max_attempts=7
  config_window_secs=240
  config_attempt=1
  config_start=$(date +%s)
  config_failed=0
  config_fail_reason=""
  config_exit=0
  config_env_output=""
  config_err_output=""
  valid_exports=""
  config_err_file=$(mktemp)
  while true; do
    config_failed=0
    valid_exports=""
    if config_env_output=$(OSC_ACCESS_TOKEN="${config_access_token:-$OSC_ACCESS_TOKEN}" timeout 60s /usr/local/bin/osc web config-to-env ${OSC_ENV:+--env "$OSC_ENV"} "$CONFIG_SVC" 2>"$config_err_file"); then
      config_exit=0
    else
      config_exit=$?
    fi
    config_err_output=$(cat "$config_err_file") || config_err_output=""
    # busybox timeout returns the command's own status instead of 124, so a CLI
    # that the timeout killed shows up as 143 (128+15) or as an npm SIGTERM message.
    if [ $config_exit -eq 124 ] || [ $config_exit -eq 143 ] || echo "$config_err_output" | grep -q "signal SIGTERM"; then
      config_failed=1
      config_fail_reason="config-to-env timed out after 60s"
    elif [ $config_exit -ne 0 ]; then
      config_failed=1
      config_fail_reason="config-to-env failed"
    else
      # Only eval lines that are valid shell export statements to prevent
      # executing error messages or malformed output as shell commands
      valid_exports=$(echo "$config_env_output" | grep "^export [A-Za-z_][A-Za-z0-9_]*=") || valid_exports=""
      if [ -z "$valid_exports" ] && [ -n "$config_env_output" ]; then
        config_failed=1
        config_fail_reason="config service returned output with no valid export statements"
      fi
    fi
    if [ $config_failed -eq 0 ]; then
      break
    fi
    # Auth and not-found failures are permanent: do not retry
    if echo "$config_env_output $config_err_output" | grep -qi "expired\|unauthorized\|401\|not found\|404"; then
      break
    fi
    if [ $config_attempt -ge $config_max_attempts ]; then
      break
    fi
    config_wait=${config_waits[$((config_attempt - 1))]}
    config_elapsed=$(( $(date +%s) - config_start ))
    if [ $((config_elapsed + config_wait)) -ge $config_window_secs ]; then
      break
    fi
    echo "[CONFIG] WARNING: Failed to load config (attempt $config_attempt/$config_max_attempts: $config_fail_reason) - retrying in ${config_wait}s" >&2
    config_attempt=$((config_attempt + 1))
    sleep "$config_wait"
  done
  rm -f "$config_err_file"

  if [ $config_failed -eq 1 ]; then
    # Print captured output without export lines so a later-page failure does
    # not leak earlier parameter values into the logs.
    config_safe_output=$(printf '%s\n%s' "$config_env_output" "$config_err_output" | grep -v "^export " | tr '\n' ' ') || config_safe_output=""
    echo "[CONFIG] ERROR: Failed to load config from '$CONFIG_SVC' ($config_fail_reason, exit code $config_exit): $config_safe_output" >&2
    if echo "$config_env_output $config_err_output" | grep -qi "expired\|unauthorized\|401"; then
      echo "[CONFIG] Action required: Your OSC_ACCESS_TOKEN may have expired." >&2
      echo "[CONFIG] Use the 'refresh-app-config' MCP tool to issue a fresh token." >&2
    fi
    echo "[CONFIG] Not starting the application without its configuration." >&2
    # Enter the loading server's failed state (/healthz 500 build-failed, / 503)
    # instead of `exit 1`: the EXIT trap would kill the loading server and make
    # /healthz unreachable. Same pattern as the build failures below.
    kill $LOADING_PID 2>/dev/null || true
    wait $LOADING_PID 2>/dev/null || true
    trap - EXIT
    exec node /runner/loading-server.js error-page.html failed
  fi

  if [ -n "$valid_exports" ]; then
    eval "$valid_exports"
    var_count=$(echo "$valid_exports" | wc -l | tr -d ' ')
    echo "[CONFIG] Loaded $var_count environment variable(s)"
  else
    echo "[CONFIG] Config service '$CONFIG_SVC' has no parameters"
  fi
fi
# END config-load

# ---- Build defaults ----
# Inject Directory.Build.props to enable ImplicitUsings by default.
# The dotnet SDK does NOT default ImplicitUsings to 'enable' — only the
# 'dotnet new' templates set it explicitly. Without this, minimal API code
# (WebApplication, Environment, etc.) fails to compile. The Condition ensures
# projects that explicitly set ImplicitUsings are not overridden.
if [[ ! -f "$BUILD_DIR/Directory.Build.props" ]]; then
  cat > "$BUILD_DIR/Directory.Build.props" << 'DBPROPS'
<Project>
  <PropertyGroup Condition="'$(ImplicitUsings)' == ''">
    <ImplicitUsings>enable</ImplicitUsings>
  </PropertyGroup>
</Project>
DBPROPS
  exclude_from_git_status "$WORK_DIR" Directory.Build.props
  echo "[BUILD] Injected default ImplicitUsings=enable (no Directory.Build.props found)"
fi

# ---- Build phase ----
cd "$BUILD_DIR"
mkdir -p /app/published

# Each build command is followed by `|| BUILD_EXIT=$?` rather than a separate
# `BUILD_EXIT=$?` line: under `set -e` a failing command aborts the script
# before the next line runs, which would make the failed-mode branch below
# unreachable (container crash-loops instead of serving the error page).
BUILD_EXIT=0
if [[ -n "$OSC_BUILD_CMD" ]]; then
  eval "$OSC_BUILD_CMD" || BUILD_EXIT=$?
else
  # Auto-detect project: look for *.sln first, then *.csproj
  SLN_FILE=$(find . -maxdepth 2 -name "*.sln" | head -1)
  CSPROJ_FILE=$(find . -maxdepth 3 -name "*.csproj" | head -1)

  if [[ -n "$SLN_FILE" ]]; then
    echo "[BUILD] Found solution file: $SLN_FILE"
    dotnet publish "$SLN_FILE" -c Release -p:PublishDir=/app/published || BUILD_EXIT=$?
  elif [[ -n "$CSPROJ_FILE" ]]; then
    echo "[BUILD] Found project file: $CSPROJ_FILE"
    dotnet publish "$CSPROJ_FILE" -c Release -p:PublishDir=/app/published || BUILD_EXIT=$?
  else
    echo "[BUILD] No .sln or .csproj found, attempting dotnet publish ." >&2
    dotnet publish . -c Release -p:PublishDir=/app/published || BUILD_EXIT=$?
  fi
fi

if [[ $BUILD_EXIT -ne 0 ]]; then
  echo "Build failed with exit code $BUILD_EXIT" >&2
  kill $LOADING_PID 2>/dev/null || true
  exec node /runner/loading-server.js error-page.html failed
fi

# ---- Run phase ----
kill $LOADING_PID 2>/dev/null || true
wait $LOADING_PID 2>/dev/null || true
trap - EXIT

if [[ -n "$OSC_ENTRY" ]]; then
  exec dotnet /app/published/${OSC_ENTRY}
else
  # Auto-detect entry DLL: exclude metadata files (.deps.dll, .runtimeconfig.*.dll)
  # Prefer a DLL matching the project name if multiple candidates exist
  ENTRY_DLL=$(find /app/published -maxdepth 1 -name "*.dll" ! -name "*.deps.dll" ! -name "*.runtimeconfig.*.dll" | head -1)
  if [[ -z "$ENTRY_DLL" ]]; then
    echo "ERROR: No entry DLL found in /app/published" >&2
    exec node /runner/loading-server.js error-page.html failed
  fi
  echo "[RUN] Starting: dotnet $ENTRY_DLL"
  exec dotnet "$ENTRY_DLL"
fi
