# Taildrop Auto-Send

指定フォルダを監視し、ファイルが追加されたら選択した Tailscale デバイスへ自動で Taildrop（`tailscale file cp`）送信するサービスです。
Web UI で送信先デバイス・監視フォルダ・有効/無効を設定できます。

- ポート **3343** で公開（Tailscale IP への HTTP 直アクセス）
- systemd サービス（`taildrop-auto`）として常駐

## 構成

| ファイル | 説明 |
|---|---|
| `app.py` | Flask + watchdog によるアプリ本体 |
| `template.html` | Web UI テンプレート |
| `install-taildropauto.sh` | インストールスクリプト（GitHub からソースを取得） |
| `config.json` | 設定ファイル（送信先デバイスなど）。**個人情報のため push 対象外** |

## 必要環境

- Linux（Debian / Ubuntu 想定）
- `python3` / `git`
- Tailscale がインストール済み・接続済み

## インストール

```bash
curl -fsSL -o /tmp/install-taildropauto.sh \
  https://raw.githubusercontent.com/hirogura/taildropautosend/main/install-taildropauto.sh
sudo bash /tmp/install-taildropauto.sh
```

スクリプトは `/opt/taildrop-auto` に GitHub のリポジトリを取得し、仮想環境の作成、依存パッケージのインストール、systemd サービス登録・起動までを行います。

インストール後、表示される URL にアクセスし、送信先デバイスをチェックして「保存して適用」を押してください。

### 更新（アップデート）

```bash
# リポジトリを取得し直してソースを最新版に更新
cd /opt/taildrop-auto && sudo git fetch origin && sudo git reset --hard origin/main
# サービスを再起動
sudo systemctl restart taildrop-auto
```

※ `config.json` は個人情報のため Git の管理対象外です。更新しても設定は保持されます。

## アンインストール

```bash
# 1. サービスを停止・無効化
sudo systemctl stop taildrop-auto
sudo systemctl disable taildrop-auto

# 2. systemd ユニットを削除
sudo rm /etc/systemd/system/taildrop-auto.service
sudo systemctl daemon-reload

# 3. ソースコード・venv・設定を削除（設定も消えるため注意）
sudo rm -rf /opt/taildrop-auto

# 4. 必要に応じて監視フォルダも削除
# sudo rm -rf /opt/lxd-data/images-resize
```

## 管理コマンド

```bash
systemctl status taildrop-auto        # 状態確認
systemctl restart taildrop-auto       # 再起動
journalctl -u taildrop-auto -f        # ログをリアルタイム表示
```

## 連携フロー

```
スマホ写真 → [images フォルダ] → image-resize でリサイズ
          → [images-resize フォルダ] → taildrop-auto で自動送信
```

## ライセンス

このプロジェクトは [MIT License](LICENSE) の下で公開されています。
