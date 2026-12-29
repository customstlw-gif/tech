# Snowflake 構造チェックツール ／ 構成情報 一括取得ツール ／ 定義監査ツール

Snowflake の移行・復元・リリース作業の品質確認と、構成管理台帳の作成を自動化するツールです。
どちらも **参照系の SQL（SHOW / SELECT / DESC / USE / SET / ALTER SESSION）だけ** を実行します。
SQL ファイルに更新系の文が紛れ込んでも、ツールが実行前に拒否します。

| ツール | 用途 | 出力 |
|---|---|---|
| `Tool_SF_struct_snapshot.py` / `Tool_SF_struct_compare.py` | 移行・復元（クローン / Time Travel / レプリケーション）・リリースの前後や、DEV / PRD 間で、オブジェクト構造・行数・シーケンス値・権限が揃っているかを比較 | `|` 区切りのテキスト（ソート済み）＋比較レポート |
| `Tool_SF_getconfig.py` | リファレンス 02章（2-1〜2-5）の構成情報をまとめて取得し、日付ディレクトリに保存 | CSV / SQL（DDL）/ Markdown（テーブル定義書） |
| `Tool_SF_def_audit.py` | 全DBの PROCEDURE / UDF / TASK / STREAMLIT の定義を日次で取得し（1定義＝1ファイル）、前日分と比較して **未承認の変更（改ざん）** を検知 | 定義ファイル（.sql / .txt）＋マニフェスト（SHA-256）＋差分レポート |

### ファイル構成と命名規約

メインスクリプトは `Tool_SF_<xxx>.py`、そこから使う SQL・ライブラリ・設定・起動スクリプトは `Tool_SF_<xxx>_…` とし、
ファイル名の `<xxx>` でどのツールのものか分類できるようにしています（`common` は全ツール共通、`test` はテスト）。

```
sf_tools/
├─ Tool_SF_struct_snapshot.py              B 構造チェック：スナップショット取得（メイン）
├─ Tool_SF_struct_compare.py               B 構造チェック：比較（メイン）
├─ lib/Tool_SF_struct_lib.py               B の本体（snapshot / compare 共通）
├─ sql/Tool_SF_struct_{objects,db,rowcount,grants,account}.sql
├─ Tool_SF_getconfig.py                    C 構成情報 一括取得（メイン）
├─ sql/Tool_SF_getconfig_{objects,ddl,table_def,privileges,settings}.sql
├─ Tool_SF_def_audit.py                    D 定義監査（メイン）
├─ Tool_SF_def_audit_run.sh / _run.bat     D の起動スクリプト（cron / タスク スケジューラ用）
├─ Tool_SF_def_audit.ini.sample            D の設定雛形
├─ Tool_SF_def_audit_approved_changes.csv.sample
├─ sql/Tool_SF_def_audit_setup_role.sql    D の監査用ロール・権限付与サンプル（手作業で実行）
├─ lib/Tool_SF_common.py                   共通ライブラリ（接続・参照系 SQL 以外の拒否・SQL ブロック解析）
├─ tests/Tool_SF_test_offline.py           オフラインテスト
├─ requirements.txt
└─ README.md
```

---

## 1. 準備

```bash
pip install -r requirements.txt          # snowflake-connector-python
```

接続情報は Snowflake CLI と同じ `~/.snowflake/connections.toml`（または `config.toml`）の接続名で指定します。
パスワードをコマンドラインや環境変数に書く必要はありません（キーペア認証・SSO 推奨）。

```toml
# ~/.snowflake/connections.toml の例（キーペア認証）
[prd]
account = "myorg-myaccount"
user = "SAMPLE_SVC_READER"
authenticator = "SNOWFLAKE_JWT"
private_key_file = "/home/<ユーザー>/.ssh/snowflake_rsa_key.p8"
role = "SAMPLE_AUDITOR"
warehouse = "SAMPLE_WH"
```

**必要な権限（目安）**：対象DB・スキーマの USAGE、オブジェクトの参照権限、`SHOW USERS` / `SHOW GRANTS` 用に
MANAGE GRANTS 相当（SECURITYADMIN 配下のロール等）。INFORMATION_SCHEMA を参照するため **ウェアハウスが必要** です（XSMALL で十分）。
ビューの定義本文（VIEW_DEFINITION）は所有ロール以外では参照できないため、比較には列定義も併用しています。

---

## 2. 構造チェックツール（Tool_SF_struct_snapshot.py / Tool_SF_struct_compare.py）

### 2-1. 使い方

```bash
# 復元・リリース前後の比較（同じDB）
python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB -r -p -o snap/before
#   …作業…
python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB -r -p -o snap/after
python3 Tool_SF_struct_compare.py snap/before snap/after -o snap/report.txt   # 0=差分なし 1=差分あり

# クローン元とクローン先の比較（DB名が違う → --mask-db で <DB> に置換）
python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB              --mask-db -r -o snap/src
python3 Tool_SF_struct_snapshot.py -c prd -d SAMPLE_DB_BK_20261219  --mask-db -r -o snap/clone

# DEV と PRD の比較（接頭辞が違う → -N で置換）
python3 Tool_SF_struct_snapshot.py -c dev -d DEV_SAMPLE_DB -N DEV_=ENV_ -a -o snap/dev
python3 Tool_SF_struct_snapshot.py -c prd -d PRD_SAMPLE_DB -N PRD_=ENV_ -a -o snap/prd

# diff でも比較できます（meta.txt と snapshot.log は比較対象外）
diff -r -x meta.txt -x snapshot.log -x objects_inventory.csv snap/before snap/after
```

| オプション | 内容 |
|---|---|
| `-c` | 接続名（省略時は `SF_CONNECTION` か既定接続） |
| `-d` | 対象DB（カンマ区切り。省略時は共有DB・システムDB・個人DB以外の全DB） |
| `-s` / `-x` | 対象 / 除外スキーマの正規表現（**完全一致**・大文字小文字無視。例 `-x 'WORK\|TMP_.*'`） |
| `-o` | 出力先ディレクトリ（必須） |
| `-r` | 行数（メタデータの ROW_COUNT）とシーケンス値も取得 |
| `--exact` | `COUNT(*)` でも件数を取得（`-r` を含む） |
| `-H` | `HASH_AGG(*)` でテーブルの **内容** の一致も確認（全件スキャンのため課金に注意） |
| `-p` | DB内の権限（OBJECT_PRIVILEGES / TABLE_PRIVILEGES）と FUTURE GRANTS も比較 |
| `-a` | アカウント単位（DB一覧・WH・ロール・ロール階層・ユーザー・リソースモニター・ネットワークポリシー・統合・共有・アカウントパラメータ） |
| `--per-schema` | INFORMATION_SCHEMA をスキーマ単位で問い合わせる（オブジェクトが多く *Information schema query returned too much data* になる場合） |
| `--mask-db` | 出力中のDB名を `<DB>` に置換（対象DBが1つのときのみ） |
| `-N 旧=新` | 出力中の文字列を置換（複数可） |
| `--role` / `--warehouse` / `--timeout` | 使用ロール・ウェアハウス・1文のタイムアウト秒（既定 300） |

### 2-2. SQL ファイルとチェック項目（`sql/Tool_SF_struct_*.sql`）

| ファイル | 取得内容 |
|---|---|
| `Tool_SF_struct_objects.sql` | スキーマ、テーブル（通常・TRANSIENT・外部・イベント等）の列定義、ビュー／マテビュー、関数、プロシージャ、シーケンス、ステージ、ファイル形式、パイプ（INFORMATION_SCHEMA）。ストリーム、タスク、ダイナミックテーブル、アラート、マスキング／行アクセスポリシー、タグ、DBロール、**Streamlit**（SHOW）。定義・コメントは md5 化して比較。Streamlit は `DESCRIBE STREAMLIT` の主要項目とソースファイル一覧（パス・サイズ・md5）を定義として比較し、アプリのコード変更も検知 |
| `Tool_SF_struct_db.sql` | DB の属性（TRANSIENT・保持日数・コメント）、DB・スキーマに明示設定されたパラメータ |
| `Tool_SF_struct_rowcount.sql` | テーブルごとの ROW_COUNT（＋`COUNT(*)`、`HASH_AGG(*)`）、シーケンスの NEXT_VALUE・INCREMENT |
| `Tool_SF_struct_grants.sql` | DB・スキーマ・オブジェクトへの権限、DB単位／スキーマ単位の FUTURE GRANTS |
| `Tool_SF_struct_account.sql` | アカウント単位の構成（作成日時・状態・最終ログインなど環境で変わる列は除外） |

### 2-3. 出力

| ファイル | 形式（ヘッダなし・`\|` 区切り・ソート済み） |
|---|---|
| `objects_count.txt` | DB\|スキーマ\|種別\|件数 |
| `objects_list.txt` | DB\|スキーマ\|種別\|名前\|属性\|定義md5\|コメントmd5 |
| `objects_inventory.csv` | 閲覧用（ヘッダつき CSV・定義本文つき。比較対象外） |
| `db.txt` | DB\|区分\|キー\|値 |
| `rowcount.txt` / `sequence.txt` / `hash.txt` | `-r` / `--exact` / `-H` 指定時 |
| `grants.txt` / `account.txt` | `-p` / `-a` 指定時 |
| `meta.txt` / `snapshot.log` | 取得日時・接続先・オプション・件数 / 実行ログ（比較対象外） |

**比較時の注意（Snowflake 特有）**

- ゼロコピークローンでは **DB 自体への権限はコピーされません**（配下オブジェクトの権限はコピーされます）。また、クローンしたタスクは SUSPENDED になります。
- シーケンスは欠番を許容します。復元後の NEXT_VALUE が復元元 **以上** であることを確認してください。
- ROW_COUNT は通常テーブルでは正確なメタデータ値です（PostgreSQL の推定件数とは異なります）。

---

## 3. 構成情報 一括取得ツール（Tool_SF_getconfig.py）

### 3-1. 使い方

```bash
python3 Tool_SF_getconfig.py -c prd                         # 全カテゴリ
python3 Tool_SF_getconfig.py -c prd table priv -d SAMPLE_DB # 指定カテゴリだけ（順不同）
TARGET_DBS=SAMPLE_DB TARGET_SCHEMAS='SALES|MASTER' CSV_BOM=yes python3 Tool_SF_getconfig.py -c prd
```

| カテゴリ | リファレンス | 取得内容 |
|---|---|---|
| `objects` | 2-1 | WH・DB・リソースモニター・統合・ネットワークポリシー・共有・レプリケーション／フェイルオーバーグループ、DBごとのスキーマ・テーブル・ビュー・ダイナミックテーブル・ステージ・パイプ・ストリーム・タスク・関数・ポリシー・タグ等（SHOW の結果をそのまま CSV） |
| `ddl` | 2-2 | DB単位の GET_DDL（スキーマ指定時はスキーマ単位）、指定テーブル（`-t` / `TARGET_TABLES`）。WH・ロールと権限・ユーザー（**パスワード・鍵なし**）の DDL を SHOW から生成 |
| `table` | 2-3 | テーブル・カラム・ビュー・制約・主キー／一意キー／外部キー・関数・プロシージャ・シーケンス・ステージ・ファイル形式・パイプ、棚卸し件数、**主キーなしテーブル**、テーブルごとの定義書（Markdown） |
| `priv` | 2-4 | ロール、ロールへの付与（SHOW GRANTS・実行時点）、ユーザー、ユーザーへの付与、DBロール、FUTURE GRANTS、オブジェクト権限、ポリシー適用先。**ロール継承の展開**・**ユーザーが実質使えるロール** |
| `settings` | 2-5 | アカウント情報、アカウントパラメータ（全件・変更分）、DB・スキーマ・WH・ユーザー単位の上書き、動作変更バンドル。**前回取得分との差分** |

| 環境変数 / オプション | 内容 |
|---|---|
| `SF_CONNECTION` / `-c` | 接続名 |
| `SF_ROLE` / `SF_WAREHOUSE` | 使用ロール・ウェアハウス |
| `TARGET_DBS` / `-d` | 対象DB（カンマ区切り） |
| `TARGET_SCHEMAS` / `-s`、`EXCLUDE_SCHEMAS` / `-x` | 対象・除外スキーマの正規表現（完全一致） |
| `TARGET_TABLES` / `-t` | DDL を個別取得するテーブル（`DB.SCHEMA.TABLE`、カンマ区切り） |
| `OUTPUT_DIR` / `-o` | 出力ルート（既定 `./output`） |
| `CSV_BOM=yes` / `--bom` | Excel 向けに BOM 付き CSV |
| `--per-schema` / `--no-diff` / `--date yyyymmdd` | スキーマ単位で問い合わせ / 差分を作らない / 出力日付を指定 |

### 3-2. 出力

```
output/yyyymmdd/
├─ objects/            2-1  SHOW の結果（*.csv）
├─ ddl/                2-2  <DB>.sql、<DB>/<SCHEMA>.sql、tables/、account_*.sql
├─ table_definitions/  2-3  tables.csv ほか、<DB>/index.md、<DB>/<SCHEMA>/<TABLE>.md
├─ privileges/         2-4  roles.csv、grants_to_roles.csv、role_inheritance.csv ほか
├─ settings/           2-5  parameters_account*.csv、parameters_override.csv ほか
└─ logs/               getconfig.log、diff_from_<前回日付>.txt
```

- 同日に再実行すると上書きします。ディレクトリは 0700、ファイルは 0600 で作成します。
- 出力にはロール・ユーザー・ネットワークポリシー等が含まれます。保存先の管理に注意してください（メールアドレス・氏名・最終ログインは出力しません）。

---

## 4. 定義監査ツール（Tool_SF_def_audit.py）

全DB（共有DB・アプリDB・`SNOWFLAKE` を除く）の **PROCEDURE / UDF / TASK / STREAMLIT** の定義を日次で取得し、
**1定義＝1ファイル**で保存します。前回分と比較して、承認されていない追加・変更・削除（改ざん）を検知する監査用の運用ツールです。
RHEL 9 と Windows Server 2025 の両方で動き、どちらで取得しても比較結果は同じになります（UTF-8・改行 LF 固定）。

### 4-1. 使い方

```bash
cp Tool_SF_def_audit.ini.sample Tool_SF_def_audit.ini       # 接続名・対象・保存先を編集
cp Tool_SF_def_audit_approved_changes.csv.sample Tool_SF_def_audit_approved_changes.csv   # 承認済み変更の一覧

python3 Tool_SF_def_audit.py -c Tool_SF_def_audit.ini                    # 取得 + 前回比較（日次運用）
python3 Tool_SF_def_audit.py -c Tool_SF_def_audit.ini --mode snapshot    # 取得のみ
python3 Tool_SF_def_audit.py -c Tool_SF_def_audit.ini --mode compare --date 20261219 --base-date 20261201
python3 Tool_SF_def_audit.py -c Tool_SF_def_audit.ini --mode verify      # 保存済み全スナップショットの改ざん検証
```

日次運用は起動スクリプトから実行します（設定ファイルは既定で `Tool_SF_def_audit.ini`、環境変数 `SF_DEF_AUDIT_CONF` で変更可）。
- RHEL（cron）：`10 6 * * * /opt/sf_tools/Tool_SF_def_audit_run.sh >/dev/null 2>&1`
- Windows（タスク スケジューラ）：`schtasks /Create /TN Tool_SF_def_audit /TR "D:\sf_tools\Tool_SF_def_audit_run.bat" /SC DAILY /ST 06:10`

| 取得方法 | 内容 |
|---|---|
| PROCEDURE / FUNCTION / TASK | `SHOW PROCEDURES` / `SHOW USER FUNCTIONS` / `SHOW TASKS` で一覧 → 1件ずつ `GET_DDL(<種別>, <完全修飾名(引数型)>, TRUE)` |
| STREAMLIT | `GET_DDL`（対応環境のみ）＋ `DESCRIBE STREAMLIT`（url_id など毎回変わる項目は除外）＋ ソースファイル一覧（`LIST` のパス・サイズ・md5）。`embed_source = true` でソース本体も埋め込み |
| 件数の突き合わせ | `SNOWFLAKE.ACCOUNT_USAGE.PROCEDURES / FUNCTIONS` の件数と取得件数を比較し、**権限不足で見えていない定義**を検出 |

### 4-2. 判定と終了コード

| 終了コード | 判定 | 条件 |
|---|---|---|
| 0 | OK | 差分なし、または全差分が承認済み |
| 1 | ALERT | 未承認の追加・変更・削除あり、または保存スナップショットの改ざんを検知 |
| 2 | ERROR | 接続失敗・設定不備など |
| 3 | WARNING | 未承認変更はないが、取得失敗・比較不可・**取得漏れの疑い**がある |

取得に失敗した定義（権限の剥奪・一時的な障害）は「削除」と判定せず、「要確認」として別枠で報告します。

### 4-3. 出力

```
Tool_SF_def_audit_data/
├─ snapshots/YYYYMMDD/
│   ├─ _manifest.json        全定義の SHA-256・取得失敗・件数突き合わせ・前回マニフェストの SHA-256（ハッシュチェーン）
│   ├─ _manifest.sha256      別システム（WORM ストレージ等）にも保管推奨
│   └─ <DB>/<SCHEMA>/{PROCEDURE,FUNCTION,TASK,STREAMLIT}/<ファイル名>
├─ snapshots/YYYYMMDD.superseded_HHMMSS/   同日再実行で退避した旧結果（削除しない）
└─ reports/YYYYMMDD/
    ├─ summary.txt           判定・件数・未承認の変更・要確認
    ├─ changes.csv           差分一覧（UTF-8 BOM 付き・Excel 向け）
    ├─ result.json           判定結果（他システム連携用）
    └─ diffs/<定義ファイルの相対パス>.diff
```

承認ファイル（`Tool_SF_def_audit_approved_changes.csv`）は、検知日が `valid_from`〜`valid_to` に入り、種別・DB・スキーマ・名前・変更種別が一致すれば「承認済」にします（`*` `?` のワイルドカード可）。

### 4-4. 定義ファイルの命名規約

同じ定義は毎日・どの OS で取得しても同じパスになり、異なる定義は決して同じパスにならないように命名します。
比較はマニフェストのキー `<種別>|<DB>|<スキーマ>|<名前>(<引数型>)` で行い、ファイル名はそこから機械的に作る派生値です。

```
<DB>/<SCHEMA>/<種別>/<名前>[-<引数型1>-<引数型2>…][~<HASH>].sql   … PROCEDURE / FUNCTION / TASK（GET_DDL）
<DB>/<SCHEMA>/STREAMLIT/<名前>[~<HASH>].txt                       … STREAMLIT（DDL・DESCRIBE・ソース一覧）
```

| 規則 | 内容 |
|---|---|
| 区切り文字 | `-`（名前と引数型・引数型どうし）、`~`（ハッシュ）、`.`（拡張子）は区切り専用。名前・引数型の中には出現させない |
| 標準識別子 | `^[A-Z_][A-Z0-9_]*$` に一致し Windows 予約名（`CON` `NUL` `COM1` など）でなければそのまま使う |
| 非標準識別子 | 小文字・`$`・空白・記号・日本語・予約名を含む名前は、NFC 正規化 → 英数字・`_`・ASCII 以外の文字以外を `_` に置換 → `~HASH8` を付ける（大文字小文字だけ違う名前も Windows 上で別ファイルになる） |
| 引数型 | 型だけを宣言順に `-` でつなぐ（引数名は含めない・型名は略さない）。`[ ]`（省略可能引数）は外し、空白削除、`(` `,` → `_`、`)` 削除。引数なしは付けない |
| 特殊な引数型 | 単純な型（`VARCHAR`、`VECTOR(FLOAT, 256)` など）以外（構造化型 `OBJECT("my-key" VARCHAR)`・入れ子の括弧など）は、変換で情報が欠けるため `~HASH8` を付ける |
| HASH | 変換前の正確な文字列（ファイル名は `名前(型1, 型2)`、ディレクトリは識別子）の SHA-256 先頭8桁。同じディレクトリで衝突した場合は、**衝突した全員**を16桁にする（取得順に左右されない） |
| 長さ | ディレクトリ名 100 バイト、ファイル名（拡張子除く）120 バイトを超えたら切り詰めて `~HASH8` |

| Snowflake 上のオブジェクト | ファイルパス |
|---|---|
| `SALES_DB.ETL.SP_LOAD_ORDERS(VARCHAR, NUMBER)` | `SALES_DB/ETL/PROCEDURE/SP_LOAD_ORDERS-VARCHAR-NUMBER.sql` |
| `SALES_DB.ETL.SP_LOAD_ORDERS()`（上のオーバーロード） | `SALES_DB/ETL/PROCEDURE/SP_LOAD_ORDERS.sql` |
| `SALES_DB.ETL."sp_load_orders"(VARCHAR, NUMBER)` | `SALES_DB/ETL/PROCEDURE/sp_load_orders-VARCHAR-NUMBER~25b490c4.sql` |
| `DWH.MART.F_SIM(VECTOR(FLOAT, 256))` | `DWH/MART/FUNCTION/F_SIM-VECTOR_FLOAT_256.sql` |
| `DWH."Raw Data".T_DAILY_LOAD`（タスク） | `DWH/Raw_Data~f7820579/TASK/T_DAILY_LOAD.sql` |
| `DWH.MART."日次_売上集計"`（タスク） | `DWH/MART/TASK/日次_売上集計~d72b22fb.sql` |
| `DWH.MART.CON`（タスク・Windows 予約名） | `DWH/MART/TASK/CON~a3dbc4b6.sql` |
| `DWH.APP."Sales App:v2"`（Streamlit） | `DWH/APP/STREAMLIT/Sales_App_v2~bd0046c8.txt` |

Windows では最長ケースでパス長が 260 文字を超えるため、`LongPathsEnabled` を有効にするか、`base_dir` を `D:\sfa` のような短いパスにしてください。

### 4-5. 権限の制約

| 制約 | 内容・対策 |
|---|---|
| 見えない定義は取得できない | `SHOW` は実行ロールに権限があるオブジェクトしか返さず、GET_DDL も同じ最小権限が必要です。付与漏れの定義は**エラーにならずに監査対象から漏れる**ため、件数の突き合わせ（`[completeness]`）で検出します |
| 必要な権限 | DB・スキーマの USAGE に加えて、PROCEDURE / UDF は USAGE、TASK は MONITOR、STREAMLIT は USAGE（旧方式はステージの READ）。FUTURE GRANTS も必ず付与（スキーマ単位の FUTURE GRANTS がある DB ではスキーマ単位でも）。`sql/Tool_SF_def_audit_setup_role.sql` 参照 |
| SECURE 指定 | SECURE の UDF / プロシージャは所有ロール以外では本文が見えません。本文まで監査するなら所有ロールの上位ロールで実行します（レポートに件数を表示） |
| USAGE = 実行可能 | プロシージャの USAGE は CALL も兼ねます（所有者権限のプロシージャは所有者の権限で動く）。監査ロールにウェアハウスを付与しないことで抑止する案は要検証。件数の突き合わせにはウェアハウスが必要なため、トレードオフになります |
| ロール階層 | SYSADMIN に付与されていない独自ロールが所有するオブジェクトは、上位ロールでも見えません |
| 認証 | Snowflake はサービスユーザーのパスワード認証を廃止しています。キーペア認証（`connections.toml` の `SNOWFLAKE_JWT`）を使います |
| 対象外 | 共有DB・アプリDB（定義取得不可）、IMPORTS で参照するステージ上の JAR・.py の中身（DDL 上のパス変更のみ検知）。1日のうちに変更して元に戻した場合は検知できません（`ACCESS_HISTORY` / `QUERY_HISTORY` で補完） |

### 4-6. 改ざん対策

- 全ファイルの SHA-256 を `_manifest.json` に記録し、前回マニフェストのハッシュも持たせて**ハッシュチェーン**にしています。日次比較時に今回・前回を検証し、`--mode verify` で全期間を検証できます。
- サーバ上のファイルをすべて書き換えられると検知できないため、出力先は監査担当以外が書き込めない場所にし、`_manifest.sha256` を別システムにも保管してください。承認ファイルの更新権限も変更管理担当に限定してください。

---

## 5. 共通仕様

- **終了コード**：0=正常（compare は差分なし）、1=一部取得失敗（compare は差分あり）、2=設定・接続・引数エラー（Tool_SF_def_audit は 4-2 のとおり 3=要確認 を追加）
- 権限不足や未提供の機能（`optional=yes` のブロック）は警告としてスキップし、処理を続けます。
- クエリには `QUERY_TAG = Tool_SF_struct` / `Tool_SF_getconfig` / `Tool_SF_def_audit` が付きます（QUERY_HISTORY での追跡用）。
- SQL は `sql/` 配下のファイルを編集して追加・変更できます。`-- @@ 名前 オプション` で始まるブロックが1単位です。
  `<% db %>` などのプレースホルダは Snowflake CLI の `-D` と同じ書式なので、`snow sql -f ... -D "db=SAMPLE_DB"` でも直接実行できます。

## 6. 動作確認状況

`tests/Tool_SF_test_offline.py`（`pip install sqlglot` が必要）で、SQL の構文・読み取り専用チェック、モック接続での一連の処理、
比較レポート、生成 DDL、定義監査（命名規約・承認照合・取得失敗・取得漏れの疑い・改ざん検知）、
命名規約の網羅検証（紛らわしい名前 1 万件超で重複・Windows 不可文字なし）を確認済みです。**実際の Snowflake アカウントでの確認はまだです**。
初回は検証環境で `-v` を付けて実行し、`snapshot.log` / `logs/getconfig.log` のエラー・警告を確認してください
（Snowflake のバージョンによって SHOW の列が異なる場合は、該当列が空欄になります）。
