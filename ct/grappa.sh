#!/usr/bin/env bash

# Copyright (c) 2026 Grappa Helper-Script contributors
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/vjt/grappa-irc
#
# Development entry point: this script targets ProxmoxVED until it is accepted
# and promoted by the community-scripts maintainers.

GRAPPA_SCRIPT_URL="${GRAPPA_SCRIPT_URL:-https://raw.githubusercontent.com/kerdx/proxmox-grappa/main}"
GRAPPA_SCRIPT_URL="${GRAPPA_SCRIPT_URL%/}"
PROXMOXVE_URL="${PROXMOXVE_URL:-${PROXMOXVED_URL:-}}"
PROXMOXVE_URL="${PROXMOXVE_URL%/}"

# The framework has changed hosts before. Keep the candidate list explicit so a
# relocation fails with the URLs that were tried instead of a bare curl 404.
if [[ -n "$PROXMOXVE_URL" ]]; then
  framework_candidates=("$PROXMOXVE_URL")
else
  framework_candidates=(
    "https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main"
    "https://git.community-scripts.org/community-scripts/ProxmoxVE/raw/branch/main"
  )
fi

GRAPPA_SCRIPT_ROOT="$(mktemp -d)"
GRAPPA_FRAMEWORK="${GRAPPA_SCRIPT_ROOT}/misc/build.func"
mkdir -p "${GRAPPA_SCRIPT_ROOT}/misc"

framework_url=""
for candidate in "${framework_candidates[@]}"; do
  if curl -fsSL "${candidate}/misc/build.func" -o "$GRAPPA_FRAMEWORK" 2>/dev/null \
    && [[ -s "$GRAPPA_FRAMEWORK" ]]; then
    framework_url="$candidate"
    break
  fi
done

if [[ -z "$framework_url" ]]; then
  echo "Unable to download misc/build.func from any framework source:" >&2
  printf '  %s\n' "${framework_candidates[@]/%//misc/build.func}" >&2
  echo "Set PROXMOXVE_URL to a base that serves misc/build.func and retry." >&2
  exit 1
fi

# The shared helper hard-codes the origin of the app installer scripts. Serve
# install/ from this repository whatever host the framework itself came from.
install_origin='https?://[^"'"'"'[:space:]#]+/install/'
sed -E -i "s#${install_origin}#\${GRAPPA_SCRIPT_URL}/install/#g" "$GRAPPA_FRAMEWORK"

if ! grep -qF '${GRAPPA_SCRIPT_URL}/install/' "$GRAPPA_FRAMEWORK"; then
  echo "Could not redirect the installer origin to ${GRAPPA_SCRIPT_URL}." >&2
  echo "The framework layout changed; review this bootstrap before using it." >&2
  exit 1
fi

if ! bash -n "$GRAPPA_FRAMEWORK"; then
  echo "The patched framework is not valid shell; refusing to source it." >&2
  exit 1
fi

trap 'rm -rf "$GRAPPA_SCRIPT_ROOT"' EXIT

export GRAPPA_SCRIPT_URL
export COMMUNITY_SCRIPTS_URL="$framework_url"
source "$GRAPPA_FRAMEWORK"

APP="Grappa"
GRAPPA_REPOSITORY="vjt/grappa-irc"
GRAPPA_DEFAULT_VERSION="latest"
GRAPPA_HOME="/opt/grappa"
GRAPPA_HELPER_ENV="${GRAPPA_HOME}/grappa-helper.env"

var_tags="${var_tags:-irc;chat;docker}"
var_cpu="${var_cpu:-2}"
var_ram="${var_ram:-2048}"
var_disk="${var_disk:-12}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_unprivileged="${var_unprivileged:-1}"
var_nesting="${var_nesting:-1}"
var_keyctl="${var_keyctl:-1}"
var_mknod="${var_mknod:-1}"
var_fuse="${var_fuse:-no}"
var_arm64="${var_arm64:-no}" # Docker-in-LXC deployment is not yet verified on PVE arm64.
var_install="${var_install:-grappa}"
var_phx_host="${var_phx_host:-}"
var_grappa_version="${var_grappa_version:-$GRAPPA_DEFAULT_VERSION}"

export var_phx_host
export var_grappa_version

header_info "$APP"
variables
color
catch_errors

function valid_grappa_version() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z]+)*$ ]]
}

function get_helper_value() {
  local key="$1"
  sed -n "s/^${key}=//p" "$GRAPPA_HELPER_ENV" | tail -n 1
}

function download_grappa_bootstrap() {
  local release="$1"
  local destination="$2"

  curl -fsSL \
    "https://raw.githubusercontent.com/${GRAPPA_REPOSITORY}/${release}/infra/docker/get.sh" \
    -o "$destination"
  chmod 700 "$destination"
}

function grappa_is_healthy() {
  [[ "$(docker inspect -f '{{.State.Running}}' grappa 2>/dev/null)" == "true" ]] || return 1
  docker exec grappa curl -fsS -o /dev/null http://localhost:4000/healthz
}

function fail_unhealthy_grappa() {
  msg_warn "Grappa is not healthy. Recent container logs follow:"
  docker logs --tail 100 grappa >&2 || true
  msg_error "Grappa is not healthy."
  exit 1
}

function latest_grappa_version() {
  curl -fsSL "https://api.github.com/repos/${GRAPPA_REPOSITORY}/releases/latest" \
    | sed -n 's/^[[:space:]]*"tag_name": "\([^"]*\)".*/\1/p' \
    | head -n 1
}

# The shared framework points the container's update command at its own ct
# script, which does not exist for Grappa yet. Until this script is accepted
# upstream, point it at this repository so `update` reaches update_script here.
# It is written from the host after build_container so it cannot be overwritten
# by the framework's own version.
function install_update_command() {
  local wrapper
  wrapper="$(mktemp)"
  umask 022
  cat >"$wrapper" <<EOF
#!/usr/bin/env bash
exec bash -c "\$(curl -fsSL ${GRAPPA_SCRIPT_URL}/ct/grappa.sh)"
EOF
  pct push "$CTID" "$wrapper" /usr/bin/update --perms 755
  local status=$?
  rm -f "$wrapper"
  return $status
}

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -f "$GRAPPA_HELPER_ENV" ]]; then
    msg_error "No managed ${APP} installation found at ${GRAPPA_HOME}!"
    exit 1
  fi

  local current_version latest_version grappa_publish bootstrap_script
  current_version="$(get_helper_value GRAPPA_VERSION)"
  grappa_publish="$(get_helper_value GRAPPA_PUBLISH)"

  if ! valid_grappa_version "$current_version"; then
    msg_error "The recorded Grappa version is invalid: '${current_version:-missing}'."
    exit 1
  fi

  grappa_publish="${grappa_publish:-0.0.0.0:4000}"
  latest_version="$(latest_grappa_version)"
  if ! valid_grappa_version "$latest_version"; then
    msg_error "Could not determine a valid latest Grappa release."
    exit 1
  fi

  if [[ "$current_version" == "$latest_version" ]]; then
    if ! grappa_is_healthy; then
      fail_unhealthy_grappa
    fi
    msg_ok "Grappa is already at ${current_version} and healthy."
    exit 0
  fi

  bootstrap_script="$(mktemp)"
  trap 'rm -f "$bootstrap_script"' EXIT

  msg_info "Updating Grappa from ${current_version} to ${latest_version}"
  download_grappa_bootstrap "$latest_version" "$bootstrap_script"

  export GRAPPA_HOME
  export GRAPPA_CONTAINER="grappa"
  export GRAPPA_PUBLISH="$grappa_publish"
  export GRAPPA_RAW_BASE="https://raw.githubusercontent.com/${GRAPPA_REPOSITORY}/${latest_version}"
  export GRAPPA_IMAGE="ghcr.io/vjt/grappa:${latest_version}"

  cd "$GRAPPA_HOME" || exit 1
  bash "$bootstrap_script" update

  if ! grappa_is_healthy; then
    fail_unhealthy_grappa
  fi

  sed -i "s/^GRAPPA_VERSION=.*/GRAPPA_VERSION=${latest_version}/" "$GRAPPA_HELPER_ENV"
  msg_ok "Updated Grappa to ${latest_version}"
  exit 0
}

start
build_container

if ! install_update_command; then
  msg_error "Unable to install the update command in the container."
  exit 1
fi

description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Access it using:${CL}"
echo -e "${TAB}${GATEWAY}http://${IP}:4000${CL}"
echo -e "${INFO}${YW} Create the first admin user with: docker exec -it grappa bin/grappa create-user admin --admin${CL}"
