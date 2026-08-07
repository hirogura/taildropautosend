#!/usr/bin/env bash
# =============================================================================
#  Taildrop Auto-Send Service — インストールスクリプト
#  - GitHub (https://github.com/hirogura/taildropautosend.git) からソースを取得
#  - 指定フォルダを監視し、ファイルが追加されたら選択デバイスに自動Taildrop送信
#  - Web UIで送信先デバイスを選択・管理（チェックを入れたデバイスに自動送信）
#  - ポート 3343 で公開
#  - 既導入の Python モジュールはスキップ
#
#  利用方法（GitHub から直接ダウンロードして実行）:
#    curl -fsSL -o /tmp/install-taildropauto.sh \
#      https://raw.githubusercontent.com/hirogura/taildropautosend/main/install-taildropauto.sh
#    sudo bash /tmp/install-taildropauto.sh
# =============================================================================
set -euo pipefail

REPO_URL="https://github.com/hirogura/taildropautosend.git"
BRANCH="main"
INSTALL_DIR="/opt/taildrop-auto"
SERVICE_NAME="taildrop-auto"
PORT=3343

info()  { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
ok()    { echo -e "\033[1;32m[ OK ]\033[0m  $*"; }
warn()  { echo -e "\033[1;33m[WARN]\033[0m  $*"; }
die()   { echo -e "\033[1;31m[ERR ]\033[0m  $*" >&2; exit 1; }

# ── 前提チェック ───────────────────────────────────────────────────────────────
info "前提確認..."
command -v git >/dev/null 2>&1     || die "git が見つかりません"
command -v python3 >/dev/null 2>&1 || die "python3 が見つかりません"
command -v tailscale >/dev/null 2>&1 || die "tailscale が見つかりません"
tailscale status >/dev/null 2>&1    || die "tailscale が接続されていません"

TS_IP=$(tailscale ip -4 2>/dev/null | head -1) || die "Tailscale IP が取得できません"
TS_HOSTNAME=$(tailscale status --json \
  | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['Self']['DNSName'].rstrip('.'))" \
  2>/dev/null) || TS_HOSTNAME="${TS_IP}"
ok "Tailscale IP: ${TS_IP} / hostname: ${TS_HOSTNAME}"

# ── 監視フォルダ作成 ──────────────────────────────────────────────────────────
info "ディレクトリ作成..."
mkdir -p /opt/lxd-data/images-resize   # 監視フォルダのデフォルト（なければ作成）

# ── ソースコード取得（GitHub） ────────────────────────────────────────────────
info "ソースコードを GitHub から取得..."
if [[ -d "${INSTALL_DIR}/.git" ]]; then
  if git -C "${INSTALL_DIR}" remote get-url origin 2>/dev/null | grep -q "${REPO_URL}"; then
    ok "既存のリポジトリを更新します..."
    git -C "${INSTALL_DIR}" fetch origin
    git -C "${INSTALL_DIR}" reset --hard "origin/${BRANCH}"
  else
    die "${INSTALL_DIR} は別のリポジトリです。退避してから再実行してください"
  fi
elif [[ -d "${INSTALL_DIR}" ]] && [[ -n "$(ls -A "${INSTALL_DIR}")" ]]; then
  die "${INSTALL_DIR} は空ではありません。バックアップ後に削除してから再実行してください"
else
  mkdir -p "$(dirname "${INSTALL_DIR}")"
  git clone "${REPO_URL}" "${INSTALL_DIR}"
fi

[[ -f "${INSTALL_DIR}/app.py" ]]        || die "app.py が見つかりません"
[[ -f "${INSTALL_DIR}/template.html" ]] || die "template.html が見つかりません"
ok "ソースコード取得完了"

# ── venv 作成 & 依存パッケージインストール ────────────────────────────────────
info "Python venv を確認..."

if [[ -d "${INSTALL_DIR}/venv" ]]; then
  if ! "${INSTALL_DIR}/venv/bin/python" -c "import sys" >/dev/null 2>&1; then
    warn "既存のvenvが壊れています。削除して再作成します..."
    rm -rf "${INSTALL_DIR}/venv"
  fi
fi

if [[ ! -d "${INSTALL_DIR}/venv" ]]; then
  TMPV=$(mktemp -d)
  if ! python3 -m venv "${TMPV}/test" 2>/dev/null; then
    rm -rf "${TMPV}"
    warn "python3-venv をインストールします..."
    PYVER=$(python3 -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')")
    SUDO_CMD=""; [[ $EUID -ne 0 ]] && SUDO_CMD="sudo"
    ${SUDO_CMD} apt-get update -qq
    ${SUDO_CMD} apt-get install -y -qq "python3.${PYVER}-venv" 2>/dev/null || \
    ${SUDO_CMD} apt-get install -y -qq python3-venv || \
    die "python3-venv のインストールに失敗しました"
  else
    rm -rf "${TMPV}"
  fi
  python3 -m venv "${INSTALL_DIR}/venv" || die "venv の作成に失敗しました"
  ok "venv 作成完了"
else
  ok "venv は既に存在します（スキップ）"
fi

PIP="${INSTALL_DIR}/venv/bin/pip"
PYTHON="${INSTALL_DIR}/venv/bin/python"

info "依存パッケージを確認..."
"${PIP}" install --quiet flask watchdog
ok "依存パッケージ確認完了"

# ── config.json 生成（初期値・監視無効） ─────────────────────────────────────
if [[ ! -f "${INSTALL_DIR}/config.json" ]]; then
  cat > "${INSTALL_DIR}/config.json" << 'CFGEOF'
{
  "watch_folder": "/opt/lxd-data/images-resize",
  "target_devices": [],
  "enabled": false,
  "port": 3343
}
CFGEOF
  ok "config.json 生成完了"
else
  ok "config.json は既に存在します（既存設定を保持）"
fi

# ── systemd ユニットファイル生成 ───────────────────────────────────────────────
info "systemd ユニットファイルを生成..."
cat > /etc/systemd/system/${SERVICE_NAME}.service << EOF
[Unit]
Description=Taildrop Auto-Send Service
After=network.target tailscaled.service
Wants=tailscaled.service

[Service]
Type=simple
ExecStart=${INSTALL_DIR}/venv/bin/python ${INSTALL_DIR}/app.py
WorkingDirectory=${INSTALL_DIR}
Restart=on-failure
RestartSec=5
# Tailscale IP の取得が間に合わない場合のリトライ猶予
StartLimitIntervalSec=60
StartLimitBurst=5

[Install]
WantedBy=multi-user.target
EOF
ok "systemd ユニットファイル生成完了"

# ── サービス起動 ──────────────────────────────────────────────────────────────
info "サービスを起動..."
systemctl daemon-reload
systemctl enable "${SERVICE_NAME}"
systemctl restart "${SERVICE_NAME}"

# 起動確認（Tailscale IP でアクセス）
for i in $(seq 1 15); do
  if curl -s --max-time 1 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

if curl -s --max-time 1 "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
  ok "サービス起動完了"
else
  die "サービスの起動に失敗しました。journalctl -u ${SERVICE_NAME} -n 30 で確認してください"
fi

# ── Tailscale Serve 設定（このサービスは HTTP 直アクセスのため不要） ────────────
# Tailscale Serve (HTTPS) を使うと fetch API が mixed-content 扱いになる場合があるため、
# Tailscale IP への HTTP 直アクセスで運用する。
info "Tailscale Serve は使用しません（HTTP 直アクセス）"

# ── 完了サマリー ──────────────────────────────────────────────────────────────
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
ok "セットアップ完了！"
echo ""
echo "  Web UI : http://${TS_IP}:${PORT}"
echo "  Web UI : http://${TS_HOSTNAME%%.*}:${PORT}  (MagicDNS)"
echo "  ソースコード  : ${INSTALL_DIR} (GitHub から取得)"
echo "  設定ファイル  : ${INSTALL_DIR}/config.json"
echo "  監視フォルダ  : /opt/lxd-data/images-resize  ← image-resize の出力先"
echo ""
echo "  ▶ Web UI にアクセスして送信先デバイスを選択し、「保存して適用」を押してください。"
echo ""
echo "  ─ image-resize との連携フロー ─────────────────────────────"
echo "  スマホ写真 → [images フォルダ] → image-resize でリサイズ"
echo "           → [images-resize フォルダ] → taildrop-auto で自動送信"
echo "  ─────────────────────────────────────────────────────────"
echo ""
echo "  管理コマンド:"
echo "    systemctl status ${SERVICE_NAME}"
echo "    systemctl restart ${SERVICE_NAME}"
echo "    journalctl -u ${SERVICE_NAME} -f"
echo "  アンインストール: README.md を参照"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
