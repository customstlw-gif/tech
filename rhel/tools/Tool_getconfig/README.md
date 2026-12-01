# Tool_getconfig（RHEL9 設定情報取得ツール）

定義ファイルに指定したファイル・コマンド結果を一括取得する bash ツールです。

## 使い方

```bash
# root で実行（権限不足の項目は NG としてログに記録されます）
./Tool_getconfig.bash <定義ファイル> [取得種別]

./Tool_getconfig.bash getconfig_rhel9.def            # 全種別を取得（ALL と同じ）
./Tool_getconfig.bash getconfig_rhel9.def CMD        # コマンド結果のみ
./Tool_getconfig.bash getconfig_rhel9.def FILE,CAT   # ファイルコピーと cat のみ
```

| 取得種別（第2引数） | 内容 |
|---|---|
| `FILE` | [FILE] ファイルコピーのみ |
| `CMD` | [CMD] コマンド結果のみ |
| `CAT` | [CAT] ファイル内容のみ |
| `ALL` / 省略 | 全種別 |

- 大文字・小文字は区別しません。カンマ区切りで複数指定できます（例: `FILE,CMD`）。
- 不正な値を指定した場合は異常終了（rc=2）します。

## 出力

| 種別 | 出力先 | 区切り |
|---|---|---|
| [FILE] ファイルコピー | `<OUTPUT_DIR>/file_yyyymmdd/<元のフルパス>` | （階層ごとコピー、権限・SELinuxコンテキスト保持） |
| [CMD] コマンド結果 | `<OUTPUT_DIR>/output_cmd_yyyymmdd.txt`（追記） | `========== <cmd> ==========` |
| [CAT] ファイル内容 | `<OUTPUT_DIR>/output_cat_yyyymmdd.txt`（追記） | `========== <ファイルパス> ==========` |
| ログ | `<LOG_DIR>/Tool_getconfig_yyyymmddhhmm.log` | — |

## 定義ファイル

```ini
[SETTING]
OUTPUT_DIR=/var/tmp/getconfig/{HOSTNAME}   # 必須。{HOSTNAME} はホスト名に置換
LOG_DIR=/var/tmp/getconfig/log             # 省略時は OUTPUT_DIR
CMD_TIMEOUT=120                            # コマンド1件のタイムアウト秒（0=無制限）

[FILE]
/etc/hosts
/etc/sysctl.d

[CMD]
ip -d addr show
rpm -qa | sort

[CAT]
/etc/os-release
/etc/sysctl.d/*.conf
```

- 行頭 `#` はコメント。行末コメントは不可（CMD 内の `#` と区別できないため）
- パスは絶対パス。ワイルドカード（`* ? []`）使用可
- CRLF（Windows で編集した定義ファイル）にも対応

## 戻り値

| rc | 意味 |
|---|---|
| 0 | 正常終了 |
| 1 | 警告終了（取得できなかった項目あり。詳細はログ参照） |
| 2 | 異常終了（引数・取得種別・定義ファイル・出力先の不備） |

## 注意

- 出力ファイルは umask 077 で作成されます（実行ユーザのみ参照可）。
  sudoers や NetworkManager の接続定義などを含むため、取り扱いに注意してください。
- 同日に再実行した場合、output_cmd / output_cat は追記、file_yyyymmdd は上書きになります。
