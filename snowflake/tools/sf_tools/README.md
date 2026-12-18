# Snowflake 構造チェックツール ／ 構成情報 一括取得ツール

Snowflake の移行・復元・リリース作業の品質確認と、構成管理台帳の作成を自動化するツールです。
どちらも **参照系の SQL（SHOW / SELECT / DESC / USE / SET / ALTER SESSION）だけ** を実行します。
SQL ファイルに更新系の文が紛れ込んでも、ツールが実行前に拒否します。

| ツール | 用途 | 出力 |
|---|---|---|
| `sf_struct_check.py snapshot` / `compare` | 移行・復元（クローン / Time Travel / レプリケーション）・リリースの前後や、DEV / PRD 間で、オブジェクト構造・行数・シーケンス値・権限が揃っているかを比較 | `|` 区切りのテキスト（ソート済み）＋比較レポート |
| `sf_getconfig.py` | リファレンス 02章（2-1〜2-5）の構成情報をまとめて取得し、日付ディレクトリに保存 | CSV / SQL（DDL）/ Markdown（テーブル定義書） |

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

## 2. 構造チェックツール（sf_struct_check.py）

### 2-1. 使い方

```bash
# 復元・リリース前後の比較（同じDB）
./Tool_SF_struct_snapshot.sh -c prd -d SAMPLE_DB -r -p -o snap/before
#   …作業…
./Tool_SF_struct_snapshot.sh -c prd -d SAMPLE_DB -r -p -o snap/after
./Tool_SF_struct_compare.sh snap/before snap/after -o snap/report.txt   # 0=差分なし 1=差分あり

# クローン元とクローン先の比較（DB名が違う → --mask-db で <DB> に置換）
./Tool_SF_struct_snapshot.sh -c prd -d SAMPLE_DB              --mask-db -r -o snap/src
./Tool_SF_struct_snapshot.sh -c prd -d SAMPLE_DB_BK_20261219  --mask-db -r -o snap/clone

# DEV と PRD の比較（接頭辞が違う → -N で置換）
./Tool_SF_struct_snapshot.sh -c dev -d DEV_SAMPLE_DB -N DEV_=ENV_ -a -o snap/dev
./Tool_SF_struct_snapshot.sh -c prd -d PRD_SAMPLE_DB -N PRD_=ENV_ -a -o snap/prd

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

### 2-2. SQL ファイルとチェック項目（`sql/struct/`）

| ファイル | 取得内容 |
|---|---|
| `struct_objects.sql` | スキーマ、テーブル（通常・TRANSIENT・外部・イベント等）の列定義、ビュー／マテビュー、関数、プロシージャ、シーケンス、ステージ、ファイル形式、パイプ（INFORMATION_SCHEMA）。ストリーム、タスク、ダイナミックテーブル、アラート、マスキング／行アクセスポリシー、タグ、DBロール（SHOW）。定義・コメントは md5 化して比較 |
| `struct_db.sql` | DB の属性（TRANSIENT・保持日数・コメント）、DB・スキーマに明示設定されたパラメータ |
| `struct_rowcount.sql` | テーブルごとの ROW_COUNT（＋`COUNT(*)`、`HASH_AGG(*)`）、シーケンスの NEXT_VALUE・INCREMENT |
| `struct_grants.sql` | DB・スキーマ・オブジェクトへの権限、DB単位／スキーマ単位の FUTURE GRANTS |
| `struct_account.sql` | アカウント単位の構成（作成日時・状態・最終ログインなど環境で変わる列は除外） |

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

## 3. 構成情報 一括取得ツール（sf_getconfig.py）

### 3-1. 使い方

```bash
./Tool_SF_getconfig.sh -c prd                         # 全カテゴリ
./Tool_SF_getconfig.sh -c prd table priv -d SAMPLE_DB # 指定カテゴリだけ（順不同）
TARGET_DBS=SAMPLE_DB TARGET_SCHEMAS='SALES|MASTER' CSV_BOM=yes ./Tool_SF_getconfig.sh -c prd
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

## 4. 共通仕様

- **終了コード**：0=正常（compare は差分なし）、1=一部取得失敗（compare は差分あり）、2=設定・接続・引数エラー
- 権限不足や未提供の機能（`optional=yes` のブロック）は警告としてスキップし、処理を続けます。
- クエリには `QUERY_TAG = sf_tools:struct_check` / `sf_tools:getconfig` が付きます（QUERY_HISTORY での追跡用）。
- SQL は `sql/` 配下のファイルを編集して追加・変更できます。`-- @@ 名前 オプション` で始まるブロックが1単位です。
  `<% db %>` などのプレースホルダは Snowflake CLI の `-D` と同じ書式なので、`snow sql -f ... -D "db=SAMPLE_DB"` でも直接実行できます。

## 5. 動作確認状況

`tests/test_offline.py`（`pip install sqlglot` が必要）で、SQL の構文・読み取り専用チェック、モック接続での一連の処理、
比較レポート、生成 DDL を確認済みです。**実際の Snowflake アカウントでの確認はまだです**。
初回は検証環境で `-v` を付けて実行し、`snapshot.log` / `logs/getconfig.log` のエラー・警告を確認してください
（Snowflake のバージョンによって SHOW の列が異なる場合は、該当列が空欄になります）。
