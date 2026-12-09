#!/usr/bin/env bash
set -euo pipefail

RSPACE_DOCKER_REPO="${RSPACE_DOCKER_REPO:-rspace-os/rspace-docker}"
RSPACE_DOCKER_BRANCH="${RSPACE_DOCKER_BRANCH:-main}"
RSPACE_WEB_REPO="${RSPACE_WEB_REPO:-rspace-os/rspace-web}"
RSPACE_VERSION="${RSPACE_VERSION:-latest}"
RSPACE_NO_START="${RSPACE_NO_START:-0}"
RSPACE_PORT="${RSPACE_PORT:-8080}"
INSTALL_DIR="$(pwd)"
WAR_UPDATED=0
RESOLVED_TAG=""
WAR_URL=""

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

info()  { printf '%s==>%s %s\n' "${C_BLUE}${C_BOLD}" "${C_RESET}" "$*"; }
ok()    { printf '%s ✔ %s %s\n' "${C_GREEN}" "${C_RESET}" "$*"; }
warn()  { printf '%s ! %s %s\n' "${C_YELLOW}" "${C_RESET}" "$*" >&2; }
die()   { printf '%s ✘ %s %s\n' "${C_RED}" "${C_RESET}" "$*" >&2; exit 1; }

TMP_DIR=""
cleanup() { [ -n "${TMP_DIR}" ] && rm -rf "${TMP_DIR}"; }
trap cleanup EXIT

need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed."; }

DOCKER=(docker)
COMPOSE=()

detect_docker() {
  command -v docker >/dev/null 2>&1 || die "Docker is not installed. See https://docs.docker.com/engine/install/ then re-run this installer."

  if ! docker info >/dev/null 2>&1; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null && sudo docker info >/dev/null 2>&1; then
      DOCKER=(sudo docker)
    elif command -v sudo >/dev/null 2>&1 && [ -r /dev/tty ]; then
      warn "Docker needs elevated permissions, asking for sudo."
      sudo -v </dev/tty || die "Could not get sudo access."
      sudo docker info >/dev/null 2>&1 || die "Docker daemon is not running. Start it (e.g. 'sudo systemctl start docker') and re-run."
      DOCKER=(sudo docker)
    else
      die "Cannot talk to the Docker daemon. Is it running, and is your user in the 'docker' group?"
    fi
  fi

  if "${DOCKER[@]}" compose version >/dev/null 2>&1; then
    COMPOSE=("${DOCKER[@]}" compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    if [ "${DOCKER[0]}" = "sudo" ]; then
      COMPOSE=(sudo docker-compose)
    else
      COMPOSE=(docker-compose)
    fi
  else
    die "Docker Compose not found. Install the docker-compose-plugin (v2) or docker-compose (v1)."
  fi

  ok "Using: ${COMPOSE[*]}"
}

gh_curl() {
  local url="$1"
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    curl -fsSL -H "Authorization: Bearer ${GITHUB_TOKEN}" -H "Accept: application/vnd.github+json" "$url"
  else
    curl -fsSL -H "Accept: application/vnd.github+json" "$url"
  fi
}

fetch_docker_files() {
  if [ -f "${INSTALL_DIR}/docker-compose.yaml" ]; then
    warn "docker-compose.yaml already exists in ${INSTALL_DIR}, keeping your existing config files."
    return
  fi

  info "Downloading RSpace docker config (${RSPACE_DOCKER_REPO}@${RSPACE_DOCKER_BRANCH})"
  local tarball="https://github.com/${RSPACE_DOCKER_REPO}/archive/refs/heads/${RSPACE_DOCKER_BRANCH}.tar.gz"
  mkdir -p "${TMP_DIR}/repo"
  curl -fsSL "$tarball" | tar -xz -C "${TMP_DIR}/repo" --strip-components=1 \
    || die "Failed to download ${tarball}"

  local f
  for f in docker-compose.yaml deployment.properties configs templates extras README.md LICENSE; do
    if [ -e "${TMP_DIR}/repo/${f}" ] && [ ! -e "${INSTALL_DIR}/${f}" ]; then
      cp -R "${TMP_DIR}/repo/${f}" "${INSTALL_DIR}/${f}"
    fi
  done

  [ -f "${INSTALL_DIR}/docker-compose.yaml" ] || die "docker-compose.yaml missing after download."
  ok "Config files placed in ${INSTALL_DIR}"
}

resolve_war_url() {
  local api
  if [ "${RSPACE_VERSION}" = "latest" ]; then
    api="https://api.github.com/repos/${RSPACE_WEB_REPO}/releases/latest"
  else
    api="https://api.github.com/repos/${RSPACE_WEB_REPO}/releases/tags/${RSPACE_VERSION}"
  fi

  local json
  json="$(gh_curl "$api")" || die "Could not query GitHub releases (${api}). If you hit the rate limit, set GITHUB_TOKEN."

  RESOLVED_TAG="$(printf '%s' "$json" | grep -m1 -o '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | sed -E 's/.*"([^"]*)"$/\1/')"
  WAR_URL="$(printf '%s' "$json" | grep -o '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*\.war"' | head -n1 | sed -E 's/.*"([^"]*)"$/\1/')"

  [ -n "${WAR_URL}" ] || die "No .war asset found in release '${RESOLVED_TAG:-$RSPACE_VERSION}' of ${RSPACE_WEB_REPO}."
}

fetch_war() {
  resolve_war_url
  info "Downloading RSpace ${RESOLVED_TAG} WAR"
  printf '    %s\n' "${WAR_URL}"

  local tmp_war="${TMP_DIR}/rspace.war"
  if [ -t 2 ]; then
    curl -fL --progress-bar -o "$tmp_war" "$WAR_URL" || die "WAR download failed."
  else
    curl -fsSL -o "$tmp_war" "$WAR_URL" || die "WAR download failed."
  fi

  if command -v unzip >/dev/null 2>&1; then
    unzip -tq "$tmp_war" >/dev/null 2>&1 || die "Downloaded WAR file looks corrupt."
  fi

  if [ -f "${INSTALL_DIR}/rspace.war" ]; then
    mv -f "${INSTALL_DIR}/rspace.war" "${INSTALL_DIR}/rspace.war.bak"
    warn "Previous rspace.war moved to rspace.war.bak"
    WAR_UPDATED=1
  fi
  mv -f "$tmp_war" "${INSTALL_DIR}/rspace.war"
  printf '%s\n' "${RESOLVED_TAG}" > "${INSTALL_DIR}/.rspace-version"
  ok "rspace.war (${RESOLVED_TAG}) saved"
}

start_stack() {
  if [ "${RSPACE_NO_START}" = "1" ]; then
    warn "RSPACE_NO_START=1, not starting containers."
    return
  fi

  info "Pulling images"
  (cd "${INSTALL_DIR}" && "${COMPOSE[@]}" pull)

  info "Starting RSpace"
  (cd "${INSTALL_DIR}" && "${COMPOSE[@]}" up -d)
  if [ "${WAR_UPDATED}" = "1" ]; then
    info "Recreating rspace-app to load the new WAR"
    (cd "${INSTALL_DIR}" && "${COMPOSE[@]}" up -d --force-recreate --no-deps rspace-app)
  fi

  info "Waiting for RSpace on port ${RSPACE_PORT} (first start imports the DB and can take several minutes)"
  for _ in $(seq 1 90); do
    if curl -s -o /dev/null --max-time 5 "http://localhost:${RSPACE_PORT}/"; then
      printf '\n'
      ok "RSpace is responding"
      return
    fi
    printf '.'
    sleep 10
  done
  printf '\n'
  warn "RSpace did not respond within 15 minutes. Check logs with: ${COMPOSE[*]} logs -f rspace-app"
}

summary() {
  cat <<EOF

${C_GREEN}${C_BOLD}RSpace ${RESOLVED_TAG} installed in ${INSTALL_DIR}${C_RESET}

  URL:       http://localhost:${RSPACE_PORT}
  Username:  sysadmin1  (default password is in the rspace-docker README)

  ${C_YELLOW}Change the sysadmin1 password and the default DB passwords
  (docker-compose.yaml and deployment.properties) before production use.${C_RESET}

  Logs:      cd ${INSTALL_DIR} && ${COMPOSE[*]} logs -f rspace-app
  Stop:      cd ${INSTALL_DIR} && ${COMPOSE[*]} down
  Update:    re-run this installer in the same folder

EOF
}

main() {
  printf '%sRSpace Docker quick install%s\n\n' "${C_BOLD}" "${C_RESET}"
  need curl
  need tar
  need grep
  need sed
  detect_docker

  [ -w "${INSTALL_DIR}" ] || die "Cannot write to ${INSTALL_DIR}"
  TMP_DIR="$(mktemp -d)"

  info "Installing into ${INSTALL_DIR}"
  fetch_docker_files
  fetch_war
  start_stack
  summary
}

main "$@"
