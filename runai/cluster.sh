#!/bin/bash
# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

# Cluster Log Collection Script
VERSION="1.2.1"

# Global variable to store the kubectl command (kubectl or oc)
KUBECTL_CMD=""
INCLUDE_SENSITIVE_DATA=false

# Window passed to `kubectl logs --since`. Empty collects the full log the node
# still retains, which is the default because a bounded window cannot be
# widened after the fact. Narrow it when a flooding container makes the full
# collection impractical.
LOG_SINCE=""

# Opt-in, read-only snapshot of the control-plane database tables.
COLLECT_DB_SNAPSHOT=false

# A container log at least this many lines long gets a pattern summary beside
# it; shorter logs are quicker to read than to summarise.
LOG_PATTERN_MIN_LINES=500

# A log whose single most frequent pattern accounts for at least this
# percentage of its lines is reported as flooded in collection-summary.txt.
FLOOD_PCT_THRESHOLD=80

TAB=$'\t'

# Set by summarize_log_patterns for the caller to report on.
LOG_TOP_PCT=0
LOG_TOP_PATTERN=""
LOG_WINDOW=""

# --show-managed-fields (kubectl 1.21+/oc 4.8+), as an array so an older client
# that does not know the flag still gets a plain `get`.
MANAGED_FIELDS_ARGS=()

# Per-namespace failure log. When set, warnings/errors and the stderr of any
# failed collection command are appended here. It is intentionally empty
# outside of namespace processing so global helpers don't write to a stale file.
SCRIPT_LOG=""
SCRIPT_LOG_FAILURES=0

# ----------------------------------------------------------------------------
# Output styling helpers
# ----------------------------------------------------------------------------
# Colors are enabled only when stdout is an interactive terminal and NO_COLOR
# is not set. They only affect the terminal; the failure log is written as plain
# text by the logging helpers below, so log files stay clean and readable.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[0;31m'
  C_GREEN=$'\033[0;32m'
  C_YELLOW=$'\033[0;33m'
  C_BLUE=$'\033[0;34m'
  C_MAGENTA=$'\033[0;35m'
  C_CYAN=$'\033[0;36m'
else
  C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_MAGENTA='' C_CYAN=''
fi

RULE="════════════════════════════════════════════════════════════"

banner() {
  echo "${C_BOLD}${C_GREEN}"
  echo "╔══════════════════════════════════════════════════════════╗"
  printf "║  %-56s║\n" "Run:AI Cluster Log Collector"
  printf "║  %-56s║\n" "v$VERSION"
  echo "╚══════════════════════════════════════════════════════════╝"
  echo "${C_RESET}"
}

# Major section header
section() {
  echo ""
  echo "${C_BOLD}${C_BLUE}${RULE}${C_RESET}"
  echo "${C_BOLD}${C_BLUE}  $*${C_RESET}"
  echo "${C_BOLD}${C_BLUE}${RULE}${C_RESET}"
}

# Namespace-scoped header
ns_header() {
  echo ""
  echo "${C_BOLD}${C_MAGENTA}${RULE}${C_RESET}"
  echo "${C_BOLD}${C_MAGENTA}  ▶ Namespace: $*${C_RESET}"
  echo "${C_BOLD}${C_MAGENTA}${RULE}${C_RESET}"
}

# Sub-section / grouping header
group() { echo "${C_BOLD}${C_CYAN}▶ $*${C_RESET}"; }

# A task being started
task()   { echo "${C_CYAN}→${C_RESET} $*"; }
# Dim detail line for deeply-nested output
detail() { echo "    ${C_DIM}$*${C_RESET}"; }
# Success / info lines (terminal only)
ok()     { echo "  ${C_GREEN}✓${C_RESET} $*"; }
info()   { echo "  ${C_BLUE}ℹ${C_RESET} $*"; }
skip()   { echo "  ${C_YELLOW}⏭${C_RESET} $*"; }

# Append a plain-text entry to the active failure log (if any) and count it.
log_failure() {
  [ -n "$SCRIPT_LOG" ] || return 0
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$1" >> "$SCRIPT_LOG"
  SCRIPT_LOG_FAILURES=$((SCRIPT_LOG_FAILURES + 1))
}

# Warnings and errors print to the terminal AND get recorded in the failure log.
warn() { echo "  ${C_YELLOW}⚠${C_RESET} $*"; log_failure "WARN:  $*"; }
err()  { echo "  ${C_RED}✗${C_RESET} $*"; log_failure "ERROR: $*"; }

# Run a collection command, capturing stderr. On success prints a check mark and
# writes nothing to the log. On failure prints an error and records the command
# and its stderr in the failure log so it can be diagnosed later.
# Usage: run_cmd "<label>" "<output_file>" <command> [args...]
run_cmd() {
  local label=$1 outfile=$2
  shift 2
  local errfile rc
  errfile=$(mktemp)
  "$@" > "$outfile" 2>"$errfile"
  rc=$?
  if [ $rc -eq 0 ]; then
    ok "Collected $label"
    # Preserve informational messages like "No resources found in <ns>." which
    # kubectl/oc print to stderr, so an empty result isn't a confusing 0-byte file.
    if [ ! -s "$outfile" ] && [ -s "$errfile" ]; then
      cat "$errfile" > "$outfile"
    fi
  else
    err "Failed to collect $label (exit $rc)"
    if [ -n "$SCRIPT_LOG" ]; then
      {
        echo "    command : $*"
        if [ -s "$errfile" ]; then
          sed 's/^/    stderr  : /' "$errfile"
        else
          echo "    stderr  : (no error output)"
        fi
      } >> "$SCRIPT_LOG"
    fi
  fi
  rm -f "$errfile"
  return $rc
}

# Record a failed command and its stderr in the failure log, for callers that
# run a command themselves instead of going through run_cmd.
log_cmd_failure() {
  local description=$1 errfile=$2
  [ -n "$SCRIPT_LOG" ] || return 0
  {
    echo "    command : $description"
    if [ -s "$errfile" ]; then
      sed 's/^/    stderr  : /' "$errfile"
    else
      echo "    stderr  : (no error output)"
    fi
  } >> "$SCRIPT_LOG"
}

# Function to check if a command exists
check_command() {
  local cmd=$1
  if ! command -v "$cmd" &> /dev/null; then
    err "'$cmd' command not found. Please install $cmd and try again."
    exit 1
  fi
}

# Function to detect if this is an OpenShift cluster
detect_openshift() {
  task "Detecting cluster type..."

  local is_openshift=false

  # Whether the cluster is OpenShift is answered by the API groups the server
  # serves, not by which binary is installed locally. Note that api-resources
  # exits 0 and prints a header for a group that does not exist, so the output
  # is the signal, not the exit code.
  if command -v "oc" &> /dev/null; then
    # Check if any OpenShift-specific resources actually exist
    local oc_resources=$(oc api-resources --api-group=config.openshift.io 2>/dev/null | tail -n +2)
    if [[ -n "$oc_resources" ]]; then
      is_openshift=true
    elif oc api-versions 2>/dev/null | grep -q "config.openshift.io\|operator.openshift.io\|route.openshift.io"; then
      is_openshift=true
    fi
  fi

  # Also check with kubectl if oc didn't find OpenShift
  if [[ "$is_openshift" == "false" ]] && command -v "kubectl" &> /dev/null; then
    if kubectl api-versions 2>/dev/null | grep -q "config.openshift.io\|operator.openshift.io\|route.openshift.io"; then
      is_openshift=true
    fi
  fi

  # Now decide which CLI to use based on cluster type and available commands
  if [[ "$is_openshift" == "true" ]]; then
    if command -v "oc" &> /dev/null; then
      ok "OpenShift cluster detected"
      KUBECTL_CMD="oc"
      return 0
    elif command -v "kubectl" &> /dev/null; then
      ok "OpenShift cluster detected (using kubectl)"
      KUBECTL_CMD="kubectl"
      return 0
    fi
  else
    if command -v "kubectl" &> /dev/null; then
      ok "Standard Kubernetes cluster detected"
      KUBECTL_CMD="kubectl"
      return 0
    elif command -v "oc" &> /dev/null; then
      ok "Standard Kubernetes cluster detected (using oc)"
      KUBECTL_CMD="oc"
      return 0
    fi
  fi

  err "Neither 'kubectl' nor 'oc' command found. Please install one of them and try again."
  exit 1
}

# Function to execute kubectl/oc commands
k8s_cmd() {
  $KUBECTL_CMD "$@"
}

# Control-plane admin password location varies by Run:AI backend version:
# newer releases store it in runai-backend-credentials, older ones in
# runai-backend-tenants-manager. Listed newest-first.
ADMIN_PASSWORD_SOURCES="runai-backend-credentials:ADMIN_PASSWORD runai-backend-credentials:admin-password runai-backend-tenants-manager:ADMIN_PASSWORD"

read_admin_password() {
  local source secret key value
  for source in $ADMIN_PASSWORD_SOURCES; do
    secret=${source%%:*}
    key=${source##*:}
    value=$(k8s_cmd get secret "$secret" -n runai-backend -o "jsonpath={.data['$key']}" 2>/dev/null | base64 -d 2>/dev/null)
    if [ -n "$value" ]; then
      printf '%s' "$value"
      return 0
    fi
  done
  return 1
}

# Secret values can contain credentials. Keep them out of the shareable archive
# unless the operator explicitly opts in.
collect_secrets() {
  local namespace=$1 log_dir=$2 suffix=$3
  if [ "$INCLUDE_SENSITIVE_DATA" = true ]; then
    run_cmd "all Secrets (including values)" "$log_dir/secrets_${suffix}.yaml" \
      k8s_cmd -n "$namespace" get secrets -o yaml
  else
    run_cmd "Secret metadata (values withheld)" "$log_dir/secret-metadata_${suffix}.txt" \
      k8s_cmd -n "$namespace" get secrets \
      -o 'custom-columns=NAME:.metadata.name,TYPE:.type,CREATED:.metadata.creationTimestamp'
  fi
}

# True when a key name looks like it holds a credential value. Used for Helm
# values keys and for database column names.
# References to Secret objects (existingSecret, extraEnvVarsSecret, …) and
# names of keys inside Secrets (passwordKey, adminPasswordKey, …) are kept —
# those are configuration, not credentials.
key_name_is_sensitive() {
  local key
  key=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]"'"'"'')

  # Object / key-name references — never redact these.
  case "$key" in
    *secretname*|*existingsecret*|*secretreference*|*secretref*|*createsecret*|*useexistingsecret*|*pullsecret*|*secretkeys*|*envvarssecret*|*tlssecret*|*secretfile*|*secrettype*)
      return 1
      ;;
    *passwordkey*|*passwdkey*|*passwordref*|*passwordsecret*|*passwordname*|*passwordpath*)
      return 1
      ;;
    *tokenurl*|*tokenuri*|*tokenendpoint*|*tokenizer*|*tokenpath*|*tokenname*|*tokenkey*)
      return 1
      ;;
  esac

  # Credential-bearing keys.
  case "$key" in
    password|passwd|secret|credentials|credential)
      return 0
      ;;
    *password|*passwd)
      # e.g. adminPassword, smtpPassword, registryPassword — but not *passwordKey (excluded above)
      return 0
      ;;
    clientsecret|client_secret|client-secret|*clientsecret)
      return 0
      ;;
    *accesstoken|*refreshtoken|*idtoken|*bearertoken|authtoken|apitoken|token)
      return 0
      ;;
    *apikey|*api-key|*api_key|*accesskey|*access-key|*access_key|*secretkey|*secret-key|*secret_key|*privatekey|*private-key|*private_key|*authkey|*auth-key|*auth_key)
      return 0
      ;;
    *connectionstring|*connection-string|*connection_string)
      return 0
      ;;
    sharedsecret|appsecret|*secretvalue*|*secretdata*)
      return 0
      ;;
  esac
  return 1
}

# Replace credential-looking scalar values (and their |/> blocks) with
# <REDACTED>, leaving the rest of the Helm values tree intact for debugging.
redact_helm_values_yaml() {
  local infile=$1 outfile=$2
  local line indent key rest lower_indent block_indent in_block=0

  : > "$outfile"
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$in_block" -eq 1 ]; then
      lower_indent=${line%%[![:space:]]*}
      if [ -n "${line#"${line%%[![:space:]]*}"}" ] && [ ${#lower_indent} -gt "$block_indent" ]; then
        continue
      fi
      in_block=0
    fi

    case "$line" in
      \#*|---*)
        printf '%s\n' "$line" >> "$outfile"
        continue
        ;;
    esac

    if [[ "$line" =~ ^([[:space:]]*)([A-Za-z0-9_.-]+)[[:space:]]*:[[:space:]]*(.*)$ ]]; then
      indent="${BASH_REMATCH[1]}"
      key="${BASH_REMATCH[2]}"
      rest="${BASH_REMATCH[3]}"

      if key_name_is_sensitive "$key"; then
        case "$rest" in
          '|'|'|-'|'|+'|'>'|'>-'|'>+')
            printf '%s%s: |\n%s  <REDACTED>\n' "$indent" "$key" "$indent" >> "$outfile"
            in_block=1
            block_indent=${#indent}
            continue
            ;;
          ''|'[]'|'{}'|'null'|'~'|'true'|'false'|'True'|'False'|'Null')
            printf '%s\n' "$line" >> "$outfile"
            continue
            ;;
        esac
        # Quoted/unquoted scalars that are not empty/bool/null/number get redacted.
        if [[ "$rest" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
          printf '%s\n' "$line" >> "$outfile"
          continue
        fi
        printf '%s%s: "<REDACTED>"\n' "$indent" "$key" >> "$outfile"
        continue
      fi
    fi

    printf '%s\n' "$line" >> "$outfile"
  done < "$infile"

  return 0
}

collect_helm_values() {
  local namespace=$1 release=$2 outfile=$3
  local raw tmp

  raw=$(mktemp)
  tmp=$(mktemp)
  if ! helm -n "$namespace" get values "$release" > "$raw" 2>"$tmp"; then
    err "Failed to collect Helm values for $release"
    log_cmd_failure "helm -n $namespace get values $release" "$tmp"
    rm -f "$raw" "$tmp"
    return 1
  fi

  if [ "$INCLUDE_SENSITIVE_DATA" = true ]; then
    mv "$raw" "$outfile"
    ok "Collected Helm values for $release (unredacted)"
  else
    redact_helm_values_yaml "$raw" "$outfile"
    ok "Collected Helm values for $release (sensitive keys redacted)"
    rm -f "$raw"
  fi
  rm -f "$tmp"
  return 0
}

# `helm get manifest` renders every object the release installs, Secrets
# included. In default mode the data of a Secret document is withheld the same
# way Secret values are elsewhere; the key names are kept, because which keys a
# Secret is expected to carry is often the question being answered.
redact_manifest_secrets() {
  local infile=$1 outfile=$2

  awk '
    function flush_doc(   i, is_secret, in_data, skip_indent, line) {
      is_secret = 0
      for (i = 0; i < n; i++) {
        if (doc[i] ~ /^kind:[ \t]*"?Secret"?[ \t]*$/) { is_secret = 1; break }
      }

      in_data = 0
      skip_indent = -1
      for (i = 0; i < n; i++) {
        line = doc[i]
        if (is_secret) {
          if (line ~ /^(data|stringData):[ \t]*$/) {
            in_data = 1
            skip_indent = -1
            print line
            continue
          }
          if (in_data) {
            if (line ~ /^[^ \t]/) {
              in_data = 0
              skip_indent = -1
            } else if (line ~ /^[ \t]+[^ \t#-][^:]*:/) {
              match(line, /^[ \t]+/)
              skip_indent = RLENGTH
              sub(/:[ \t]*.*$/, ": \"<REDACTED>\"", line)
              print line
              continue
            } else if (skip_indent >= 0) {
              # Continuation lines of a block scalar belong to the value that
              # was just replaced.
              match(line, /^[ \t]*/)
              if (RLENGTH > skip_indent) continue
            }
          }
        }
        print line
      }
      n = 0
    }

    /^---/ { flush_doc(); print; next }
    { doc[n++] = $0 }
    END { flush_doc() }
  ' "$infile" > "$outfile"
}

collect_helm_manifest() {
  local namespace=$1 release=$2 outfile=$3
  local raw tmp

  raw=$(mktemp)
  tmp=$(mktemp)
  if ! helm -n "$namespace" get manifest "$release" > "$raw" 2>"$tmp"; then
    err "Failed to collect Helm manifest for $release"
    log_cmd_failure "helm -n $namespace get manifest $release" "$tmp"
    rm -f "$raw" "$tmp"
    return 1
  fi

  if [ "$INCLUDE_SENSITIVE_DATA" = true ]; then
    mv "$raw" "$outfile"
    ok "Collected Helm manifest for $release (unredacted)"
  else
    redact_manifest_secrets "$raw" "$outfile"
    ok "Collected Helm manifest for $release (Secret values withheld)"
    rm -f "$raw"
  fi
  rm -f "$tmp"
  return 0
}

# Values alone describe what the release was asked to install. The history
# dates the revision that changed behaviour, and the manifest is what the
# release actually sent to the API — the thing a live object has to be
# compared against to tell a chart change from a manual edit.
collect_helm_release() {
  local namespace=$1 release=$2 log_dir=$3

  collect_helm_values "$namespace" "$release" "$log_dir/helm-values_${release}.yaml"
  run_cmd "Helm history for $release" "$log_dir/helm-history_${release}.txt" \
    helm -n "$namespace" history "$release"
  collect_helm_manifest "$namespace" "$release" "$log_dir/helm-manifest_${release}.yaml"
}

usage() {
  cat <<EOF
Run:AI Cluster Log Collector v${VERSION}

Usage: $0 [--include-sensitive-data] [--log-since <duration>] [--collect-db-snapshot]

Options:
  --include-sensitive-data  Include full Kubernetes Secret data, and leave Helm
                            values and the rendered Helm manifest unredacted.
                            These may contain credentials. Review the archive
                            carefully before sharing.
  --log-since <duration>    Only collect container logs from the last
                            <duration> (kubectl syntax, e.g. 30m, 6h, 24h).
                            Default: the full log the node still retains.
                            Previous (pre-restart) logs are always collected in
                            full, since a crash may predate the window.
  --collect-db-snapshot     Take a read-only snapshot of the control-plane
                            database tables that describe tenant and realm
                            state (tenants_manager.tenants,
                            identity_manager.realms, keycloak.realm) by running
                            SELECTs inside the backend Postgres pod. Columns
                            whose names look like credentials are excluded
                            unless --include-sensitive-data is also given.
  --help                    Show this help and exit.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --include-sensitive-data)
      INCLUDE_SENSITIVE_DATA=true
      ;;
    --log-since)
      shift
      # Reject anything that is not a kubectl duration before it reaches
      # kubectl, where a typo would fail every single log collection.
      if [ -z "$1" ] || ! printf '%s' "$1" | grep -qE '^([0-9]+(\.[0-9]+)?(s|m|h))+$'; then
        echo "--log-since requires a duration such as 30m, 6h or 1h30m" >&2
        exit 1
      fi
      LOG_SINCE="$1"
      ;;
    --log-since=*)
      set -- "--log-since" "${1#*=}" "${@:2}"
      continue
      ;;
    --collect-db-snapshot)
      COLLECT_DB_SNAPSHOT=true
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

# Collapse a container log into the distinct message patterns it contains, with
# the first-seen timestamp and the count for each.
#
# A container that emits one warning continuously rotates its own earlier
# output — including its startup sequence — out of the window the node retains,
# and nothing in the .log file says so: it opens mid-stream and reads as if the
# pod had just started. The summary states the window the file actually covers
# and what filled it, so that is visible without reading megabytes of one
# repeated line.
#
# Sets LOG_TOP_PCT, LOG_TOP_PATTERN and LOG_WINDOW for the caller.
summarize_log_patterns() {
  local infile=$1 outfile=$2 label=$3
  local tsv meta sorted key value
  local lines=0 distinct=0 first=unknown last=unknown span=unknown

  LOG_TOP_PCT=0
  LOG_TOP_PATTERN=""
  LOG_WINDOW=""

  tsv=$(mktemp)
  meta=$(mktemp)
  sorted=$(mktemp)

  # Interval expressions ({4}) are not portable across awk implementations, so
  # character classes are repeated instead.
  if ! awk -v tsv="$tsv" -v meta="$meta" '
    # Days-from-civil, so the window span can be reported without depending on
    # GNU date. kubectl --timestamps emits RFC3339 in UTC.
    function epoch(t,   y, mo, d, h, mi, s, era, yoe, doy, doe, days) {
      if (t !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/) return -1
      y = substr(t, 1, 4) + 0; mo = substr(t, 6, 2) + 0; d = substr(t, 9, 2) + 0
      h = substr(t, 12, 2) + 0; mi = substr(t, 15, 2) + 0; s = substr(t, 18, 2) + 0
      if (mo <= 2) y -= 1
      era = int((y >= 0 ? y : y - 399) / 400)
      yoe = y - era * 400
      doy = int((153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5) + d - 1
      doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
      days = era * 146097 + doe - 719468
      return days * 86400 + h * 3600 + mi * 60 + s
    }

    function human(sec,   d, h, m, out) {
      if (sec < 0) return "unknown"
      d = int(sec / 86400); sec -= d * 86400
      h = int(sec / 3600);  sec -= h * 3600
      m = int(sec / 60);    sec -= m * 60
      out = ""
      if (d > 0) out = d "d"
      if (h > 0) out = out (out == "" ? "" : " ") h "h"
      if (m > 0) out = out (out == "" ? "" : " ") m "m"
      return out (out == "" ? "" : " ") sec "s"
    }

    {
      total++
      line = $0
      ts = "-"
      if (line ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/) {
        ts = $1
        sub(/^[^ ]+[ ]?/, "", line)
        if (first_ts == "") first_ts = ts
        last_ts = ts
      }

      norm = line
      gsub(/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][T ][0-9][0-9]:[0-9][0-9]:[0-9][0-9]([.,][0-9]+)?/, "<TS>", norm)
      gsub(/[0-9][0-9]:[0-9][0-9]:[0-9][0-9]([.,][0-9]+)?/, "<TIME>", norm)
      gsub(/[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]+-[0-9a-fA-F]+-[0-9a-fA-F]+-[0-9a-fA-F]+-[0-9a-fA-F]+/, "<UUID>", norm)
      gsub(/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/, "<IP>", norm)
      gsub(/0[xX][0-9a-fA-F]+/, "<HEX>", norm)
      gsub(/[0-9]+/, "<N>", norm)
      gsub(/[ \t]+/, " ", norm)

      # A log with genuinely unbounded message shapes would otherwise be held
      # in memory one line at a time.
      if (!(norm in count) && distinct >= 20000) norm = "<further patterns beyond the 20000 pattern cap>"

      if (!(norm in count)) {
        distinct++
        firstseen[norm] = ts
        example[norm] = $0
      }
      count[norm]++
      lastseen[norm] = ts
    }

    END {
      for (p in count) {
        ex = example[p]
        gsub(/\t/, " ", ex)
        if (length(ex) > 400) ex = substr(ex, 1, 400) "..."
        pp = p
        gsub(/\t/, " ", pp)
        printf "%d\t%s\t%s\t%s\t%s\n", count[p], firstseen[p], lastseen[p], pp, ex > tsv
      }

      span = "unknown"
      if (first_ts != "" && last_ts != "") {
        a = epoch(first_ts); b = epoch(last_ts)
        if (a >= 0 && b >= a) span = human(b - a)
      }
      printf "lines=%d\n", total + 0 > meta
      printf "distinct=%d\n", distinct + 0 > meta
      printf "first=%s\n", (first_ts == "" ? "unknown" : first_ts) > meta
      printf "last=%s\n", (last_ts == "" ? "unknown" : last_ts) > meta
      printf "span=%s\n", span > meta
    }
  ' "$infile" 2>/dev/null; then
    rm -f "$tsv" "$meta" "$sorted"
    return 1
  fi

  # Parsed rather than sourced: these values are derived from log content.
  while IFS='=' read -r key value; do
    case "$key" in
      lines)    lines=$value ;;
      distinct) distinct=$value ;;
      first)    first=$value ;;
      last)     last=$value ;;
      span)     span=$value ;;
    esac
  done < "$meta"

  sort -t "$TAB" -k1,1nr "$tsv" > "$sorted"

  {
    echo "Log pattern summary"
    echo "==================="
    echo "container    : $label"
    echo "source file  : $(basename "$infile")"
    echo "size         : $(du -h "$infile" 2>/dev/null | cut -f1 | tr -d ' ')"
    echo "lines        : $lines"
    echo "patterns     : $distinct"
    echo "log window   : $first -> $last ($span)"
    if [ -n "$LOG_SINCE" ]; then
      echo "collected    : --since $LOG_SINCE"
    else
      echo "collected    : full log retained by the node"
    fi
    echo ""
    echo "The window above is what this file covers, not the lifetime of the pod."
    echo "A container logging the same line continuously rotates its own earlier"
    echo "output, startup included, out of that window."
    echo ""
    echo "Patterns are the log lines with timestamps, UUIDs, addresses and numbers"
    echo "replaced by placeholders, so repetitions of one message collapse to one row."
    echo ""
    # 31 wide: kubectl --timestamps emits RFC3339 with nanoseconds, 30 characters.
    printf '%12s %7s  %-31s %-31s %s\n' "COUNT" "SHARE" "FIRST SEEN" "LAST SEEN" "PATTERN"
    awk -F "$TAB" -v total="$lines" '{
      pct = (total > 0) ? ($1 * 100.0 / total) : 0
      printf "%12d %6.1f%%  %-31s %-31s %s\n", $1, pct, $2, $3, substr($4, 1, 160)
    }' "$sorted"
    echo ""
    echo "First occurrence of the most frequent patterns, verbatim"
    echo "--------------------------------------------------------"
    head -n 10 "$sorted" | awk -F "$TAB" '{ printf "%s\n", $5 }'
  } > "$outfile"

  LOG_TOP_PCT=$(head -n 1 "$sorted" | awk -F "$TAB" -v total="$lines" '{ printf "%d", (total > 0) ? ($1 * 100 / total) : 0 }')
  LOG_TOP_PATTERN=$(head -n 1 "$sorted" | cut -f4 | cut -c1-140)
  LOG_WINDOW="$first -> $last ($span)"
  [ -n "$LOG_TOP_PCT" ] || LOG_TOP_PCT=0

  rm -f "$tsv" "$meta" "$sorted"
  return 0
}

# Write a pattern summary for a log long enough to need one, and record the
# flooded ones for collection-summary.txt.
maybe_summarize_log() {
  local logfile=$1 namespace=$2 label=$3
  local lines

  [ -s "$logfile" ] || return 0
  lines=$(wc -l < "$logfile" | tr -d ' ')
  [ "${lines:-0}" -ge "$LOG_PATTERN_MIN_LINES" ] || return 0

  summarize_log_patterns "$logfile" "${logfile%.log}.patterns.txt" "$label" || return 0
  ok "Pattern summary for $label ($lines lines, top pattern ${LOG_TOP_PCT}%)"

  # Reported, not counted as an issue: this is something the cluster is doing,
  # not something the collection failed to do, and that file is a failure log.
  if [ "$LOG_TOP_PCT" -ge "$FLOOD_PCT_THRESHOLD" ]; then
    info "Log flooding in $label: one pattern is ${LOG_TOP_PCT}% of $lines lines, window $LOG_WINDOW"
    FLOOD_ROWS+=("$(printf '%s/%s\n    %s lines, top pattern %s%%, window %s\n    pattern: %s' \
      "$namespace" "$label" "$lines" "$LOG_TOP_PCT" "$LOG_WINDOW" "$LOG_TOP_PATTERN")")
  fi
}

# Function to collect logs for a given namespace and output directory
collect_logs() {
  local NAMESPACE=$1
  local LOG_DIR=$2
  local LOGS_SUBDIR="$LOG_DIR/logs"
  mkdir -p "$LOGS_SUBDIR"

  local SINCE_ARGS=()
  [ -n "$LOG_SINCE" ] && SINCE_ARGS=(--since "$LOG_SINCE")
  
  task "Collecting pod information for namespace: $NAMESPACE"
  PODS=$(k8s_cmd get pods -n $NAMESPACE -o jsonpath='{.items[*].metadata.name}')
  
  if [ -z "$PODS" ]; then
    warn "No pods found in namespace: $NAMESPACE"
    LAST_POD_COUNT=0
    return
  fi
  
  LAST_POD_COUNT=$(echo $PODS | wc -w | tr -d ' ')
  ok "Found $LAST_POD_COUNT pods in namespace: $NAMESPACE"
  
  for POD in $PODS; do
    group "Pod: $POD"
    
    # Collect pod description
    DESCRIBE_FILE="$LOGS_SUBDIR/${POD}_describe.txt"
    run_cmd "pod description for $POD" "$DESCRIBE_FILE" k8s_cmd describe pod $POD -n $NAMESPACE
    
    # Get regular containers
    CONTAINERS=$(k8s_cmd get pod $POD -n $NAMESPACE -o jsonpath='{.spec.containers[*].name}')
    detail "Regular containers found: $(echo $CONTAINERS | wc -w | tr -d ' ')"
    
    # Get init containers
    INIT_CONTAINERS=$(k8s_cmd get pod $POD -n $NAMESPACE -o jsonpath='{.spec.initContainers[*].name}')
    detail "Init containers found: $(echo $INIT_CONTAINERS | wc -w | tr -d ' ')"
    
    # Collect logs for regular containers
    for CONTAINER in $CONTAINERS; do
      LOG_FILE="$LOGS_SUBDIR/${POD}_${CONTAINER}.log"
      if run_cmd "logs for container $CONTAINER (pod $POD)" "$LOG_FILE" k8s_cmd logs --timestamps "${SINCE_ARGS[@]}" $POD -c $CONTAINER -n $NAMESPACE; then
        maybe_summarize_log "$LOG_FILE" "$NAMESPACE" "$POD/$CONTAINER"
      fi
      collect_previous_log "$NAMESPACE" "$POD" "$CONTAINER" "$LOGS_SUBDIR/${POD}_${CONTAINER}_previous.log"
    done
    
    # Collect logs for init containers
    for CONTAINER in $INIT_CONTAINERS; do
      LOG_FILE="$LOGS_SUBDIR/${POD}_${CONTAINER}_init.log"
      if run_cmd "init container logs for $CONTAINER (pod $POD)" "$LOG_FILE" k8s_cmd logs --timestamps "${SINCE_ARGS[@]}" $POD -c $CONTAINER -n $NAMESPACE; then
        maybe_summarize_log "$LOG_FILE" "$NAMESPACE" "$POD/$CONTAINER (init)"
      fi
      collect_previous_log "$NAMESPACE" "$POD" "$CONTAINER" "$LOGS_SUBDIR/${POD}_${CONTAINER}_init_previous.log"
    done
  done
}

# Collect the previous container instance's logs (kubectl logs --previous).
# These only exist when a container has restarted, and are the key to diagnosing
# crash loops. Absence is normal, so we save the file only when it has content
# and never treat a missing previous log as a failure. --log-since is not
# applied here: the restart being investigated may predate the window, and a
# previous log is bounded by the restart in any case.
collect_previous_log() {
  local namespace=$1 pod=$2 container=$3 outfile=$4
  if k8s_cmd logs --timestamps --previous "$pod" -c "$container" -n "$namespace" > "$outfile" 2>/dev/null && [ -s "$outfile" ]; then
    ok "Previous (pre-restart) logs saved for container $container (pod $pod)"
  else
    rm -f "$outfile"
  fi
}

# PersistentVolumes are cluster-scoped, so "the PVs of a namespace" are the ones
# its claims are bound to. Collected as YAML for the same reason as the claims:
# the timestamps on the object are the evidence.
collect_bound_pvs() {
  local namespace=$1 outfile=$2
  local names name
  local pvs=()

  names=$(k8s_cmd -n "$namespace" get pvc -o jsonpath='{range .items[*]}{.spec.volumeName}{"\n"}{end}' 2>/dev/null)
  while IFS= read -r name; do
    [ -n "$name" ] && pvs+=("$name")
  done <<< "$names"

  # Written even when empty, matching the "No resources found" file kubectl
  # leaves behind for every other collection: a missing file reads as a
  # collection that failed, an empty one reads as a namespace with no volumes.
  if [ ${#pvs[@]} -eq 0 ]; then
    echo "No PersistentVolumes bound to claims in $namespace." > "$outfile"
    ok "Collected PersistentVolumes bound to $namespace claims (none)"
    return 0
  fi

  run_cmd "PersistentVolumes bound to $namespace claims (${#pvs[@]})" "$outfile" \
    k8s_cmd get pv "${pvs[@]}" -o yaml
}

# The object set collected for every namespace.
#
# Collecting a different set per namespace is what turns a support bundle into
# a round trip: a bundle holding the StatefulSets of one namespace and not
# another cannot answer where the Postgres replica count came from, and the
# question goes back to the customer. Namespace-specific resources are added by
# the caller on top of this; nothing is removed from it.
collect_namespace_objects() {
  local namespace=$1 log_dir=$2

  run_cmd "pod list" "$log_dir/pod-list_${namespace}.txt" \
    k8s_cmd -n "$namespace" get pods -o wide

  # The manifests as well as the listing: `describe` renders the status a pod is
  # in but drops the resource requests, volume definitions, node selectors and
  # tolerations that explain how it got there.
  run_cmd "all pod manifests" "$log_dir/pods_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get pods -o yaml

  run_cmd "all ConfigMaps" "$log_dir/configmaps_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get cm -o yaml
  collect_secrets "$namespace" "$log_dir" "$namespace"
  run_cmd "all Services" "$log_dir/services_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get svc -o yaml

  # Workload kinds are requested by fully qualified name throughout: a bare
  # plural resolves to whichever API group sorts first, and Volcano, Kruise and
  # others register `jobs` and `statefulsets` of their own.
  #
  # Managed fields carry the field manager that last set spec.replicas, which is
  # routinely the only record that a workload was scaled by hand rather than by
  # the operator that owns it.
  run_cmd "all Deployments" "$log_dir/deployments_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get deployments.apps -o yaml "${MANAGED_FIELDS_ARGS[@]}"
  run_cmd "all StatefulSets" "$log_dir/statefulsets_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get statefulsets.apps -o yaml "${MANAGED_FIELDS_ARGS[@]}"
  run_cmd "all DaemonSets" "$log_dir/daemonsets_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get daemonsets.apps -o yaml

  # Reconcilers and migrations run as Jobs, so a Job that never completed is
  # frequently the whole fault and leaves no Deployment behind to show it.
  run_cmd "all Jobs" "$log_dir/jobs_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get jobs.batch -o yaml
  run_cmd "all CronJobs" "$log_dir/cronjobs_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get cronjobs.batch -o yaml

  # Full YAML rather than a listing: creationTimestamp dates the volume, and an
  # AGE column has to be back-computed against a "now" the reader of the
  # archive does not have.
  run_cmd "all PersistentVolumeClaims" "$log_dir/pvcs_${namespace}.yaml" \
    k8s_cmd -n "$namespace" get pvc -o yaml
  collect_bound_pvs "$namespace" "$log_dir/pvs_${namespace}.yaml"

  # Fully qualified: a bare `routes` resolves to whichever API group sorts
  # first, which in knative-serving is serving.knative.dev, not OpenShift's.
  if [ "$KUBECTL_CMD" == "oc" ]; then
    run_cmd "all Routes (OpenShift)" "$log_dir/routes_${namespace}.yaml" \
      k8s_cmd -n "$namespace" get routes.route.openshift.io -o yaml
  else
    run_cmd "all Ingresses" "$log_dir/ingresses_${namespace}.yaml" \
      k8s_cmd -n "$namespace" get ingresses.networking.k8s.io -o yaml
  fi
}

# Record how far back the collected events actually reach.
#
# The API server expires events (one hour by default on Kubernetes, three on
# OpenShift), so a two-line events file means the rest aged out, not that the
# namespace was quiet. Without the horizon written down, the file reads as a
# history of the namespace instead of a snapshot of a short window.
record_event_horizon() {
  local namespace=$1 eventsfile=$2
  local stamps count oldest newest

  stamps=$(k8s_cmd -n "$namespace" get events \
    -o go-template='{{range .items}}{{if .firstTimestamp}}{{.firstTimestamp}}{{else if .eventTime}}{{.eventTime}}{{end}}{{"\n"}}{{end}}' \
    2>/dev/null | sed '/^$/d' | sort)

  if [ -z "$stamps" ]; then
    EVENT_ROWS+=("$(printf '%-24s %7s  %-28s %s' "$namespace" "0" "-" "-")")
    info "No events retained in $namespace"
    return 0
  fi

  count=$(printf '%s\n' "$stamps" | wc -l | tr -d ' ')
  oldest=$(printf '%s\n' "$stamps" | head -n 1)
  newest=$(printf '%s\n' "$stamps" | tail -n 1)

  EVENT_ROWS+=("$(printf '%-24s %7s  %-28s %s' "$namespace" "$count" "$oldest" "$newest")")
  info "Events retained in $namespace: $count, oldest $oldest"

  # The horizon also belongs in the events file itself, which is what gets
  # opened first and in isolation.
  if [ -f "$eventsfile" ]; then
    {
      echo ""
      echo "# -------------------------------------------------------------------"
      echo "# Event horizon: $count event(s) retained at collection time,"
      echo "# oldest $oldest, newest $newest."
      echo "# The API server expires events (1h by default on Kubernetes, 3h on"
      echo "# OpenShift). This file is a snapshot of what was still retained, not"
      echo "# a history of the namespace: anything older than the oldest entry"
      echo "# above was already gone and cannot be recovered from the cluster."
    } >> "$eventsfile"
  fi
}

# Fully-qualified names (plural.group) of every resource the server serves,
# loaded on first use.
API_RESOURCE_NAMES=""

# True when the cluster serves the given fully-qualified resource name.
resource_served() {
  local fqn=$1
  if [ -z "$API_RESOURCE_NAMES" ]; then
    API_RESOURCE_NAMES=$(k8s_cmd api-resources -o name 2>/dev/null)
  fi
  if [ -z "$API_RESOURCE_NAMES" ]; then
    # Discovery failed outright: probe the server directly.
    k8s_cmd get "$fqn" -o name >/dev/null 2>&1
    return $?
  fi
  grep -qxF "$fqn" <<< "$API_RESOURCE_NAMES"
}

# Print the first of the given resources the cluster serves.
first_served_resource() {
  local fqn
  for fqn in "$@"; do
    if resource_served "$fqn"; then
      echo "$fqn"
      return 0
    fi
  done
  return 1
}

# Function to dump scheduler resources
dump_scheduler_resource() {
  local resource_type=$1
  local resource_singular=$2
  local output_dir=$3
  
  if ! run_cmd "${resource_type} list" "${output_dir}/${resource_type}-list.txt" k8s_cmd get ${resource_type}; then
    return
  fi
  
  # Extract individual manifests
  detail "Extracting individual ${resource_type} manifests..."
  k8s_cmd get ${resource_type} --no-headers -o custom-columns=":metadata.name" 2>/dev/null | while read resource; do
    if [ -n "$resource" ]; then
      k8s_cmd get ${resource_type} "$resource" -o yaml > "${output_dir}/${resource_singular}_${resource}.yaml" 2>/dev/null
      detail "- Extracted ${resource_singular}: $resource"
    fi
  done
}

# Dump the first served resource among the candidates, given in order of
# preference. Usage: dump_scheduler_kind <singular> <output_dir> <fqn>...
dump_scheduler_kind() {
  local resource_singular=$1 output_dir=$2
  shift 2
  local resource_type
  if ! resource_type=$(first_served_resource "$@"); then
    skip "No ${resource_singular} resource served by this cluster (looked for: $*)"
    return
  fi
  dump_scheduler_resource "$resource_type" "$resource_singular" "$output_dir"
}

# Function to collect scheduler information
collect_scheduler_info() {
  local LOG_DIR=$1
  local SCHEDULER_DIR="$LOG_DIR/scheduler"
  mkdir -p "$SCHEDULER_DIR"
  
  group "Collecting Scheduler Resources"
  # Loaded here rather than on first use: dump_scheduler_kind reads it from a
  # subshell, where the assignment would be discarded after every lookup.
  [ -n "$API_RESOURCE_NAMES" ] || API_RESOURCE_NAMES=$(k8s_cmd api-resources -o name 2>/dev/null)
  # Run:AI 3.0 moved projects, departments and node pools to kai.resources, so
  # the 3.0 name is tried first. It has to win whenever it is served: 3.0 still
  # installs the nodepools.run.ai CRD, but leaves it empty.
  dump_scheduler_kind "project" "$SCHEDULER_DIR" projects.kai.resources projects.run.ai
  dump_scheduler_kind "queue" "$SCHEDULER_DIR" queues.scheduling.run.ai
  dump_scheduler_kind "nodepool" "$SCHEDULER_DIR" nodepools.kai.resources nodepools.run.ai
  dump_scheduler_kind "department" "$SCHEDULER_DIR" departments.kai.resources departments.scheduling.run.ai
  dump_scheduler_kind "accessrule" "$SCHEDULER_DIR" accessrules.run.ai
  dump_scheduler_kind "schedulingshard" "$SCHEDULER_DIR" schedulingshards.kai.scheduler schedulingshards.engine.run.ai
  dump_scheduler_kind "topology" "$SCHEDULER_DIR" topologies.kai.scheduler
  ok "Scheduler resources collection completed"
}

# ----------------------------------------------------------------------------
# Control-plane database snapshot (--collect-db-snapshot)
# ----------------------------------------------------------------------------
# Which tenants exist, which realms the identity manager believes in, and which
# realms Keycloak actually has. When those three disagree the symptom surfaces
# in the UI and the API while every object in the cluster looks healthy, so
# nothing else in this archive can show it.
#
# Off by default: it reads application data, which is a different kind of
# collection from reading Kubernetes objects.
DB_SNAPSHOT_TARGETS="tenants_manager.tenants identity_manager.realms keycloak.realm"

DB_POD=""
DB_CONTAINER=""
DB_USER="postgres"
DB_PASSWORD=""
DB_DEFAULT_DB="postgres"

# Read an environment variable out of a container spec, following a
# secretKeyRef when the value is not inline.
read_container_env() {
  local namespace=$1 pod=$2 container=$3 var=$4
  local value secret key

  value=$(k8s_cmd -n "$namespace" get pod "$pod" \
    -o "jsonpath={.spec.containers[?(@.name=='$container')].env[?(@.name=='$var')].value}" 2>/dev/null)
  if [ -n "$value" ]; then
    printf '%s' "$value"
    return 0
  fi

  secret=$(k8s_cmd -n "$namespace" get pod "$pod" \
    -o "jsonpath={.spec.containers[?(@.name=='$container')].env[?(@.name=='$var')].valueFrom.secretKeyRef.name}" 2>/dev/null)
  key=$(k8s_cmd -n "$namespace" get pod "$pod" \
    -o "jsonpath={.spec.containers[?(@.name=='$container')].env[?(@.name=='$var')].valueFrom.secretKeyRef.key}" 2>/dev/null)
  [ -n "$secret" ] && [ -n "$key" ] || return 1

  k8s_cmd -n "$namespace" get secret "$secret" -o "jsonpath={.data['$key']}" 2>/dev/null | base64 -d 2>/dev/null
}

# Run one SQL statement inside the Postgres pod.
#
# The session is forced read-only by the server, so a mistake in a statement
# cannot write.
#
# The credentials are resolved inside the container, because that is where they
# are: the Bitnami chart the backend ships mounts the password as a file and
# passes POSTGRES_PASSWORD_FILE rather than exporting the value, and the
# superuser has a password of its own. Resolving in-pod also keeps the password
# from leaving the pod at all. A password found outside — older charts that do
# export one — is piped in over stdin as a fallback, never passed as an
# argument, so it stays out of the local process table and the pod's.
db_psql() {
  local database=$1 psql_args=$2 sql=$3

  printf '%s' "$DB_PASSWORD" | k8s_cmd -n runai-backend exec -i "$DB_POD" -c "$DB_CONTAINER" -- sh -c '
    stdin_password=$(cat)

    # The superuser first: the three schemas are owned by different roles, and
    # a role that cannot read one of them reports it as absent rather than
    # forbidden.
    if [ -n "$POSTGRES_POSTGRES_PASSWORD_FILE" ] && [ -s "$POSTGRES_POSTGRES_PASSWORD_FILE" ]; then
      db_user=postgres
      PGPASSWORD=$(cat "$POSTGRES_POSTGRES_PASSWORD_FILE")
    elif [ -n "$POSTGRES_POSTGRES_PASSWORD" ]; then
      db_user=postgres
      PGPASSWORD=$POSTGRES_POSTGRES_PASSWORD
    elif [ -n "$POSTGRES_PASSWORD_FILE" ] && [ -s "$POSTGRES_PASSWORD_FILE" ]; then
      db_user=${POSTGRES_USER:-postgres}
      PGPASSWORD=$(cat "$POSTGRES_PASSWORD_FILE")
    elif [ -n "$POSTGRES_PASSWORD" ]; then
      db_user=${POSTGRES_USER:-postgres}
      PGPASSWORD=$POSTGRES_PASSWORD
    else
      db_user=$1
      PGPASSWORD=$stdin_password
    fi

    export PGPASSWORD
    export PGOPTIONS="-c default_transaction_read_only=on"
    exec psql -U "$db_user" -d "$2" -X -q -v ON_ERROR_STOP=1 -P pager=off "$3" -c "$4"
  ' sh "$DB_USER" "$database" "$psql_args" "$sql" 2>/dev/null
}

# The schemas are not all in the same database on every backend version, and
# the database name has changed between them, so it is resolved rather than
# assumed.
db_find_database_for_schema() {
  local schema=$1 db databases

  databases=$(db_psql "$DB_DEFAULT_DB" "-At" \
    "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY datname")

  for db in $databases; do
    if [ "$(db_psql "$db" "-At" "SELECT 1 FROM information_schema.schemata WHERE schema_name = '$schema' LIMIT 1")" = "1" ]; then
      printf '%s' "$db"
      return 0
    fi
  done
  return 1
}

# The statements, written out whether or not the snapshot succeeds, so an
# engineer working against an external or unreachable database can hand them
# over as-is instead of composing them again.
write_db_snapshot_queries() {
  cat > "$1" <<'EOF'
-- Read-only snapshot of the Run:AI control-plane tenant and realm state.
-- Safe to run against a live control plane: no statement writes.
--
-- The three tables answer one question between them — whether the tenant, the
-- identity manager's realm record and Keycloak's own realm still agree.

BEGIN READ ONLY;

SELECT * FROM tenants_manager.tenants;
SELECT * FROM identity_manager.realms;
SELECT * FROM keycloak.realm;

COMMIT;
EOF
}

collect_db_snapshot() {
  local log_dir=$1
  local out_dir="$log_dir/db-snapshot"
  local target schema table database cols col select_list excluded rows outfile
  local candidate DB_CONNECTED

  group "Collecting Control-Plane Database Snapshot (read-only)"
  mkdir -p "$out_dir"
  write_db_snapshot_queries "$out_dir/queries.sql"

  DB_POD=$(k8s_cmd -n runai-backend get pods -l app.kubernetes.io/name=postgresql \
    -o jsonpath='{.items[?(@.status.phase=="Running")].metadata.name}' 2>/dev/null | awk '{print $1}')
  if [ -z "$DB_POD" ]; then
    DB_POD=$(k8s_cmd -n runai-backend get pods --no-headers -o custom-columns=":metadata.name" 2>/dev/null \
      | grep -i -m1 'postgres')
  fi

  if [ -z "$DB_POD" ]; then
    warn "No Postgres pod found in runai-backend; database snapshot skipped"
    detail "An external database is configured, or it runs outside this namespace"
    {
      echo "The control-plane database snapshot was requested but not collected:"
      echo "no Postgres pod was found in the runai-backend namespace, which is"
      echo "what an externally managed database looks like from here."
      echo ""
      echo "Run the statements in queries.sql against that database and add the"
      echo "output to this archive."
    } > "$out_dir/NOT-COLLECTED.txt"
    return 1
  fi

  DB_CONTAINER=$(k8s_cmd -n runai-backend get pod "$DB_POD" \
    -o jsonpath='{range .spec.containers[*]}{.name}{"\n"}{end}' 2>/dev/null | grep -i -m1 'postgres')
  [ -n "$DB_CONTAINER" ] || DB_CONTAINER=$(k8s_cmd -n runai-backend get pod "$DB_POD" \
    -o jsonpath='{.spec.containers[0].name}' 2>/dev/null)

  info "Postgres pod: $DB_POD (container $DB_CONTAINER)"

  DB_USER=$(read_container_env runai-backend "$DB_POD" "$DB_CONTAINER" POSTGRES_USER)
  [ -n "$DB_USER" ] || DB_USER=$(read_container_env runai-backend "$DB_POD" "$DB_CONTAINER" POSTGRESQL_USERNAME)
  [ -n "$DB_USER" ] || DB_USER="postgres"

  DB_PASSWORD=$(read_container_env runai-backend "$DB_POD" "$DB_CONTAINER" POSTGRES_PASSWORD)
  [ -n "$DB_PASSWORD" ] || DB_PASSWORD=$(read_container_env runai-backend "$DB_POD" "$DB_CONTAINER" POSTGRESQL_PASSWORD)
  if [ -z "$DB_PASSWORD" ]; then
    DB_PASSWORD=$(k8s_cmd -n runai-backend get secret runai-backend-postgresql \
      -o 'jsonpath={.data.postgres-password}' 2>/dev/null | base64 -d 2>/dev/null)
  fi

  # The env var naming the database differs per chart (POSTGRES_DB,
  # POSTGRES_DATABASE, POSTGRESQL_DATABASE), and the connection only needs a
  # database that exists — the schemas are located separately below — so the
  # candidates are tried in turn rather than relying on one name.
  DB_CONNECTED=false
  for candidate in \
    "$(read_container_env runai-backend "$DB_POD" "$DB_CONTAINER" POSTGRES_DB)" \
    "$(read_container_env runai-backend "$DB_POD" "$DB_CONTAINER" POSTGRES_DATABASE)" \
    "$(read_container_env runai-backend "$DB_POD" "$DB_CONTAINER" POSTGRESQL_DATABASE)" \
    postgres backend; do
    [ -n "$candidate" ] || continue
    if [ "$(db_psql "$candidate" "-At" "SELECT 1")" = "1" ]; then
      DB_DEFAULT_DB="$candidate"
      DB_CONNECTED=true
      break
    fi
  done

  if [ "$DB_CONNECTED" != true ]; then
    err "Could not run a query in $DB_POD; database snapshot skipped"
    detail "Check that the pod is running, exec is permitted, and psql is on its PATH"
    {
      echo "The control-plane database snapshot was requested but not collected:"
      echo "the test query failed in pod $DB_POD (container $DB_CONTAINER)."
      echo ""
      echo "Likely causes: the pod is not running, the current credentials do not"
      echo "allow exec into it, psql is not on the container's PATH, or the"
      echo "database password could not be resolved."
      echo ""
      echo "Run the statements in queries.sql against the database and add the"
      echo "output to this archive."
    } > "$out_dir/NOT-COLLECTED.txt"
    return 1
  fi
  info "Connected to database '$DB_DEFAULT_DB'"

  for target in $DB_SNAPSHOT_TARGETS; do
    schema=${target%%.*}
    table=${target##*.}

    if ! database=$(db_find_database_for_schema "$schema"); then
      warn "Schema '$schema' not found in any database; skipping $target"
      continue
    fi

    cols=$(db_psql "$database" "-At" \
      "SELECT column_name FROM information_schema.columns WHERE table_schema = '$schema' AND table_name = '$table' ORDER BY ordinal_position")
    if [ -z "$cols" ]; then
      warn "Table '$target' not found in database '$database'; skipping"
      continue
    fi

    # Columns are named explicitly rather than selected with *, so a column
    # whose name says it holds a credential can be left out by default.
    select_list=""
    excluded=""
    while IFS= read -r col; do
      [ -n "$col" ] || continue
      if [ "$INCLUDE_SENSITIVE_DATA" != true ] && key_name_is_sensitive "$col"; then
        excluded="$excluded $col"
        continue
      fi
      select_list="$select_list${select_list:+, }\"$col\""
    done <<< "$cols"

    if [ -z "$select_list" ]; then
      warn "Every column of $target was withheld as credential-like; skipping"
      continue
    fi

    rows=$(db_psql "$database" "-At" "SELECT count(*) FROM \"$schema\".\"$table\"")
    outfile="$out_dir/${schema}.${table}.txt"

    {
      echo "Read-only snapshot of ${schema}.${table}"
      echo "================================================================"
      echo "database    : $database"
      echo "pod         : $DB_POD (container $DB_CONTAINER)"
      echo "collected   : $(date)"
      echo "rows        : ${rows:-unknown}"
      echo "session     : default_transaction_read_only=on"
      if [ -n "$excluded" ]; then
        echo "withheld    :$excluded"
        echo "              (column names look credential-like; --include-sensitive-data keeps them)"
      fi
      echo ""
      db_psql "$database" "-x" "SELECT $select_list FROM \"$schema\".\"$table\""
    } > "$outfile"

    if [ -s "$outfile" ]; then
      ok "Collected $target from database '$database' (${rows:-?} row(s))"
    else
      err "Failed to collect $target"
    fi
  done

  DB_PASSWORD=""
}

banner

if [ "$INCLUDE_SENSITIVE_DATA" = true ]; then
  warn "Sensitive-data collection enabled: full Secret data, unredacted Helm values and the"
  warn "rendered Helm manifest with Secret data intact will be archived."
  warn "Review the archive carefully before sharing it."
else
  info "Safe collection mode: Secret values withheld, in Kubernetes objects and in the rendered"
  info "Helm manifest alike; Helm values kept with sensitive keys redacted."
fi

# Detect cluster type and set appropriate command
detect_openshift

# Check for required tools
section "Checking Prerequisites"
ok "Kubernetes CLI: $KUBECTL_CMD"
check_command "helm"
ok "All required tools are available"

# Probed once rather than per-collection: a client without the flag would fail
# every workload object fetch that asked for it.
if k8s_cmd get --help 2>&1 | grep -q -- '--show-managed-fields'; then
  MANAGED_FIELDS_ARGS=(--show-managed-fields)
  ok "Managed fields will be kept on Deployments and StatefulSets"
else
  warn "$KUBECTL_CMD does not support --show-managed-fields; field managers will be absent"
fi

if [ -n "$LOG_SINCE" ]; then
  info "Container logs limited to the last $LOG_SINCE (previous logs collected in full)"
fi

if [ "$COLLECT_DB_SNAPSHOT" = true ]; then
  warn "Control-plane database snapshot enabled: read-only SELECTs will run in the backend Postgres pod."
fi

# Namespaces to check
NAMESPACES=("runai-backend" "runai" "knative-serving" "knative-operator" "runai-reservation")

# Some installs name the Knative operator namespace 'knativeoperator' (no hyphen).
# If the canonical name is absent, fall back to whatever knative*operator
# namespace actually exists so it isn't silently skipped.
if ! k8s_cmd get namespace knative-operator >/dev/null 2>&1; then
  ALT_KNATIVE_OP=$(k8s_cmd get ns -o name 2>/dev/null | sed 's|namespace/||' | grep -iE '^knative-?operator$' | head -n1)
  if [ -n "$ALT_KNATIVE_OP" ] && [ "$ALT_KNATIVE_OP" != "knative-operator" ]; then
    info "knative-operator namespace not found; using detected namespace '$ALT_KNATIVE_OP'"
    NAMESPACES=("${NAMESPACES[@]/knative-operator/$ALT_KNATIVE_OP}")
  fi
fi

section "Extracting Cluster Information"
CLUSTER_URL=$(k8s_cmd -n runai get runaiconfig runai -o jsonpath='{.spec.__internal.global.clusterURL}' 2>/dev/null)
CP_URL=$(k8s_cmd -n runai get runaiconfig runai -o jsonpath='{.spec.__internal.global.controlPlane.url}' 2>/dev/null)

if [ -z "$CLUSTER_URL" ]; then
  warn "Could not extract Cluster URL"
  CLUSTER_URL="unknown"
fi

if [ -z "$CP_URL" ]; then
  warn "Could not extract Control Plane URL"
  CP_URL="unknown"
fi

CP_NAME_CLEAN=$(echo "$CP_URL" | sed 's/https:\/\///; s/\./-/g')

info "Cluster URL:                 $CLUSTER_URL"
info "Control Plane URL:           $CP_URL"
info "Control Plane Name (cleaned): $CP_NAME_CLEAN"

TIMESTAMP=$(date +%d-%m-%Y_%H-%M)

# Everything is collected into one directory that this run creates, and only
# that directory is archived and removed at the end. Namespace folders must not
# be written straight into the working directory: a path already named after a
# namespace (a 'runai' CLI binary, say) takes the place of the collection, and
# the cleanup at the end would delete it.
RUN_NAME="$CP_NAME_CLEAN-runai-log-collector-output-$TIMESTAMP"
RUN_SUFFIX=1
while [ -e "./$RUN_NAME" ] || [ -e "./$RUN_NAME.tar.gz" ]; do
  # The timestamp is minute-granular, so a second run within the same minute
  # needs a name of its own.
  RUN_NAME="$CP_NAME_CLEAN-runai-log-collector-output-${TIMESTAMP}_$RUN_SUFFIX"
  RUN_SUFFIX=$((RUN_SUFFIX + 1))
done
RUN_DIR="./$RUN_NAME"
LOG_ARCHIVE_NAME="$RUN_NAME.tar.gz"

# Plain mkdir: the loop above established the path is free, so a failure here is
# a real one (no write permission, read-only filesystem) and has to stop the run
# rather than let it produce an archive of nothing.
if ! mkdir "$RUN_DIR" 2>/dev/null; then
  err "Could not create the collection directory '$RUN_DIR'"
  detail "Check that you have write permission in $(pwd)"
  exit 1
fi

COLLECTED_LOG_DIRS=()
SUMMARY_ROWS=()
SKIPPED_NS=()
EVENT_ROWS=()
FLOOD_ROWS=()

info "Collection directory:        $RUN_DIR"

for NAMESPACE in "${NAMESPACES[@]}"; do
  ns_header "$NAMESPACE"
  
  # Check namespace existence before any operations
  task "Checking if namespace '$NAMESPACE' exists..."
  k8s_cmd get namespace "$NAMESPACE" >/dev/null 2>&1
  if [ $? -ne 0 ]; then
    skip "Namespace '$NAMESPACE' does not exist. Skipping."
    SKIPPED_NS+=("$NAMESPACE")
    continue
  fi

  ok "Namespace '$NAMESPACE' exists. Starting log collection..."
  
  LOG_DIR="$RUN_DIR/$NAMESPACE"
  mkdir -p "$LOG_DIR"
  SCRIPT_LOG="$LOG_DIR/collection-failures.txt"
  SCRIPT_LOG_FAILURES=0
  COLLECTED_LOG_DIRS+=("$LOG_DIR")
  
  info "Log directory: $LOG_DIR"
  info "Failure log:   $SCRIPT_LOG"

  # Initialize the failure log. Only failed commands (with their stderr) and
  # warnings are recorded here, so the file stays short and actionable.
  {
    echo "=== Failure log for namespace '$NAMESPACE' ==="
    echo "Started:            $(date)"
    echo "Cluster URL:        $CLUSTER_URL"
    echo "Control Plane URL:  $CP_URL"
    echo ""
    echo "Only failed commands and warnings are listed below."
    echo "------------------------------------------------------------"
  } > "$SCRIPT_LOG"

  # Collect logs into logs subdirectory
  group "Collecting Pod Logs"
  collect_logs "$NAMESPACE" "$LOG_DIR"

  # Collect namespace events for every namespace. Events surface OOMKills, probe
  # failures, scheduling problems and image-pull errors — frequently the root
  # cause behind container restarts.
  group "Collecting Namespace Events"
  run_cmd "namespace events" "$LOG_DIR/events_${NAMESPACE}.txt" k8s_cmd -n "$NAMESPACE" get events --sort-by=.lastTimestamp
  record_event_horizon "$NAMESPACE" "$LOG_DIR/events_${NAMESPACE}.txt"

  # The same object set for every namespace, so no namespace is missing what
  # another one has.
  group "Collecting Namespace Objects"
  collect_namespace_objects "$NAMESPACE" "$LOG_DIR"

  # Collect extra info per namespace
  group "Collecting Additional Information"
  if [ "$NAMESPACE" == "runai" ]; then
    run_cmd "Helm releases list" "$LOG_DIR/helm-releases-list.txt" helm ls -A
    collect_helm_release "runai" "runai-cluster" "$LOG_DIR"
    run_cmd "node list" "$LOG_DIR/node-list.txt" k8s_cmd get nodes -o wide
    run_cmd "detailed node information" "$LOG_DIR/node-list-detailed.txt" k8s_cmd get nodes "-o=custom-columns=NAME:.metadata.name,CPUs:.status.capacity.cpu,RAM:.status.capacity.memory,GPU-cap:.status.capacity.nvidia\.com\/gpu,GPU-aloc:.status.allocatable.nvidia\.com\/gpu,GPU-type:.metadata.labels.nvidia\.com\/gpu\.product,OS:.status.nodeInfo.osImage,K8S:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion"
    # Every object of the kind rather than the one expected name, for the same
    # reason as the KnativeServing CR: a cluster whose object is named something
    # else is reported by the file instead of by a failed lookup. `configs` is
    # qualified because the plural is generic enough to belong to anything.
    run_cmd "RunAI config" "$LOG_DIR/runaiconfigs_runai.yaml" \
      k8s_cmd -n runai get runaiconfig -o yaml
    # Run:AI 3.0 replaced configs.engine.run.ai with the cluster-scoped
    # configs.kai.scheduler.
    if resource_served configs.kai.scheduler; then
      run_cmd "KAI scheduler config" "$LOG_DIR/configs.kai.scheduler.yaml" \
        k8s_cmd get configs.kai.scheduler -o yaml
    else
      run_cmd "engine config" "$LOG_DIR/configs.engine.run.ai_runai.yaml" \
        k8s_cmd -n runai get configs.engine.run.ai -o yaml
    fi

    # Collect scheduler info for runai namespace
    collect_scheduler_info "$LOG_DIR"

  elif [ "$NAMESPACE" == "runai-backend" ]; then
    collect_helm_release "runai-backend" "runai-backend" "$LOG_DIR"

    task "Collecting IDP settings from RunAI API..."
    # Check if curl and jq are available
    if command -v curl &> /dev/null && command -v jq &> /dev/null; then
      # Get admin credentials and control plane URL
      RUNAI_USERNAME=$(k8s_cmd get cm runai-backend-tenants-manager -n runai-backend -o jsonpath='{.data.ADMIN_USERNAME}' 2>/dev/null)
      RUNAI_PASSWORD=$(read_admin_password)
      RUNAI_CTRL_PLANE=$(k8s_cmd get cm runai-backend-tenants-manager -n runai-backend -o jsonpath='{.data.AUTH_SERVICE_URL}' 2>/dev/null)

      # Report each missing field so a failure here is distinguishable from an
      # environment that simply has no control-plane credentials.
      [ -z "$RUNAI_USERNAME" ] && warn "ADMIN_USERNAME not found in cm/runai-backend-tenants-manager"
      [ -z "$RUNAI_CTRL_PLANE" ] && warn "AUTH_SERVICE_URL not found in cm/runai-backend-tenants-manager"
      [ -z "$RUNAI_PASSWORD" ] && warn "ADMIN_PASSWORD not found in any known Secret ($ADMIN_PASSWORD_SOURCES)"

      if [ -n "$RUNAI_USERNAME" ] && [ -n "$RUNAI_PASSWORD" ] && [ -n "$RUNAI_CTRL_PLANE" ]; then
        info "Retrieved RunAI credentials and control plane URL"

        # Get authentication token
        RUNAI_TOKEN=$(curl -s -X POST "$RUNAI_CTRL_PLANE/api/v1/token" \
          --header 'Accept: */*' \
          --header 'Content-Type: application/json' \
          --data-raw "{\"grantType\": \"password\", \"clientID\": \"cli\", \"username\": \"$RUNAI_USERNAME\", \"password\": \"$RUNAI_PASSWORD\"}" 2>/dev/null | jq -r .accessToken)

        if [ -n "$RUNAI_TOKEN" ] && [ "$RUNAI_TOKEN" != "null" ]; then
          ok "Successfully obtained API token"

          # Get IDP settings with HTTP status code
          HTTP_RESPONSE=$(curl -s -w "\n%{http_code}" "$RUNAI_CTRL_PLANE/api/v1/idps" \
            -H 'Accept: application/json, text/plain, */*' \
            -H "Authorization: Bearer $RUNAI_TOKEN" 2>/dev/null)

          HTTP_BODY=$(echo "$HTTP_RESPONSE" | sed '$d')
          HTTP_CODE=$(echo "$HTTP_RESPONSE" | tail -n1)

          if [ "$HTTP_CODE" -eq 200 ] || [ "$HTTP_CODE" -eq 201 ]; then
            # Check if response is valid JSON and not empty
            if echo "$HTTP_BODY" | jq empty 2>/dev/null; then
              # Check if it's an empty array or has content
              IDP_COUNT=$(echo "$HTTP_BODY" | jq 'length' 2>/dev/null)

              if [ "$IDP_COUNT" -eq 0 ]; then
                info "No IDP integration configured (empty response)"
                echo "$HTTP_BODY" > "$LOG_DIR/api-idp-settings.json"
                ok "Empty IDP settings saved to api-idp-settings.json"
              else
                echo "$HTTP_BODY" > "$LOG_DIR/api-idp-settings.json"
                ok "IDP settings saved to api-idp-settings.json (found $IDP_COUNT IDP configuration(s))"
              fi
            else
              warn "Received invalid JSON response from IDP API"
              echo "$HTTP_BODY" > "$LOG_DIR/api-idp-settings-error.txt"
              detail "Error response saved to api-idp-settings-error.txt"
            fi
          else
            warn "Failed to retrieve IDP settings (HTTP $HTTP_CODE)"
            echo "$HTTP_BODY" > "$LOG_DIR/api-idp-settings-error.txt"
            detail "Error response saved to api-idp-settings-error.txt"
          fi

          # Get Clusters information
          task "Collecting Clusters information from RunAI API..."
          HTTP_RESPONSE=$(curl -s -w "\n%{http_code}" "$RUNAI_CTRL_PLANE/api/v1/clusters" \
            -H 'Accept: application/json, text/plain, */*' \
            -H "Authorization: Bearer $RUNAI_TOKEN" 2>/dev/null)

          HTTP_BODY=$(echo "$HTTP_RESPONSE" | sed '$d')
          HTTP_CODE=$(echo "$HTTP_RESPONSE" | tail -n1)

          if [ "$HTTP_CODE" -eq 200 ] || [ "$HTTP_CODE" -eq 201 ]; then
            if echo "$HTTP_BODY" | jq empty 2>/dev/null; then
              echo "$HTTP_BODY" > "$LOG_DIR/api-clusters.json"
              CLUSTER_COUNT=$(echo "$HTTP_BODY" | jq 'length' 2>/dev/null)
              if [ -n "$CLUSTER_COUNT" ]; then
                ok "Clusters information saved to api-clusters.json (found $CLUSTER_COUNT cluster(s))"
              else
                ok "Clusters information saved to api-clusters.json"
              fi
            else
              warn "Received invalid JSON response from Clusters API"
              echo "$HTTP_BODY" > "$LOG_DIR/api-clusters-error.txt"
            fi
          else
            warn "Failed to retrieve Clusters information (HTTP $HTTP_CODE)"
            echo "$HTTP_BODY" > "$LOG_DIR/api-clusters-error.txt"
          fi

          # Get Tenants information
          task "Collecting Tenants information from RunAI API..."
          HTTP_RESPONSE=$(curl -s -w "\n%{http_code}" "$RUNAI_CTRL_PLANE/api/v1/tenants" \
            -H 'Accept: application/json, text/plain, */*' \
            -H "Authorization: Bearer $RUNAI_TOKEN" 2>/dev/null)

          HTTP_BODY=$(echo "$HTTP_RESPONSE" | sed '$d')
          HTTP_CODE=$(echo "$HTTP_RESPONSE" | tail -n1)

          if [ "$HTTP_CODE" -eq 200 ] || [ "$HTTP_CODE" -eq 201 ]; then
            if echo "$HTTP_BODY" | jq empty 2>/dev/null; then
              echo "$HTTP_BODY" > "$LOG_DIR/api-tenants.json"
              TENANT_COUNT=$(echo "$HTTP_BODY" | jq 'length' 2>/dev/null)
              if [ -n "$TENANT_COUNT" ]; then
                ok "Tenants information saved to api-tenants.json (found $TENANT_COUNT tenant(s))"
              else
                ok "Tenants information saved to api-tenants.json"
              fi
            else
              warn "Received invalid JSON response from Tenants API"
              echo "$HTTP_BODY" > "$LOG_DIR/api-tenants-error.txt"
            fi
          else
            warn "Failed to retrieve Tenants information (HTTP $HTTP_CODE)"
            echo "$HTTP_BODY" > "$LOG_DIR/api-tenants-error.txt"
          fi

          # Get K8s Settings information
          task "Collecting K8s Settings from RunAI API..."
          HTTP_RESPONSE=$(curl -s -w "\n%{http_code}" "$RUNAI_CTRL_PLANE/v1/k8s/setting" \
            -H 'Accept: application/json, text/plain, */*' \
            -H "Authorization: Bearer $RUNAI_TOKEN" 2>/dev/null)

          HTTP_BODY=$(echo "$HTTP_RESPONSE" | sed '$d')
          HTTP_CODE=$(echo "$HTTP_RESPONSE" | tail -n1)

          if [ "$HTTP_CODE" -eq 200 ] || [ "$HTTP_CODE" -eq 201 ]; then
            if echo "$HTTP_BODY" | jq empty 2>/dev/null; then
              echo "$HTTP_BODY" > "$LOG_DIR/api-k8s-settings.json"
              SETTING_COUNT=$(echo "$HTTP_BODY" | jq 'length' 2>/dev/null)
              if [ -n "$SETTING_COUNT" ]; then
                ok "K8s Settings saved to api-k8s-settings.json (found $SETTING_COUNT setting(s))"
              else
                ok "K8s Settings saved to api-k8s-settings.json"
              fi
            else
              warn "Received invalid JSON response from K8s Settings API"
              echo "$HTTP_BODY" > "$LOG_DIR/api-k8s-settings-error.txt"
            fi
          else
            warn "Failed to retrieve K8s Settings (HTTP $HTTP_CODE)"
            echo "$HTTP_BODY" > "$LOG_DIR/api-k8s-settings-error.txt"
          fi

        else
          warn "Failed to obtain API token"
        fi
      else
        warn "Could not retrieve RunAI credentials or control plane URL"
      fi
    else
      warn "curl or jq not available, skipping API data collection"
    fi

    if [ "$COLLECT_DB_SNAPSHOT" = true ]; then
      collect_db_snapshot "$LOG_DIR"
    fi

  elif [ "$NAMESPACE" == "knative-serving" ]; then
    # All KnativeServing CRs in the namespace rather than the one named
    # knative-serving: the install is expected to have exactly one, and asking
    # for every one of them reports an install that named it something else or
    # has two of them instead of failing and saying the object does not exist.
    run_cmd "KnativeServing objects" "$LOG_DIR/knativeservings_knative-serving.yaml" \
      k8s_cmd -n knative-serving get knativeserving -o yaml

    # Qualified by API group, because the base object set puts core Services and
    # OpenShift Routes in this same folder: services_knative-serving.yaml and
    # services.serving.knative.dev_knative-serving.yaml are different kinds, and
    # a name that does not say which group is a trap in exactly this namespace.
    run_cmd "Knative Services" "$LOG_DIR/services.serving.knative.dev_knative-serving.yaml" \
      k8s_cmd -n knative-serving get services.serving.knative.dev -o yaml
    run_cmd "Knative Revisions" "$LOG_DIR/revisions.serving.knative.dev_knative-serving.yaml" \
      k8s_cmd -n knative-serving get revisions.serving.knative.dev -o yaml
    run_cmd "Knative Routes" "$LOG_DIR/routes.serving.knative.dev_knative-serving.yaml" \
      k8s_cmd -n knative-serving get routes.serving.knative.dev -o yaml
    run_cmd "Knative Configurations" "$LOG_DIR/configurations.serving.knative.dev_knative-serving.yaml" \
      k8s_cmd -n knative-serving get configurations.serving.knative.dev -o yaml
    run_cmd "Knative DomainMappings" "$LOG_DIR/domainmappings.serving.knative.dev_knative-serving.yaml" \
      k8s_cmd -n knative-serving get domainmappings.serving.knative.dev -o yaml

    task "Collecting Knative Webhook Configurations..."
    # Get mutating webhook configurations with knative in the name
    MUTATING_WEBHOOKS=$(k8s_cmd get mutatingwebhookconfigurations -o name 2>/dev/null | grep -i knative)
    if [ -n "$MUTATING_WEBHOOKS" ]; then
      echo "$MUTATING_WEBHOOKS" | while read webhook; do
        k8s_cmd get "$webhook" -o yaml >> "$LOG_DIR/mutatingwebhookconfigurations_knative.yaml" 2>/dev/null
        echo "---" >> "$LOG_DIR/mutatingwebhookconfigurations_knative.yaml"
      done
      ok "Mutating Webhook Configurations saved"
    else
      warn "No Knative Mutating Webhook Configurations found"
    fi

    # Get validating webhook configurations with knative in the name
    VALIDATING_WEBHOOKS=$(k8s_cmd get validatingwebhookconfigurations -o name 2>/dev/null | grep -i knative)
    if [ -n "$VALIDATING_WEBHOOKS" ]; then
      echo "$VALIDATING_WEBHOOKS" | while read webhook; do
        k8s_cmd get "$webhook" -o yaml >> "$LOG_DIR/validatingwebhookconfigurations_knative.yaml" 2>/dev/null
        echo "---" >> "$LOG_DIR/validatingwebhookconfigurations_knative.yaml"
      done
      ok "Validating Webhook Configurations saved"
    else
      warn "No Knative Validating Webhook Configurations found"
    fi
  fi

  # Finalize the failure log for this namespace.
  NS_FAILS=$SCRIPT_LOG_FAILURES
  if [ "$NS_FAILS" -eq 0 ]; then
    echo "" >> "$SCRIPT_LOG"
    echo "No failures or warnings recorded — all data collected successfully." >> "$SCRIPT_LOG"
  fi
  echo "Finished: $(date)" >> "$SCRIPT_LOG"
  SCRIPT_LOG=""  # stop routing warnings/errors to this file

  # Record stats for the top-level collection summary.
  POD_LIST="$LOG_DIR/pod-list_${NAMESPACE}.txt"
  NS_RESTARTS=0
  if [ -f "$POD_LIST" ]; then
    NS_RESTARTS=$(awk 'NR>1 {s += ($4 + 0)} END {print s + 0}' "$POD_LIST" 2>/dev/null)
  fi
  SUMMARY_ROWS+=("$(printf '%-22s %6s %10s %8s' "$NAMESPACE" "${LAST_POD_COUNT:-0}" "$NS_RESTARTS" "$NS_FAILS")")

  ok "Completed processing namespace: $NAMESPACE"
  if [ "$NS_FAILS" -eq 0 ]; then
    info "No failures recorded (see $LOG_DIR/collection-failures.txt)"
  else
    warn "$NS_FAILS issue(s) recorded — see $LOG_DIR/collection-failures.txt"
  fi
done

if [ ${#COLLECTED_LOG_DIRS[@]} -eq 0 ]; then
  section "No Data Collected"
  warn "No namespaces were found. No archive was created."
  rmdir "$RUN_DIR" 2>/dev/null
  exit 0
fi

section "Collection Summary"
SUMMARY_FILE="$RUN_DIR/collection-summary.txt"
{
  echo "Run:AI Cluster Log Collector — Collection Summary"
  echo "=================================================="
  echo "Tool version:       $VERSION"
  echo "Generated:          $(date)"
  echo "Cluster URL:        $CLUSTER_URL"
  echo "Control Plane URL:  $CP_URL"
  echo "Cluster CLI:        $KUBECTL_CMD"
  if [ -n "$LOG_SINCE" ]; then
    echo "Log window:         --since $LOG_SINCE (previous logs collected in full)"
  else
    echo "Log window:         full log retained by each node"
  fi
  echo ""
  printf '%-22s %6s %10s %8s\n' "NAMESPACE" "PODS" "RESTARTS" "ISSUES"
  printf '%-22s %6s %10s %8s\n' "----------------------" "------" "----------" "--------"
  for row in "${SUMMARY_ROWS[@]}"; do
    echo "$row"
  done
  echo ""
  if [ ${#SKIPPED_NS[@]} -gt 0 ]; then
    echo "Skipped namespaces (not present): ${SKIPPED_NS[*]}"
  else
    echo "Skipped namespaces (not present): none"
  fi

  # The event horizon makes the difference between "nothing happened" and
  # "the API server already discarded it" readable from the summary alone.
  echo ""
  echo "Event horizon"
  echo "-------------"
  printf '%-24s %7s  %-28s %s\n' "NAMESPACE" "EVENTS" "OLDEST RETAINED" "NEWEST"
  printf '%-24s %7s  %-28s %s\n' "------------------------" "-------" "----------------------------" "------"
  for row in "${EVENT_ROWS[@]}"; do
    echo "$row"
  done
  echo ""
  echo "  Events expire from the API server (1h by default on Kubernetes, 3h on"
  echo "  OpenShift). Each events_<namespace>.txt is a snapshot of what was still"
  echo "  retained at the time above, not a history: anything older than the"
  echo "  OLDEST RETAINED column was already gone and cannot be recovered."

  echo ""
  echo "Flooded container logs"
  echo "----------------------"
  if [ ${#FLOOD_ROWS[@]} -gt 0 ]; then
    echo "One repeated message accounts for at least ${FLOOD_PCT_THRESHOLD}% of these logs. A"
    echo "container that logs this way rotates its own earlier output off the node,"
    echo "so the window below is all that survives — the startup sequence is gone."
    echo ""
    for row in "${FLOOD_ROWS[@]}"; do
      printf '%s\n' "$row"
    done
  else
    echo "None: no collected log was dominated by a single repeated message."
  fi

  echo ""
  echo "Notes:"
  echo "  - RESTARTS is the sum of container restarts across all pods in the namespace."
  echo "  - ISSUES is the number of failed commands/warnings; details in <namespace>/collection-failures.txt."
  echo "  - Previous (pre-restart) container logs, when a container had restarted,"
  echo "    are saved alongside current logs as *_previous.log."
  echo "  - Logs of $LOG_PATTERN_MIN_LINES lines or more have a *.patterns.txt beside them: the"
  echo "    distinct messages they contain, with counts and first-seen timestamps."
} > "$SUMMARY_FILE"

# Echo the summary to the terminal as well.
cat "$SUMMARY_FILE"

section "Creating Combined Archive"
info "Archive name: $LOG_ARCHIVE_NAME"
info "Including ${#COLLECTED_LOG_DIRS[@]} namespace folder(s) + collection-summary.txt:"
for dir in "${COLLECTED_LOG_DIRS[@]}"; do
  detail "- $(basename "$dir")"
done

task "Calculating total size..."
du -chs "$RUN_DIR"

task "Creating tar archive..."
if ! tar czf "$LOG_ARCHIVE_NAME" "$RUN_NAME"; then
  err "Failed to create the archive"
  detail "The collected logs are preserved in $RUN_DIR"
  exit 1
fi
ok "Archive created"

task "Archive details:"
ls -lah "$LOG_ARCHIVE_NAME"

# Safe to remove outright: this run created the directory, and everything in it
# is in the archive.
task "Cleaning up temporary files..."
rm -rf "$RUN_DIR"
ok "Temporary files removed"

section "Done"
echo "${C_BOLD}${C_GREEN}🎉 All namespaces processed successfully!${C_RESET}"
echo "${C_BOLD}📦 Combined archive: ${C_GREEN}$LOG_ARCHIVE_NAME${C_RESET}"
