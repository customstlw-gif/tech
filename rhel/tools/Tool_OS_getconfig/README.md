# Tool_OS_getconfig（RHEL9 設定情報取得ツール）

定義ファイルに指定したファイル・コマンド結果を一括取得する bash ツールです。

## 使い方

```bash
# root で実行（権限不足の項目は NG としてログに記録されます）
./Tool_OS_getconfig.bash <定義ファイル> [取得種別]

./Tool_OS_getconfig.bash getconfig_rhel9.def            # 全種別を取得（ALL と同じ）
./Tool_OS_getconfig.bash getconfig_rhel9.def CMD        # コマンド結果のみ
./Tool_OS_getconfig.bash getconfig_rhel9.def FILEOUT    # ファイル名指定のコマンド結果のみ
./Tool_OS_getconfig.bash getconfig_rhel9.def FILE,CAT   # ファイルコピーと cat のみ
```

| 取得種別（第2引数） | 内容 |
|---|---|
| `FILE` | [FILE] ファイルコピーのみ |
| `FILEOUT` | [FILEOUT] ファイル名指定のコマンド結果のみ |
| `CMD` | [CMD] コマンド結果のみ |
| `CAT` | [CAT] ファイル内容のみ |
| `ALL` / 省略 | 全種別 |

- 大文字・小文字は区別しません。カンマ区切りで複数指定できます（例: `FILE,CMD`）。
- 不正な値を指定した場合は異常終了（rc=2）します。

## 出力

| 種別 | 出力先 | 区切り |
|---|---|---|
| [FILE] ファイルコピー | `<OUTPUT_DIR>/file_yyyymmdd/<元のフルパス>` | （階層ごとコピー、権限・SELinuxコンテキスト保持） |
| [FILEOUT] コマンド結果（ファイル名指定） | `<OUTPUT_DIR>/file_yyyymmdd/<ファイル名>`（存在時は追記） | （なし） |
| [CMD] コマンド結果 | `<OUTPUT_DIR>/output_cmd_yyyymmdd.txt`（追記） | `========== <cmd> ==========` |
| [CAT] ファイル内容 | `<OUTPUT_DIR>/output_cat_yyyymmdd.txt`（追記） | `========== <ファイルパス> ==========` |
| ログ | `<LOG_DIR>/Tool_OS_getconfig_yyyymmddhhmm.log` | — |

## 定義ファイル

```ini
[SETTING]
OUTPUT_DIR=/var/tmp/getconfig/{HOSTNAME}   # 必須。{HOSTNAME} はホスト名に置換
LOG_DIR=/var/tmp/getconfig/log             # 省略時は OUTPUT_DIR
CMD_TIMEOUT=120                            # コマンド1件のタイムアウト秒（0=無制限）
HUL_DIR=/usr/local/HULFT                   # ユーザ定義変数（{HUL_DIR} で参照）

[ENV]                                      # 最初に読み込む環境変数定義ファイル / 変数定義
/etc/profile.d/hulft.sh
export PATH=$PATH:/opt/jp1ajs2/bin

[FILE]
/etc/hosts
/etc/sysctl.d

[FILEOUT]                                  # <ファイル名>,<コマンド>
cmd/rpm_qa.txt,rpm -qa | sort
hulft/hulenv.txt,env | grep ^HUL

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

### [ENV] 環境変数定義ファイル

- HULFT・JP1 等のミドルウェアの環境変数を、取得処理の前に読み込みます（記述順・複数可）。
- ファイルのパスのほか、`export 変数名=値` / `変数名=値` の形式で変数を直接定義できます。
  - ファイル読込と変数定義は記述順に反映します（ファイルで設定した値を後の行で上書き・追加できます）。
  - `$PATH` などの参照はコマンド実行時に展開します。値に空白を含む場合はシェルと同様に `"` で囲んでください。
  - 構文が不正な変数定義は NG（警告終了 rc=1）とし、その行は使わずに処理を続行します。
- 読み込んだ変数は [CMD] / [FILEOUT] のコマンドに反映されます。`export` の有無は問いません（`set -a` で読込）。
- 取得種別（第2引数）に関わらず常に読み込みます。
- ログには読み込みの成否と、設定された変数名（値は出力しない）を記録します。
- ファイルが存在しない・途中で `exit` する等で読み込めない場合は NG（警告終了 rc=1）とし、そのファイルは使わずに処理を続行します。
- ツール本体の設定（`OUTPUT_DIR` 等）は環境変数ファイルの影響を受けません。

### 変数（{変数名}）

- `[SETTING]` で `OUTPUT_DIR` / `LOG_DIR` / `CMD_TIMEOUT` 以外のキーを書くと、ユーザ定義変数になります。
- 定義した変数と次の組込変数を、全セクション（SETTING・ENV・FILE・FILEOUT・CMD・CAT）で `{変数名}` として参照できます。変数名は大文字で記述します。

| 組込変数 | 値 |
|---|---|
| `{HOSTNAME}` | ホスト名（短縮名） |
| `{DATE}` | 実行日（yyyymmdd） |
| `{OUTPUT_DIR}` | 出力先ディレクトリ（置換後） |
| `{LOG_DIR}` | ログ出力先（置換後） |
| `{FILE_DIR}` | `<OUTPUT_DIR>/file_yyyymmdd` |

- `[SETTING]` 内で変数を参照する場合は、参照する変数を先に定義してください（例: `BASE=/var/tmp` → `OUTPUT_DIR={BASE}/{HOSTNAME}`）。
- 組込変数（HOSTNAME・DATE・FILE_DIR）と同じ名前の変数は定義できません（定義エラー rc=2）。
- 未定義の `{xxx}` と、直前が `$` / `%` のもの（`${VAR}`、rpm の `%{NAME}` 等）は置換しません。

### [FILEOUT] ファイル名指定のコマンド結果出力

- `<ファイル名>,<コマンド>` の形式で記述します。最初のカンマで分割するため、コマンド内のカンマは使用できます。
- 出力先は `<OUTPUT_DIR>/file_yyyymmdd/<ファイル名>` です。`cmd/rpm_qa.txt` のようにサブディレクトリも指定できます（自動作成）。
- 同じファイルが存在する場合は追記します（同日の再実行や、同じファイル名を複数行で指定した場合）。
- 絶対パスも指定できます（例: `{OUTPUT_DIR}/rpm_qa_{DATE}.txt` で OUTPUT_DIR 直下に出力）。
- **出力先は OUTPUT_DIR 配下に限ります。** OUTPUT_DIR の外を指すパスや `..` を含むファイル名は定義エラー（rc=2）です。
  - ※v1.3.0 までは先頭の `/` を無視して file_yyyymmdd 配下に出力していましたが、v1.4.0 から絶対パスとして扱います。

## 戻り値

| rc | 意味 |
|---|---|
| 0 | 正常終了 |
| 1 | 警告終了（取得できなかった項目あり。詳細はログ参照） |
| 2 | 異常終了（引数・取得種別・定義ファイルの書式・出力先の不備） |

## 注意

- 出力ファイルは umask 077 で作成されます（実行ユーザのみ参照可）。
  sudoers や NetworkManager の接続定義などを含むため、取り扱いに注意してください。
- 同日に再実行した場合、output_cmd / output_cat は追記、file_yyyymmdd は上書きになります。
