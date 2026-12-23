#!/usr/bin/env bash
set -Eeuo pipefail

# Reality candidate library updater.
# Public source repository:
# https://github.com/momoxyw/reality-candidates
#
# This script ONLY syncs candidate data. It does not change Xray/Caddy config,
# generate keys, or switch the active Reality target.

REPO_RAW="https://raw.githubusercontent.com/momoxyw/reality-candidates/main"
BASE_DIR="/etc/xray-dual-inbound/reality"
CANDIDATES_FILE="${BASE_DIR}/candidates.json"
VERSION_FILE="${BASE_DIR}/version.json"
STATE_FILE="${BASE_DIR}/sync-state.json"
LOCK_FILE="/run/reality-candidates-update.lock"
TMP_DIR=""
SERVICE_NAME="reality-candidates-update.service"
TIMER_NAME="reality-candidates-update.timer"

log() { printf '[%s] %s\n' "$(date -Is)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

need_root() {
  [[ "${EUID}" -eq 0 ]] || die "请使用 root 运行：sudo bash $0 ..."
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"
}

cleanup() {
  [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]] && rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

download_file() {
  local url="$1" out="$2"
  curl --fail --silent --show-error --location \
    --connect-timeout 10 --max-time 60 \
    --proto '=https' --tlsv1.2 \
    "$url" -o "$out"
}

validate_candidate_json() {
  local f="$1"
  jq -e '
    type == "object" and
    .schema_version == 1 and
    (.candidates | type == "array") and
    all(.candidates[];
      type == "object" and
      (.domain | type == "string" and length > 0)
    )
  ' "$f" >/dev/null || die "candidates.json 格式或字段不符合约定"
}

validate_version_json() {
  local f="$1"
  jq -e '
    type == "object" and
    .schema_version == 1 and
    (.version | type == "string" and length > 0) and
    (.candidates_file == "candidates.json") and
    (.sha256 | test("^[a-fA-F0-9]{64}$"))
  ' "$f" >/dev/null || die "version.json 格式或字段不符合约定"
}

sync_candidates() {
  need_root
  need_cmd curl
  need_cmd jq
  need_cmd sha256sum
  mkdir -p "$BASE_DIR"
  exec 9>"$LOCK_FILE"
  flock -n 9 || { log "已有更新任务运行，退出。"; exit 0; }

  TMP_DIR="$(mktemp -d)"
  log "正在检查 GitHub 候选库：${REPO_RAW}"

  if ! download_file "${REPO_RAW}/version.json" "${TMP_DIR}/version.json"; then
    die "无法下载 version.json；保留现有本地候选库"
  fi
  if ! download_file "${REPO_RAW}/candidates.json" "${TMP_DIR}/candidates.json"; then
    die "无法下载 candidates.json；保留现有本地候选库"
  fi

  validate_version_json "${TMP_DIR}/version.json"
  validate_candidate_json "${TMP_DIR}/candidates.json"

  expected="$(jq -r '.sha256' "${TMP_DIR}/version.json" | tr 'A-F' 'a-f')"
  actual="$(sha256sum "${TMP_DIR}/candidates.json" | awk '{print $1}')"
  [[ "$expected" == "$actual" ]] || die "SHA256 校验失败；保留现有本地候选库"

  remote_version="$(jq -r '.version' "${TMP_DIR}/version.json")"
  local_version="(none)"
  if [[ -f "$VERSION_FILE" ]]; then
    local_version="$(jq -r '.version // "(unknown)"' "$VERSION_FILE" 2>/dev/null || echo '(invalid)')"
  fi

  if [[ "$remote_version" == "$local_version" ]] && [[ -f "$CANDIDATES_FILE" ]]; then
    log "候选库已是最新版本：${remote_version}"
    return 0
  fi

  # Atomic replacement: both files are fully downloaded and validated first.
  install -m 0644 "${TMP_DIR}/candidates.json" "${CANDIDATES_FILE}.new"
  install -m 0644 "${TMP_DIR}/version.json" "${VERSION_FILE}.new"
  mv -f "${CANDIDATES_FILE}.new" "$CANDIDATES_FILE"
  mv -f "${VERSION_FILE}.new" "$VERSION_FILE"

  jq -n \
    --arg version "$remote_version" \
    --arg synced_at "$(date -Is)" \
    '{version:$version, synced_at:$synced_at}' > "${STATE_FILE}.new"
  chmod 0644 "${STATE_FILE}.new"
  mv -f "${STATE_FILE}.new" "$STATE_FILE"

  count="$(jq '.candidates | length' "$CANDIDATES_FILE")"
  log "更新成功：版本 ${remote_version}，候选域名 ${count} 个"
  log "注意：本程序不会自动更换正在使用的 Reality target。"
}

show_status() {
  printf '本地目录：%s\n' "$BASE_DIR"
  if [[ -f "$VERSION_FILE" ]]; then
    jq . "$VERSION_FILE"
  else
    echo "尚未同步候选库。"
  fi
  if [[ -f "$CANDIDATES_FILE" ]]; then
    printf '候选数量：'
    jq '.candidates | length' "$CANDIDATES_FILE"
  fi
  [[ ! -f "$STATE_FILE" ]] || { echo "最近同步状态："; jq . "$STATE_FILE"; }
}

install_timer() {
  need_root
  need_cmd systemctl
  local script_path
  script_path="$(readlink -f "$0")"
  install -d -m 0755 /usr/local/bin
  install -m 0755 "$script_path" /usr/local/bin/reality-manager.sh

  cat > "/etc/systemd/system/${SERVICE_NAME}" <<'UNIT'
[Unit]
Description=Update Xray Reality candidate library from GitHub
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/reality-manager.sh update
User=root
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=full
ReadWritePaths=/etc/xray-dual-inbound/reality /run
UNIT

  cat > "/etc/systemd/system/${TIMER_NAME}" <<'UNIT'
[Unit]
Description=Daily Reality candidate library update

[Timer]
OnCalendar=daily
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
UNIT

  systemctl daemon-reload
  systemctl enable --now "$TIMER_NAME"
  log "每日自动更新定时器已启用。"
  log "可用命令：reality-manager.sh update | status"
}

usage() {
  cat <<'USAGE'
用法：
  bash reality-manager.sh install-timer   安装每日自动更新
  bash reality-manager.sh update          立即同步候选库
  bash reality-manager.sh status          查看本地版本和候选数量

说明：
  - 仅同步候选库，不修改 Xray/Caddy 配置。
  - 不自动切换 Reality target。
  - GitHub 下载或校验失败时，保留原有本地文件。
USAGE
}

case "${1:-}" in
  install-timer) install_timer ;;
  update) sync_candidates ;;
  status) show_status ;;
  *) usage; exit 2 ;;
esac
