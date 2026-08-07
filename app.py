#!/usr/bin/env python3
"""
Taildrop Auto-Send Service
- 指定フォルダを監視し、ファイルが追加されたら選択中のデバイスに自動送信
- Web UI でデバイスの選択・監視フォルダの設定・ログ確認が可能
"""

import json
import os
import subprocess
import sys
import threading
import time
import traceback
import collections
from pathlib import Path

from flask import Flask, jsonify, render_template, request
from watchdog.observers import Observer
from watchdog.events import FileSystemEventHandler

BASE_DIR    = os.path.dirname(os.path.abspath(__file__))
CONFIG_FILE = os.path.join(BASE_DIR, "config.json")
TEMPLATE_FILE = os.path.join(BASE_DIR, "template.html")
LOG_MAXLEN  = 200   # ログ最大行数

DEFAULT_CONFIG = {
    "watch_folder":   "/opt/lxd-data/images-resize",
    "target_devices": [],   # 自動送信するデバイス名リスト
    "enabled":        False,
    "port":           3343,
}

# Flask に template.html を読み込ませる（templates フォルダ不要で同一ディレクトリを指定）
app = Flask(__name__, template_folder=BASE_DIR)

config   = {}
observer = None
log_buf  = collections.deque(maxlen=LOG_MAXLEN)
log_lock = threading.Lock()

# ─── ログ ───────────────────────────────────────────────────────────────────

def log(level: str, msg: str):
    ts   = time.strftime("%H:%M:%S")
    line = f"[{ts}][{level}] {msg}"
    with log_lock:
        log_buf.append({"level": level, "msg": line})
    print(line, flush=True)

# ─── 設定 ───────────────────────────────────────────────────────────────────

def load_config():
    global config
    if os.path.exists(CONFIG_FILE):
        try:
            with open(CONFIG_FILE, "r") as f:
                config = json.load(f)
        except (json.JSONDecodeError, OSError) as e:
            log("ERR", f"config.json の読み込みに失敗しました（既定値で起動）: {e}")
            config = DEFAULT_CONFIG.copy()
    else:
        config = DEFAULT_CONFIG.copy()
        save_config()

def save_config():
    with open(CONFIG_FILE, "w") as f:
        json.dump(config, f, indent=2, ensure_ascii=False)

# ─── Taildrop 送信 ─────────────────────────────────────────────────────────

def tailscale_cp(src: str, device: str):
    try:
        subprocess.check_call(
            ["tailscale", "file", "cp", src, f"{device}:"],
            timeout=300,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        return True, None
    except subprocess.TimeoutExpired:
        return False, "タイムアウト"
    except subprocess.CalledProcessError as e:
        stderr = e.stderr.decode(errors="replace").strip() if e.stderr else ""
        return False, stderr or f"終了コード {e.returncode}"
    except Exception as e:
        return False, str(e)

# ─── ファイル監視ハンドラ ──────────────────────────────────────────────────

class AutoSendHandler(FileSystemEventHandler):
    def __init__(self):
        self._pending = {}
        self._lock    = threading.Lock()

    def _handle(self, path: str):
        # 隠しファイル・一時ファイルは無視
        name = os.path.basename(path)
        if name.startswith(".") or name.endswith((".tmp", ".part", ".crdownload")):
            return
        with self._lock:
            already = path in self._pending
            self._pending[path] = time.time()
            if already:
                return
        threading.Thread(target=self._delayed_send, args=(path,), daemon=True).start()

    def on_created(self, event):
        if not event.is_directory:
            self._handle(event.src_path)

    def on_moved(self, event):
        if not event.is_directory:
            self._handle(event.dest_path)

    def on_modified(self, event):
        if not event.is_directory:
            self._handle(event.src_path)

    def _delayed_send(self, path: str):
        # 書き込みが落ち着くまで待つ（最後のイベントから1.5秒）
        while True:
            with self._lock:
                last = self._pending.get(path, 0)
            if time.time() - last >= 1.5:
                break
            time.sleep(0.3)

        with self._lock:
            self._pending.pop(path, None)

        if not os.path.isfile(path):
            return

        devices = config.get("target_devices", [])
        if not devices:
            log("WARN", f"送信先が未設定のためスキップ: {os.path.basename(path)}")
            return

        fname = os.path.basename(path)
        log("INFO", f"検知: {fname} → {', '.join(devices)} に送信開始")

        for dev in devices:
            ok_, err = tailscale_cp(path, dev)
            if ok_:
                log("OK",  f"✅ {fname} → {dev}")
            else:
                log("ERR", f"❌ {fname} → {dev} : {err}")

# ─── 監視起動/停止 ──────────────────────────────────────────────────────────

def start_watching():
    global observer
    try:
        if observer and observer.is_alive():
            observer.stop()
            observer.join(timeout=5)
        observer = None

        if not config.get("enabled", False):
            log("INFO", "監視停止中")
            return

        watch_dir = config.get("watch_folder", "").strip()
        if not watch_dir:
            log("WARN", "監視フォルダが未設定です")
            return
        if not os.path.isdir(watch_dir):
            log("WARN", f"監視フォルダが見つかりません: {watch_dir}")
            return

        observer = Observer()
        observer.schedule(AutoSendHandler(), watch_dir, recursive=False)
        observer.start()
        log("INFO", f"監視開始: {watch_dir}")
    except Exception as e:
        # ここで例外を握っておくことで /api/config のPOSTがエラーにならず
        # フロント側にも「保存自体」は成功として返せるようにする
        log("ERR", f"監視の開始に失敗しました: {e}")

# ─── Tailscale デバイス一覧 ────────────────────────────────────────────────

def get_peers():
    try:
        result = subprocess.check_output(["tailscale", "status", "--json"], timeout=10)
        data   = json.loads(result)
        peers  = []
        for peer in data.get("Peer", {}).values():
            # dns_name: tailscale file cp の宛先解決に使う実際の名前（DNSNameの先頭ラベル）
            # name:     UI表示用のわかりやすい名前（HostNameがあれば優先、スペース等含んでもOK）
            dns_name = peer.get("DNSName", "").rstrip(".").split(".")[0]
            if not dns_name:
                continue
            host_name = peer.get("HostName") or ""
            # iOS/iPadOS 等で HostName が "localhost" になるケースがあるため、その場合は dns_name を表示に使う
            name = host_name if host_name and host_name.lower() != "localhost" else dns_name
            online   = peer.get("Online", False)
            lastseen = "接続中" if online else (peer.get("LastSeen") or "不明")[:16]
            peers.append({
                "name": name,
                "dns_name": dns_name,
                "online": online,
                "lastseen": lastseen,
            })
        peers.sort(key=lambda x: (not x["online"], x["name"]))
        return peers
    except Exception as e:
        return [{"name": f"取得エラー: {e}", "dns_name": "", "online": False, "lastseen": ""}]

# ─── Flask ルート ─────────────────────────────────────────────────────────

@app.route("/")
def index():
    return render_template("template.html", config=config, peers=get_peers())

@app.route("/api/devices")
def api_devices():
    return jsonify(get_peers())

@app.route("/api/config", methods=["GET", "POST"])
def api_config():
    global config
    if request.method == "POST":
        try:
            data = request.get_json(force=True) or {}
            for k in ("watch_folder", "enabled", "target_devices"):
                if k in data:
                    config[k] = data[k]
            save_config()
            start_watching()
            return jsonify({"ok": True})
        except Exception as e:
            log("ERR", f"/api/config 処理中にエラー: {e}")
            traceback.print_exc()
            return jsonify({"ok": False, "error": str(e)}), 500
    return jsonify(config)

@app.route("/api/log")
def api_log():
    with log_lock:
        lines = list(log_buf)
    return jsonify({"lines": lines})

@app.route("/api/log/clear", methods=["POST"])
def api_log_clear():
    with log_lock:
        log_buf.clear()
    return jsonify({"ok": True})

# ─── メイン ───────────────────────────────────────────────────────────────

def get_tailscale_ip() -> str:
    try:
        ip = subprocess.check_output(["tailscale", "ip", "-4"], timeout=5).decode().strip()
        if ip:
            return ip.split("\n")[0]
    except Exception:
        pass
    return "0.0.0.0"

def main():
    if not os.path.exists(TEMPLATE_FILE):
        print(f"[ERR] テンプレートファイルが見つかりません: {TEMPLATE_FILE}", file=sys.stderr)
        sys.exit(1)

    load_config()
    start_watching()
    ts_ip = get_tailscale_ip()
    port  = config.get("port", 3343)
    log("INFO", f"Web UI: http://{ts_ip}:{port}")
    app.run(host="0.0.0.0", port=port, debug=False)

if __name__ == "__main__":
    main()
