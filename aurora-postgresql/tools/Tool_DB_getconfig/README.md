# Tool_DB_getconfig（Aurora PostgreSQL 構成情報 一括取得ツール）

「Aurora PostgreSQL 運用コマンド リファレンス」の **02 構成情報の取得** を、項目ごとのスクリプトで一括取得します。
取得は参照のみです（DB は読み取り専用トランザクション、AWS は Describe / List 系 API のみ）。

## 1. 構成

```
Tool_DB_getconfig/
├── Tool_DB_getconfig_run_all.sh      # 下記をまとめて実行（引数で絞り込み）
├── Tool_DB_getconfig_aws.sh          # [aws]      2-1〜2-3, 2-6 AWS 側の設定・パラメータグループを JSON で一括保存
├── Tool_DB_getconfig_ddl_roles.sh    # [ddl]      2-3 DDL（スキーマ定義）とロール定義の出力
├── Tool_DB_getconfig_table_def.sh    # [table]    2-4 テーブル・カラム定義書の作成
├── Tool_DB_getconfig_privileges.sh   # [priv]     2-5 権限構成の取得
├── Tool_DB_getconfig_settings.sh     # [settings] 2-6 DB 内で有効な設定値／接続中のインスタンス・バージョン
├── lib/Tool_DB_common.sh             # 共通関数
└── certs/                            # RDS CA バンドル（global-bundle.pem）を配置
```

`[ ]` 内は `Tool_DB_getconfig_run_all.sh` に渡す引数名です。以降の表でも、この名前で各スクリプトを表します。

| スクリプト | 接続先 | 必要なツール |
|---|---|---|
| aws | AWS API | AWS CLI v2（jq があれば前回差分を整形して比較） |
| ddl | DB | psql, pg_dump, pg_dumpall（Aurora と同じかそれ以上のメジャー版） |
| table, priv, settings | DB | psql |

bash 4.4 以上が必要です。

## 2. 設定

各スクリプトの冒頭に「設定」欄があります。**設定欄を編集する**か、**同名の環境変数**で指定します（環境変数が優先されます）。
`Tool_DB_getconfig_run_all.sh` の設定欄に書いた値は、各スクリプトに環境変数として引き継がれます。

### 2.1 接続先（libpq の環境変数）

| 変数 | 内容 | 既定値 |
|---|---|---|
| `PGHOST` | エンドポイント。参照のみなのでリーダーエンドポイント（`cluster-ro-`）を推奨 | なし（必須） |
| `PGPORT` | ポート | 5432 |
| `PGDATABASE` | 接続する DB | なし（必須） |
| `PGUSER` | DB ユーザー | なし（必須。Secrets Manager 利用時はシークレットの username） |
| `PGSSLMODE` | SSL モード | verify-full |
| `PGSSLROOTCERT` | CA 証明書 | `<スクリプト格納先>/certs/global-bundle.pem` |

CA バンドルの取得:
```bash
curl -o certs/global-bundle.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
```

### 2.2 認証（パスワードはスクリプトに書かない）

| 方式 | 設定 |
|---|---|
| ~/.pgpass（既定） | `host:port:database:user:password` を記載し `chmod 600 ~/.pgpass` |
| IAM データベース認証 | `PG_IAM_AUTH=yes`。トークンは 10 分ごと・接続先ごとに再発行 |
| AWS Secrets Manager | `PG_SECRET_ID=<シークレットの ARN または名前>`。実行中だけ 0600 の一時 pgpass を作り、終了時に削除 |

### 2.3 AWS（aws）

| 変数 | 内容 | 既定値 |
|---|---|---|
| `CLUSTER_ID` | クラスター識別子 | なし（必須） |
| `AWS_REGION` | リージョン | ap-northeast-1 |
| `AWS_PROFILE` | プロファイル（空なら EC2 インスタンスロール等の既定の認証情報） | 空 |

### 2.4 出力・対象の絞り込み

| 変数 | 対象 | 内容 | 既定値 |
|---|---|---|---|
| `OUTPUT_DIR` | 全部 | 出力先。相対パスはスクリプト格納先から | output |
| `RUN_DATE` | 全部 | 日付ディレクトリ名（yyyymmdd） | 実行日 |
| `CSV_BOM` | table, priv, settings | `yes` で UTF-8 BOM を付与（Excel でそのまま開く場合） | no |
| `TARGET_DBS` | ddl, table, priv, settings | 対象 DB（カンマ/空白区切り）。`ALL` で接続可能な全 DB | `PGDATABASE` |
| `TARGET_SCHEMAS` / `EXCLUDE_SCHEMAS` | ddl, table, priv | 対象／除外スキーマ（カンマ区切り、大文字小文字を区別） | 空（システムスキーマ以外すべて） |
| `DIFF_WITH_PREVIOUS` | aws | 過去日付の取得分と差分を取る | yes |
| `INCLUDE_ALL_PARAMS` | aws | 既定値を含む全パラメータも保存 | yes |
| `INCLUDE_ENGINE_DEFAULTS` | aws | エンジン既定値（family 単位）も保存 | no |
| `PARAM_NAMES` | aws | 個別に確認するパラメータ（例: `"work_mem max_connections"`） | 空 |
| `SPLIT_BY_SCHEMA` | ddl | スキーマ単位の DDL も出力 | yes |
| `DDL_TABLES` | ddl | テーブル単位の DDL（例: `"app.orders app.customers"`） | 空 |
| `EXPORT_ROLES` | ddl | ロール定義を出力 | yes |
| `TABLE_DOC_MD` | table | Markdown の定義書を作成 | yes |
| `INCLUDE_EXTENSION_OBJECTS` | priv | 拡張機能が作成した関数の権限も出力 | no |
| `DB_HOSTS` | settings | 設定値を取得するエンドポイント（インスタンスエンドポイントを並べると全インスタンス分） | `PGHOST` |

## 3. 実行例

```bash
# 一括実行
export CLUSTER_ID=sample-aurora-cluster
export PGHOST=sample-aurora-cluster.cluster-ro-xxxxxxxx.ap-northeast-1.rds.amazonaws.com
export PGDATABASE=sample_db PGUSER=collector
./Tool_DB_getconfig_run_all.sh

# 一部だけ実行（定義書と権限）
./Tool_DB_getconfig_run_all.sh table priv

# 単体実行・全 DB 対象・Excel 向け
TARGET_DBS=ALL CSV_BOM=yes ./Tool_DB_getconfig_table_def.sh

# 全インスタンスの設定値（インスタンスエンドポイントを列挙）
DB_HOSTS="inst-1.xxxx.ap-northeast-1.rds.amazonaws.com inst-2.xxxx.ap-northeast-1.rds.amazonaws.com" \
  ./Tool_DB_getconfig_settings.sh
```

`Tool_DB_getconfig_run_all.sh` の引数:

| 引数 | 別名 | 実行するスクリプト |
|---|---|---|
| `aws` | — | Tool_DB_getconfig_aws.sh |
| `ddl` | `ddl_roles` | Tool_DB_getconfig_ddl_roles.sh |
| `table` | `table_def` | Tool_DB_getconfig_table_def.sh |
| `priv` | `privileges` | Tool_DB_getconfig_privileges.sh |
| `settings` | — | Tool_DB_getconfig_settings.sh |

引数を省略するとすべて実行します。実行順は引数の順番によらず上の表の順です。不明な引数を指定すると、何も実行せずに終了コード 2 で終了します。

cron 例（毎日 7:00 に取得、失敗時は syslog に記録）:
```
0 7 * * * /opt/Tool_DB_getconfig/Tool_DB_getconfig_run_all.sh >/dev/null 2>&1 || logger -t aurora-config "collect failed"
```

**終了コード**: 0 = 全件成功 / 1 = 一部失敗（取得できたものは保存済み）/ 2 = 設定・接続・引数エラー（何も取得していない）

## 4. 出力

`<スクリプト格納先>/<OUTPUT_DIR>/<yyyymmdd>/` に、スクリプトごとのサブディレクトリを作成して保存します。
ディレクトリは 0700、ファイルは 0600 で作成します。同じ日に再実行すると上書きします。

```
output/20261217/
├── aws/                                   … aws
│   ├── cluster/      cluster.json, instances.json, endpoints.json,
│   │                 pending_maintenance_{cluster,instances}.json, engine_version.json
│   ├── network/      subnet_group.json, security_groups.json, associated_iam_roles.json,
│   │                 cluster_tags.json, global_cluster.json, event_subscriptions.json,
│   │                 proxy/<Proxy名>{,_targets,_target_groups}.json（このクラスターが対象のもののみ）
│   ├── parameters/   parameter_apply_status.tsv … インスタンス／クラスター PG の適用状況（pending-reboot）
│   │                 cluster/<グループ名>/  group.json, parameters_user.{json,tsv}, parameters_all.json
│   │                 instance/<グループ名>/ group.json, parameters_user.{json,tsv}, parameters_all.json
│   │                 specific_parameters.tsv, engine_defaults/（指定時）
│   └── _diff_from_<前回日付>.txt          … 前回との差分（LatestRestorableTime 等の変動項目は除外）
├── ddl/                                   … ddl
│   ├── roles.sql                          … ロール定義（パスワードなし）
│   └── <DB名>/  <DB名>_schema.sql, schemas/<スキーマ名>.sql, tables/<スキーマ.テーブル>.sql
├── table_definitions/                     … table
│   ├── databases.csv                      … DB 一覧（文字コード・照合順序・所有者・サイズ）
│   └── <DB名>/  01_tables.csv            … テーブル一覧（行数・サイズ・PK 有無・コメント）
│                02_columns.csv           … カラム定義
│                03_constraints.csv       … 制約
│                04_indexes.csv           … インデックス
│                05_partitions.csv        … パーティション構成
│                06_no_primary_key_tables.csv … 主キーのないテーブル
│                07_object_counts.csv     … スキーマ別・種類別の件数（移行前後の突合せ用）
│                08_routines.csv / 09_triggers.csv / 10_sequences.csv / 11_types.csv / 12_views.csv
│                table_definitions.md     … テーブルごとの定義書（目次・カラム・制約・インデックス）
├── privileges/                            … priv
│   ├── roles.csv, role_memberships.csv, database_privileges.csv
│   └── <DB名>/  schema_ / table_ / column_ / sequence_ / routine_ / default_privileges.csv,
│                rls_tables.csv, rls_policies.csv
├── settings/<インスタンス名>/             … settings
│       version.csv, settings_changed.csv, settings_all.csv, pending_restart.csv,
│       db_role_settings.csv, extensions_<DB名>.csv
└── logs/<スクリプト名>_<HHMMSS>.log
```

## 5. 必要な権限

**AWS（IAM）**: `sts:GetCallerIdentity`、`rds:Describe*`、`rds:ListTagsForResource`、`ec2:DescribeSecurityGroups`。
IAM 認証を使う場合は `rds-db:connect`、Secrets Manager を使う場合は `secretsmanager:GetSecretValue`（KMS の `kms:Decrypt`）。

**DB**: table, priv, settings はカタログを参照するだけなので、一般ユーザーで取得できます（参照権限のないテーブルも定義・権限は出力されます）。
ddl（pg_dump）は対象テーブルに `LOCK TABLE ... IN ACCESS SHARE MODE` を実行するため、**対象スキーマの USAGE と全テーブルの SELECT** が必要です。取得専用ユーザーを作る場合の例:

```sql
CREATE ROLE collector LOGIN PASSWORD '<パスワード>';
GRANT pg_read_all_data TO collector;      -- 全テーブルの SELECT と全スキーマの USAGE（PostgreSQL 14 以降）
GRANT pg_read_all_settings TO collector;  -- settings で全設定値を参照する場合
```
`pg_read_all_data` を付けられない場合は、ddl を管理者ユーザーで実行するか、`TARGET_SCHEMAS` で権限のあるスキーマに絞ってください。

## 6. リファレンスのコマンドからの変更点

| 項目 | リファレンス | 本スクリプト | 理由 |
|---|---|---|---|
| カラム定義 | `information_schema.columns` + `col_description(..., ordinal_position)` | `pg_attribute` から取得し、列番号は削除列を除いた連番 | 列を削除したテーブルでは `ordinal_position` と `attnum` がずれ、別の列のコメントが付く。また information_schema は権限のある列しか見えない |
| テーブル権限 | `information_schema.role_table_grants` | ACL を `aclexplode` で展開 | role_table_grants は実行ユーザーが付与者／被付与者の権限しか見えない |
| トリガー | `information_schema.triggers` | `pg_trigger` | 同上（所有または更新権限のあるテーブルのみ表示される） |
| リソース名 | `sample-aurora-cpg` 等を手入力 | クラスターの設定から自動取得 | パラメータグループ・サブネットグループ・SG・ARN の指定漏れを防ぐ |
| 追加取得 | — | 列単位権限、RLS ポリシー、ユーザー定義型、ビュー定義、拡張機能のバージョン | 権限構成・定義書として必要な情報を補完 |

## 7. 注意事項

- settings の設定値はインスタンスごとに異なり得ます（インスタンスパラメータグループが異なる場合など）。クラスター／リーダーエンドポイントは接続のたびに接続先が変わり得るため、確実に全インスタンスを取得するには `DB_HOSTS` にインスタンスエンドポイントを並べてください。
- aws の差分は前回取得分（`RUN_DATE` より前で最新の日付）の JSON と比較します（パラメータグループを含む）。`LatestRestorableTime` / `EarliestRestorableTime` は毎回変わるため比較対象外です。
- セキュリティグループ定義やロール一覧を含むため、出力先は関係者以外が参照できない場所にしてください。
- pg_dump はスキーマ単位の DDL を取るたびに接続するため、スキーマ数が多い DB では時間がかかります。不要な場合は `SPLIT_BY_SCHEMA=no` にしてください。

## 8. 動作確認

PostgreSQL 16 と AWS CLI のモック（JMESPath の `--query` を実際に評価）で次を確認済みです。Aurora 実環境では未実行です。

- 一般ユーザー（superuser なし）での ddl / table / priv / settings の実行、複数 DB（`TARGET_DBS=ALL`）、大文字を含むスキーマ名、`TARGET_SCHEMAS` での絞り込み
- 削除列のあるテーブル、生成列、IDENTITY 列、パーティション、RLS、列単位権限、既定権限、コメント中の `|`・改行の Markdown エスケープ
- aws の前回差分（変動項目の除外）、RDS Proxy の絞り込み、パラメータグループの適用状況・個別パラメータ
- `Tool_DB_getconfig_run_all.sh` の引数指定（別名・順不同）と不明な引数の拒否
- 認証: ~/.pgpass、Secrets Manager（`:` と `\` を含むパスワード、一時ファイルの削除）、IAM トークン発行
- 異常系: API の一部権限不足（rc=1 で他は継続）、設定漏れ・接続失敗・CA 証明書なし（rc=2）、pg_dump の権限不足、Aurora 以外の PostgreSQL（Aurora 固有関数は空欄）
