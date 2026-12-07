#!/usr/bin/env bash
#
# index-charts.sh - local alternative to the Jenkinsfile "Package and index charts" flow.
#
# Packages Helm charts from ./charts and uploads the resulting .tgz files to a Nexus
# Helm repository (hosted). Mirrors the Jenkins behaviour:
#   - default mode : charts changed in the diff against a base ref (default HEAD~1)
#   - --all        : every chart in ./charts
#   - --chart NAME : explicit chart(s), repeatable
#
# Credentials are read from NEXUS_USERNAME / NEXUS_PASSWORD (never passed on the
# command line, so they do not leak into the process list or shell history).
# If unset, you are prompted interactively.
#
# Compatible with bash 3.2 (macOS default).

set -euo pipefail

# ----------------------------------------------------------------------------
# Defaults
# ----------------------------------------------------------------------------
NEXUS_BASE_URL="${NEXUS_BASE_URL:-https://repository.folio.org/repository}"
HELM_NEXUS_REPOSITORY="${HELM_NEXUS_REPOSITORY:-folio-helm-v2}"
DIFF_BASE="HEAD~1"
INDEX_ALL=false
MGR_ONLY=false
DRY_RUN=false
ASSUME_YES=false
CHARTS_DIR="charts"
EXPLICIT_CHARTS=()

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Package Helm charts and upload them to a Nexus Helm repository.

Chart selection (default: charts changed vs. --base):
  -a, --all                Index all charts in ./${CHARTS_DIR}
  -m, --mgr-only           Index only the mgr-* charts (mgr-applications, mgr-tenants, ...)
  -c, --chart NAME         Index a specific chart (name or path); repeatable
  -b, --base REF          Git ref to diff against (default: ${DIFF_BASE})

Target:
  -r, --repository NAME    Nexus repository: folio-helm-v2 | folio-helm-v2-test
                           (default: ${HELM_NEXUS_REPOSITORY}, env HELM_NEXUS_REPOSITORY)
  -u, --url URL            Nexus base URL (default: ${NEXUS_BASE_URL}, env NEXUS_BASE_URL)

Other:
  -n, --dry-run            Package charts but do not upload
  -y, --yes                Skip the confirmation prompt (needed for non-interactive use)
  -h, --help               Show this help

Environment:
  NEXUS_USERNAME, NEXUS_PASSWORD   Nexus publish credentials (prompted if unset)

Examples:
  $(basename "$0") --dry-run                          # what would be pushed for the last commit
  $(basename "$0") -c edge-oai-pmh -r folio-helm-v2-test
  $(basename "$0") --all -r folio-helm-v2-test -y
  $(basename "$0") --mgr-only --dry-run               # only the mgr-* charts
EOF
}

# ----------------------------------------------------------------------------
# Argument parsing
# ----------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -a|--all)        INDEX_ALL=true; shift ;;
    -m|--mgr-only)   MGR_ONLY=true; shift ;;
    -c|--chart)      [[ $# -ge 2 ]] || die "$1 requires a value"; EXPLICIT_CHARTS+=("$2"); shift 2 ;;
    -b|--base)       [[ $# -ge 2 ]] || die "$1 requires a value"; DIFF_BASE="$2"; shift 2 ;;
    -r|--repository) [[ $# -ge 2 ]] || die "$1 requires a value"; HELM_NEXUS_REPOSITORY="$2"; shift 2 ;;
    -u|--url)        [[ $# -ge 2 ]] || die "$1 requires a value"; NEXUS_BASE_URL="$2"; shift 2 ;;
    -n|--dry-run)    DRY_RUN=true; shift ;;
    -y|--yes)        ASSUME_YES=true; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               usage >&2; die "Unknown argument: $1" ;;
  esac
done

case "${HELM_NEXUS_REPOSITORY}" in
  folio-helm-v2|folio-helm-v2-test) ;;
  *) die "Unsupported repository '${HELM_NEXUS_REPOSITORY}' (expected folio-helm-v2 or folio-helm-v2-test)" ;;
esac
[[ "${INDEX_ALL}" == true && "${MGR_ONLY}" == true ]] && die "--all and --mgr-only are mutually exclusive"
[[ "${DIFF_BASE}" != -* ]] || die "Invalid --base '${DIFF_BASE}': a git ref cannot start with '-'"
NEXUS_BASE_URL="${NEXUS_BASE_URL%/}"
[[ "${NEXUS_BASE_URL}" == https://* ]] || die "Nexus base URL must use https, the credentials are sent to it: '${NEXUS_BASE_URL}'"
# Nexus serves repositories under <host>[/context]/repository/<name>/. Without that segment
# uploads fail with HTTP 405 (the path hits the web UI, not a repository).
[[ "${NEXUS_BASE_URL}" == */repository ]] \
  || warn "Base URL '${NEXUS_BASE_URL}' does not end in /repository; uploads will most likely fail with HTTP 405"

# ----------------------------------------------------------------------------
# Preconditions
# ----------------------------------------------------------------------------
for bin in helm git curl; do
  command -v "${bin}" >/dev/null 2>&1 || die "'${bin}' is required but not found in PATH"
done

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || die "Not inside a git repository"
cd "${REPO_ROOT}"
[[ -d "${CHARTS_DIR}" ]] || die "'${CHARTS_DIR}' directory not found in ${REPO_ROOT}"

# Package output goes to a temp dir (cleaned on exit) so no stray .tgz land in the repo.
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

# ----------------------------------------------------------------------------
# Resolve the chart list
# ----------------------------------------------------------------------------
CHARTS=()

if [[ ${#EXPLICIT_CHARTS[@]} -gt 0 ]]; then
  for c in "${EXPLICIT_CHARTS[@]}"; do
    c="${c%/}"
    c="${c#"${CHARTS_DIR}/"}"
    [[ "${c}" =~ ^[A-Za-z0-9._-]+$ && "${c}" != "." && "${c}" != ".." ]] \
      || die "Invalid chart '${c}': expected a chart name from ./${CHARTS_DIR}"
    CHARTS+=("${CHARTS_DIR}/${c}")
  done
  log "Mode: explicit charts"
elif [[ "${MGR_ONLY}" == true ]]; then
  while IFS= read -r d; do CHARTS+=("${d}"); done < <(find "${CHARTS_DIR}" -mindepth 1 -maxdepth 1 -type d -name 'mgr-*' | sort)
  log "Mode: mgr-* charts only"
elif [[ "${INDEX_ALL}" == true ]]; then
  while IFS= read -r d; do CHARTS+=("${d}"); done < <(find "${CHARTS_DIR}" -mindepth 1 -maxdepth 1 -type d | sort)
  log "Mode: index all charts"
else
  git rev-parse --verify --quiet "${DIFF_BASE}^{commit}" >/dev/null \
    || die "Git ref '${DIFF_BASE}' does not exist (shallow clone? try --base or --all)"
  # Same logic as the Jenkinsfile: take the first two path components of every changed file
  # under charts/ (charts/<name>), de-duplicated.
  while IFS= read -r d; do
    [[ -n "${d}" ]] && CHARTS+=("${d}")
  done < <(git diff "${DIFF_BASE}" --name-only -- "${CHARTS_DIR}/" | cut -d'/' -f1-2 | sort -u)
  log "Mode: charts changed vs ${DIFF_BASE}"
fi

# Drop anything that is not a chart (e.g. chart deleted in the diff, typo in --chart).
VALID_CHARTS=()
if [[ ${#CHARTS[@]} -gt 0 ]]; then
  for c in "${CHARTS[@]}"; do
    if [[ -f "${c}/Chart.yaml" ]]; then
      VALID_CHARTS+=("${c}")
    else
      warn "Skipping '${c}': no Chart.yaml (deleted or not a chart)"
    fi
  done
fi

if [[ ${#VALID_CHARTS[@]} -eq 0 ]]; then
  log "No charts for indexing"
  exit 0
fi

TARGET_URL="${NEXUS_BASE_URL}/${HELM_NEXUS_REPOSITORY}/"
log "Target repository : ${TARGET_URL}"
log "Charts (${#VALID_CHARTS[@]}):"
printf '  - %s\n' "${VALID_CHARTS[@]}"
[[ "${DRY_RUN}" == true ]] && log "DRY RUN: charts will be packaged but not uploaded"

# ----------------------------------------------------------------------------
# Credentials + confirmation (skipped for dry runs)
# ----------------------------------------------------------------------------
if [[ "${DRY_RUN}" == false ]]; then
  if [[ -z "${NEXUS_USERNAME:-}" ]]; then
    [[ -t 0 ]] || die "NEXUS_USERNAME is not set and stdin is not a terminal"
    read -r -p "Nexus username: " NEXUS_USERNAME
  fi
  if [[ -z "${NEXUS_PASSWORD:-}" ]]; then
    [[ -t 0 ]] || die "NEXUS_PASSWORD is not set and stdin is not a terminal"
    read -r -s -p "Nexus password: " NEXUS_PASSWORD
    echo
  fi

  [[ "${NEXUS_USERNAME}${NEXUS_PASSWORD}" != *[$'\r\n']* ]] \
    || die "NEXUS_USERNAME and NEXUS_PASSWORD must not contain line breaks"

  if [[ "${ASSUME_YES}" == false ]]; then
    [[ -t 0 ]] || die "Refusing to upload non-interactively without --yes"
    read -r -p "Upload ${#VALID_CHARTS[@]} chart(s) to ${HELM_NEXUS_REPOSITORY}? [y/N] " answer
    [[ "${answer}" =~ ^[Yy]$ ]] || { log "Aborted"; exit 0; }
  fi
fi

# ----------------------------------------------------------------------------
# Package and upload
# ----------------------------------------------------------------------------
package_chart() {
  # Prints the path of the produced .tgz on stdout; helm's own output goes to stderr.
  local chart="$1" out pkg remote
  # Only file:// dependencies (folio-common, common) are allowed, so packaging never
  # downloads charts from an external repository.
  remote="$(awk '$1 == "repository:" && $2 !~ /^"?file:\/\// { print $2 }' "${chart}/Chart.yaml")"
  [[ -z "${remote}" ]] || { printf 'Dependency repository other than file:// in %s/Chart.yaml: %s\n' "${chart}" "${remote}" >&2; return 1; }
  # --dependency-update resolves file:// deps (e.g. folio-common) before packaging.
  out="$(helm package "${chart}" --dependency-update --destination "${WORK_DIR}" 2>&1)" \
    || { printf '%s\n' "${out}" >&2; return 1; }
  # helm prints: "Successfully packaged chart and saved it to: /path/name-1.2.3.tgz"
  pkg="$(printf '%s\n' "${out}" | sed -n 's/^Successfully packaged chart and saved it to: //p' | tail -n1)"
  [[ -n "${pkg}" && -f "${pkg}" ]] || { printf '%s\n' "${out}" >&2; return 1; }
  printf '%s\n' "${pkg}"
}

curl_auth_config() {
  # A curl config line with the credentials; backslashes and double quotes are escaped
  # because curl unescapes quoted config values.
  local credentials="${NEXUS_USERNAME}:${NEXUS_PASSWORD}"
  credentials="${credentials//\\/\\\\}"
  credentials="${credentials//\"/\\\"}"
  printf 'user = "%s"\n' "${credentials}"
}

upload_package() {
  local pkg="$1" http_code upload_url allow
  # Explicit full URL (<repo>/<file>.tgz) so the log shows exactly where the PUT goes.
  upload_url="${TARGET_URL}$(basename "${pkg}")"
  # -K - reads curl config from stdin so credentials are not visible in `ps`.
  # Without --fail, curl exits 0 on HTTP 4xx/5xx, so check the status code explicitly
  # (the Jenkins job silently ignores this; here a failed upload is a failed run).
  http_code="$(curl_auth_config \
    | curl -sS -K - -o "${WORK_DIR}/curl.out" -D "${WORK_DIR}/curl.hdr" -w '%{http_code}' \
        --upload-file "${pkg}" "${upload_url}")" || return 1
  if [[ "${http_code}" == "409" ]]; then
    # Repo has "redeploy not allowed": this exact name+version is already published.
    # Bump `version:` in Chart.yaml to publish a new one. Not a hard failure.
    warn "$(basename "${pkg}") already exists in ${HELM_NEXUS_REPOSITORY} (HTTP 409), skipped"
    return 2
  fi
  case "${http_code}" in
    401|403|404|405)
      # Configuration problem (bad credentials/permissions, wrong URL, repo not helm hosted):
      # it would repeat identically for every chart, so tell the caller to abort the run.
      allow="$(sed -n 's/^[Aa]llow: *//p' "${WORK_DIR}/curl.hdr" 2>/dev/null | tr -d '\r' | head -n1)"
      warn "PUT ${upload_url} -> HTTP ${http_code}${allow:+ (server allows: ${allow})}: $(head -c 300 "${WORK_DIR}/curl.out" 2>/dev/null)"
      # Response headers show who answered (Nexus vs. a proxy/WAF/CDN in front of it).
      warn "Response headers:"
      grep -v -i '^set-cookie' "${WORK_DIR}/curl.hdr" 2>/dev/null | tr -d '\r' | sed '/^$/d; s/^/    /' | head -n 20 >&2 || true
      return 3 ;;
  esac
  if [[ ! "${http_code}" =~ ^2 ]]; then
    warn "PUT ${upload_url} -> HTTP ${http_code}: $(head -c 300 "${WORK_DIR}/curl.out" 2>/dev/null)"
    return 1
  fi
  log "Uploaded $(basename "${pkg}") (HTTP ${http_code})"
}

url_http_code() {
  # Prints the HTTP status of a GET on $1 ("000" if Nexus is unreachable).
  # Uses credentials when available (dry runs have none; anonymous read is usually allowed).
  local url="$1" code
  if [[ -n "${NEXUS_USERNAME:-}" && -n "${NEXUS_PASSWORD:-}" ]]; then
    code="$(curl_auth_config \
      | curl -sS -I -K - -o /dev/null -w '%{http_code}' --max-time 30 "${url}" 2>/dev/null)" || code="000"
  else
    code="$(curl -sS -I -o /dev/null -w '%{http_code}' --max-time 30 "${url}" 2>/dev/null)" || code="000"
  fi
  printf '%s\n' "${code}"
}

index_http_code() { url_http_code "${TARGET_URL}index.yaml"; }

chart_field() {
  # chart_field <chart-dir> <name|version>: top-level scalar from Chart.yaml, quotes/CR stripped.
  awk -v key="$2" -F': *' '$1 == key { gsub(/["\047\r]/, "", $2); print $2; exit }' "$1/Chart.yaml"
}

# Nexus Helm (hosted) generates index.yaml itself on the first chart upload and does not
# accept an uploaded one, so the script can only report its state, not create it.
INDEX_EXISTED=unknown
case "$(index_http_code)" in
  2*)  INDEX_EXISTED=true;  log "Repo index found: ${TARGET_URL}index.yaml" ;;
  404) INDEX_EXISTED=false; warn "Repo index ${TARGET_URL}index.yaml does not exist yet (empty repo?); Nexus should create it on first upload"
       if [[ "${INDEX_ALL}" == false && ${#EXPLICIT_CHARTS[@]} -eq 0 ]]; then
         warn "Repo looks empty but only ${#VALID_CHARTS[@]} changed chart(s) are selected; use --all to seed it with every chart"
       fi ;;
  000) warn "Could not reach ${TARGET_URL}index.yaml (network/DNS?); skipping index check" ;;
  401|403) warn "Not authorized to read ${TARGET_URL}index.yaml; cannot verify repo index" ;;
  *)   warn "Unexpected response while checking ${TARGET_URL}index.yaml; cannot verify repo index" ;;
esac

SUCCEEDED=()
SKIPPED=()
FAILED=()

for chart in "${VALID_CHARTS[@]}"; do
  log "Processing ${chart}..."

  # Skip early (before the slow `helm package`) if this name+version is already in Nexus.
  chart_name="$(chart_field "${chart}" name)"
  chart_version="$(chart_field "${chart}" version)"
  if [[ -n "${chart_name}" && -n "${chart_version}" ]]; then
    case "$(url_http_code "${TARGET_URL}${chart_name}-${chart_version}.tgz")" in
      2*) log "${chart_name}-${chart_version}.tgz already published, skipping (bump version in Chart.yaml to release)"
          SKIPPED+=("${chart}")
          continue ;;
    esac
  fi

  if ! pkg="$(package_chart "${chart}")"; then
    warn "Packaging failed for ${chart}"
    FAILED+=("${chart}")
    continue
  fi
  log "Packaged $(basename "${pkg}")"

  if [[ "${DRY_RUN}" == true ]]; then
    SUCCEEDED+=("${chart}")
    continue
  fi

  rc=0
  upload_package "${pkg}" || rc=$?
  case "${rc}" in
    0) SUCCEEDED+=("${chart}") ;;
    2) SKIPPED+=("${chart}") ;;   # 409: already exists
    3) FAILED+=("${chart}")
       warn "Aborting: this error is not chart-specific and would repeat for the remaining charts."
       warn "Check: -u must be the Nexus base URL ending in /repository; '${HELM_NEXUS_REPOSITORY}' must be a helm *hosted* repo (not group/proxy); the user needs nx-repository-view-helm-*-add/edit."
       break ;;
    *) FAILED+=("${chart}") ;;
  esac
done

# ----------------------------------------------------------------------------
# Post-upload verification of the repo index
# ----------------------------------------------------------------------------
if [[ "${DRY_RUN}" == false && ${#SUCCEEDED[@]} -gt 0 && "${INDEX_EXISTED}" != true ]]; then
  case "$(index_http_code)" in
    2*) log "Repo index ${TARGET_URL}index.yaml is now present" ;;
    *)  warn "Repo index ${TARGET_URL}index.yaml still not available after upload; check the Nexus repo type (must be helm hosted) and its index/rebuild task" ;;
  esac
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
echo
log "Done: ${#SUCCEEDED[@]} succeeded, ${#SKIPPED[@]} skipped (already published), ${#FAILED[@]} failed"
if [[ ${#FAILED[@]} -gt 0 ]]; then
  printf '  FAILED: %s\n' "${FAILED[@]}" >&2
  exit 1
fi
