# struct_check（Aurora PostgreSQL 構造チェックツール）

バックアップ／リストアの前後で、オブジェクト構造（スキーマ定義）、テーブル・インデックスの件数、シーケンスの現在値が過不足なく再現されたかを確認するための SQL とスクリプトです。
**スキーマ単位**（`pg_dump -n` / `pg_restore`）、**指定 DB のみ**、**AWS 復元**（スナップショット／PITR／AWS Backup）に対応しています。

構造の取得は `pg_catalog` のみを参照するため、**CONNECT 権限があればどのユーザで実行しても同じ結果**になります（`information_schema` は権限で見える範囲が変わるため不使用）。件数・シーケンスの現在値の取得（`-r`）は `count(*)` やシーケンスの読み取りを実行するため、対象テーブル・シーケンスの SELECT 権限が必要です。

対象：Aurora PostgreSQL / PostgreSQL 12 以降（psql 必須：`\if` と psql 変数を使用）

## ファイル

| ファイル | 単位 | 内容 |
|---|---|---|
| `struct_objects.sql` | スキーマ／DB | スキーマ内オブジェクトの種別件数・一覧（差分用／閲覧用） |
| `struct_db.sql` | DB | スキーマに属さないもの：DB 属性（エンコーディング・照合順序）、DB 単位パラメータ、スキーマ一覧、拡張機能、言語、キャスト、イベントトリガ、外部サーバ、パブリケーション、グローバルなデフォルト権限、ラージオブジェクト件数 |
| `struct_cluster.sql` | クラスタ | ロール、メンバーシップ、ロール単位パラメータ、DB 一覧、テーブル空間、既定値から変更されたパラメータ |
| `struct_rowcount.sql` | スキーマ／DB | テーブル単位の件数（`count(*)`）と推定件数 |
| `struct_indexcount.sql` | スキーマ／DB | インデックス単位の件数（持つべきエントリ数。部分インデックスは条件付き）と有効性 |
| `struct_sequence.sql` | スキーマ／DB | シーケンス単位の現在値（`last_value` / `is_called`）と残り払い出し可能数 |
| `Tool_DB_struct_snapshot.sh` | — | 上記を実行して結果をディレクトリに保存（前後で取得し `diff -r` で比較）。`-m schema` / `-m db` / `-m aws` |

## struct_objects.sql

```bash
# 種別ごとの件数（スキーマ単位）。最後に (TOTAL) 行で合計
psql -X -A -F'|' -P footer=off -v schema_re='^(sample_schema|sample_schema2)$' -v mode=count -f struct_objects.sql
# 種別ごとの件数（DB 単位：schema_re を省略するとシステムスキーマ以外の全スキーマ）
psql -X -A -F'|' -P footer=off -v mode=count -f struct_objects.sql
# オブジェクト一覧（差分比較用：定義・コメントは md5）スキーマ単位 / DB 単位
psql -X -A -F'|' -P footer=off -v schema_re='^sample_schema$' -v mode=list -v priv=off -f struct_objects.sql > sample_schema_list.txt
psql -X -A -F'|' -P footer=off -d sample_db -v mode=list -v priv=off -f struct_objects.sql > sample_db_list.txt
# オブジェクト一覧（閲覧用：CSV、定義本文つき）スキーマ単位 / DB 単位
psql -X --csv -v schema_re='^sample_schema$' -v mode=inventory -v def=on -f struct_objects.sql > sample_schema_objects.csv
psql -X --csv -d sample_db -v mode=inventory -v def=on -f struct_objects.sql > sample_db_objects.csv
```

> 3 つのモード（count / list / inventory）とも、`-v schema_re` を指定するとスキーマ単位、省略すると DB 単位（接続先 DB のシステムスキーマ以外の全スキーマ）になります。

| 変数 | 既定値 | 内容 |
|---|---|---|
| `schema_re` | `.*` | 対象スキーマの正規表現。省略時は DB 単位 |
| `mode` | `count` | `count`＝種別件数 / `list`＝差分用一覧 / `inventory`＝閲覧用一覧 |
| `priv` | `on` | `off` で所有者・ACL を出力しない（`--no-owner` / `-x` でリストアする場合） |
| `def` | `off` | `inventory` で定義本文を出力する場合は `on` |

対象の種別：スキーマ、テーブル（パーティション親を含む）、列、ビュー、マテビュー、シーケンス、外部テーブル、インデックス、制約（PK/FK/UNIQUE/CHECK/EXCLUDE 等を種類別）、トリガ、関数・プロシージャ・集約関数・ウィンドウ関数、型（enum/domain/range/multirange/base/複合）、ポリシー、ルール、拡張統計、照合順序、演算子、演算子クラス／族、全文検索の構成／辞書、文字コード変換、デフォルト権限。

- 拡張機能に属するオブジェクトは `ext_cnt`（count）／`ext_member=t`（list, inventory）として区別します。`pg_dump -n` ではダンプされないため、リストア先で事前作成されているかを `struct_db.sql` の `extension` 行で確認してください。
- 列の順序は削除済み列を除いた並び順（`#1`, `#2` …）で比較します。`attnum` はリストアで詰まるため使いません。
- 名前の出力が `search_path` に依存しないよう、実行時に `search_path = pg_catalog` に設定しています。

## struct_rowcount.sql / struct_indexcount.sql

```bash
psql -X -v schema_re='^sample_schema$' -f struct_rowcount.sql     # テーブル単位（スキーマ単位）
psql -X -v schema_re='^sample_schema$' -f struct_indexcount.sql   # インデックス単位（スキーマ単位）
psql -X -f struct_rowcount.sql                                    # DB 単位（schema_re を省略）
```

| ファイル | 主な列 |
|---|---|
| `struct_rowcount.sql` | `exact_rows`（`count(*)` の正確な件数）、`est_rows`（ANALYZE 時点の推定。-1 は未 ANALYZE）、`live_tup`（統計上の生存行数）、`status` |
| `struct_indexcount.sql` | `expected_entries`（通常はテーブル件数、部分インデックスは WHERE 条件に合う件数）、`est_entries`（推定）、`valid` / `ready`（どちらも `t` が正常）、`status` |

テーブル・インデックスごとに個別に件数を取得し、**エラーになっても次のテーブル・インデックスへ進みます**。結果は `status` 列に出力します。

| status | 意味 | 対応 |
|---|---|---|
| `OK` | 件数を取得 | － |
| `SKIP: not populated` | データ未作成のマテビュー（`WITH NO DATA` で作成、または `REFRESH MATERIALIZED VIEW` 未実行）。`count(*)` するとエラーになるためスキップ | 意図したものか確認し、必要なら所有者で `REFRESH MATERIALIZED VIEW` を実行。リストア後に発生した場合は `pg_restore` のログで `MATERIALIZED VIEW DATA` のエラーを確認 |
| `SKIP: partitioned parent` | （インデックスのみ）パーティション親のインデックスは実体がないためスキップ | － |
| `ERROR: <メッセージ>` | 権限不足、ロック待ちタイムアウト（`-v lock_timeout`、既定 30s）など | メッセージに従って対応（権限付与、時間帯をずらす 等） |

- `-v lock_timeout=10s` のように、テーブルのロック待ちの上限を変更できます（既定 30s。DDL 実行中のテーブルで止まり続けないため）。
- `-v est=off` で推定値を出力しません（ANALYZE / VACUUM で変わるため、比較時は外します。`Tool_DB_struct_snapshot.sh` は `est=off` で取得）。
- パーティション親（`kind=partitioned`）の件数は配下パーティションの合計です。
- `count(*)` はテーブル全体を読むため、大きなテーブルでは時間と I/O がかかります。本番ではリーダーエンドポイントやクローンクラスタでの実行を推奨します。

## struct_sequence.sql

```bash
psql -X -v schema_re='^sample_schema$' -f struct_sequence.sql     # スキーマ単位
psql -X -f struct_sequence.sql                                    # DB 単位
```

- 列：`schema_name | sequence_name | data_type | last_value | is_called | remaining | owned_by | status`
- `last_value`＝現在値、`is_called`＝`t` は払い出し済み／`f` は次の `nextval` でその値を返す、`remaining`＝最大値（減少するシーケンスは最小値）までの残り払い出し可能数、`owned_by`＝紐付く列（serial / identity 列）。
- シーケンスごとに個別に取得し、権限不足などでエラーになっても次へ進みます（`status` に `OK` / `ERROR: ...`）。
- 現在値が戻っていないと、リストア後の INSERT で主キーが重複するため、リストア前後で一致することを確認します。
- シーケンスの last_value は、CACHE が 2 以上の場合、払い出し済みの値ではなく確保（キャッシュ）済みの上限まで進んだ値になります（例：CACHE 10 で nextval を 1 回実行すると 10 個分進む）。pg_dump はこの値で setval するため、リストア前後では一致します。

## Tool_DB_struct_snapshot.sh

```bash
# スキーマ単位（pg_dump -n / pg_restore の前後比較）
PGDATABASE=sample_db ./Tool_DB_struct_snapshot.sh -m schema -s '^sample_schema$' -o before/sample_schema -r   # バックアップ時
PGDATABASE=sample_db ./Tool_DB_struct_snapshot.sh -m schema -s '^sample_schema$' -o after/sample_schema  -r   # リストア後
diff -r -x meta.txt before/sample_schema after/sample_schema && echo "構造・件数 一致"

# 指定した DB のみ（-d または PGDATABASE で指定。-c でクラスタ単位の情報も取得）
./Tool_DB_struct_snapshot.sh -m db -d sample_db -o before/sample_db -r
./Tool_DB_struct_snapshot.sh -m db -d sample_db -o after/sample_db  -r
diff -r -x meta.txt before/sample_db after/sample_db && echo "構造・件数 一致"

# AWS のバックアップ（スナップショット／PITR／AWS Backup）からの復元
./Tool_DB_struct_snapshot.sh -m aws -o before_cluster -r
./Tool_DB_struct_snapshot.sh -m aws -o after_cluster  -r      # 復元したクラスタに接続して実行
diff -r -x meta.txt before_cluster after_cluster && echo "構造・件数 一致"
```

| オプション | 内容 |
|---|---|
| `-m schema` | スキーマ単位。接続先 DB の `-s` で指定したスキーマが対象（`-s` 必須）。所有者・ACL は既定で比較しない（`-p off`） |
| `-m db` | 指定した DB のみ。`-d`（または `PGDATABASE`）で指定した 1 つの DB の全スキーマ（`-s` で絞り込み可）＋DB 単位の情報。所有者・ACL も比較（`-p on`）。`-c` でクラスタ単位の情報も取得。DB 名のサブディレクトリは作らず出力先の直下に保存 |
| `-m aws` | AWS 復元。クラスタ内の全 DB（`rdsadmin`・テンプレートを除く）＋クラスタ単位の情報。所有者・ACL も比較（`-p on`） |
| `-o DIR` | 出力先（必須） |
| `-s RE` | 対象スキーマの正規表現（`-m schema` で必須） |
| `-d DB` | 接続先 DB（省略時は `PGDATABASE`。`-m aws` では DB 一覧の取得に使う接続先） |
| `-r` | テーブル単位・インデックス単位の件数と、シーケンスの現在値も取得（対象テーブル・シーケンスの SELECT 権限が必要） |
| `-c` | クラスタ単位の情報も取得（`-m aws` では常に取得） |
| `-p on\|off` | 所有者・ACL の出力有無（各モードの既定値を上書き） |
| `-W` | パスワードをプロンプトで入力（対話端末のみ） |
| `-a` | （上級者向け）`-m` を使わずに全 DB を取得 |

出力ファイル（`-m aws` では DB 名のサブディレクトリに出力）

| ファイル | 内容 |
|---|---|
| `objects_count.txt` | 種別ごとのオブジェクト件数 |
| `objects_list.txt` | オブジェクト一覧（差分比較用。定義・コメントは md5） |
| `objects_inventory.csv` | オブジェクト一覧（閲覧用。定義本文つき） |
| `db.txt` | DB 単位（スキーマ外）の情報 |
| `rowcount.txt` | `-r` 指定時。テーブル単位の件数 |
| `indexcount.txt` | `-r` 指定時。インデックス単位の件数・有効性 |
| `sequence.txt` | `-r` 指定時。シーケンス単位の現在値 |
| `cluster.txt` | `-m aws` または `-c` 指定時。クラスタ単位の情報（出力先の直下） |
| `meta.txt` | 取得日時・接続先・オプション（比較対象外） |

- 一部の取得に失敗した場合は、ほかの取得を続けて終了コード 1 で終了します。SQL ファイル単位の失敗は `*.err` に、テーブル・インデックス・シーケンス単位の失敗は `rowcount.txt` / `indexcount.txt` / `sequence.txt` の `status` 列（`ERROR: ...`）に記録し、画面にも表示します。データ未作成のマテビュー（`SKIP: not populated`）は情報として表示し、終了コードには影響しません。終了コード：0＝正常、1＝接続・取得エラーあり、2＝引数エラー。

### 接続とパスワード

接続先は libpq の環境変数（`PGHOST` / `PGPORT` / `PGDATABASE` / `PGUSER` / `PGSSLMODE` / `PGSSLROOTCERT`）で指定します。本番では `PGSSLMODE=verify-full` と RDS の CA 証明書（`PGSSLROOTCERT=global-bundle.pem`）を推奨します。

パスワードは次のいずれかで指定します（上から優先）。いずれもない場合は、入力待ちで止まらずにエラー終了します（`psql -w` を使用。cron 等のジョブで停止しないため）。

| 方法 | 指定例 | 用途 |
|---|---|---|
| `-W` オプション | `./Tool_DB_struct_snapshot.sh -m aws -o before -W` | 手動実行。プロンプトで入力し、画面・コマンド履歴に残らない |
| 環境変数 `PGPASSWORD` | `export PGPASSWORD='********'` | ジョブ・手動実行。Secrets Manager 等から取得して設定する場合など |
| `~/.pgpass` | `host:port:db:user:password`（0600） | ジョブ・手動実行 |

```bash
# PGPASSWORD を使う例（AWS Secrets Manager から取得）
export PGPASSWORD=$(aws secretsmanager get-secret-value --secret-id sample/db/checker \
                    --query SecretString --output text | jq -r .password)
./Tool_DB_struct_snapshot.sh -m aws -o before_cluster -r
unset PGPASSWORD
```

> `PGPASSWORD` は同じ OS ユーザ（および root）からプロセスの環境変数として参照できます。共用サーバでは `~/.pgpass` または `-W` を推奨します。また、`PGPASSWORD=... ./Tool_DB_struct_snapshot.sh` のようにコマンドラインに直接書くとシェルの履歴に残るため、`export` は履歴に残らない方法（`read -rs` など）で行ってください。
> SQL ファイルを psql で直接実行する場合も、psql（libpq）が `PGPASSWORD` を参照するため、同じように利用できます。

## 結果ファイルの列（ヘッダ）

すべての結果ファイルで、**1 行目に列名のヘッダ**を出力します（`objects_inventory.csv` はカンマ区切りの CSV、ほかは `|` 区切り）。末尾の `(n rows)` などの件数行は出力しません。ヘッダは前後で同じ内容になるため、`diff -r` での比較には影響しません。SQL ファイルを直接実行してヘッダを付けない場合は `psql -X -At -F'|' ...` で実行してください。

| ファイル | 列（左から順） | 補足 |
|---|---|---|
| `objects_count.txt` | schema_name \| object_type \| cnt \| ext_cnt | ext_cnt＝拡張機能に属するオブジェクト数。最後に schema_name＝`(TOTAL)` の DB 合計行 |
| `objects_list.txt` | schema_name \| object_type \| object_name \| ext_member \| def_md5 \| comment_md5 \| owner \| acl | object_name は列・制約・トリガ・ポリシー・ルールでは「テーブル名.名前」。comment_md5 はコメントなしで `-`。owner / acl は `-p off` で空欄、値なしで `-` |
| `objects_inventory.csv` | schema_name, object_type, object_name, parent, ext_member, owner, acl, comment, definition | CSV 形式。parent＝所属テーブル。definition＝定義本文 |
| `db.txt` | section \| name \| detail … | detail は section ごとに項目数が異なる（下表） |
| `rowcount.txt`（`-r`） | schema_name \| table_name \| kind \| exact_rows \| est_rows \| live_tup \| status | kind＝table／partition／partitioned／matview。est_rows / live_tup はツールでは空欄（`est=off`） |
| `indexcount.txt`（`-r`） | schema_name \| table_name \| index_name \| method \| partial_where \| expected_entries \| est_entries \| valid \| ready \| status | partial_where は通常空欄。est_entries はツールでは空欄 |
| `sequence.txt`（`-r`） | schema_name \| sequence_name \| data_type \| last_value \| is_called \| remaining \| owned_by \| status | last_value は CACHE 2 以上ではキャッシュ確保済みの値。owned_by は独立したシーケンスでは空欄 |
| `meta.txt` | acquired_at \| server_addr \| database \| login_user \| version（データ行の次に mode=… priv=… rowcount=… schema_re=…） | 記録用（比較対象外） |
| `cluster.txt`（`-m aws` / `-c`） | section \| name \| detail … | detail は section ごとに項目数が異なる（下表） |

| db.txt の section | name | detail |
|---|---|---|
| database | DB 名 | エンコーディング \| collate \| ctype \| 所有者 \| ACL |
| db setting | `(all roles)` またはロール名 | 設定値（カンマ区切り） |
| schema | スキーマ名 | 所有者 \| ACL |
| extension | 拡張機能名 | バージョン \| スキーマ |
| language | 言語名 | trusted |
| cast | 変換元 AS 変換先 | 関数 \| context \| method |
| event trigger | 名前 | イベント \| 関数 \| 有効 \| タグ |
| foreign data wrapper | 名前 | ハンドラ |
| foreign server | 名前 | FDW \| 種別 \| バージョン \| オプション |
| publication | 名前 | 全テーブル \| insert \| update \| delete \| truncate \| 対象テーブル数 |
| subscription | 名前 | 有効 |
| default privileges (global) | ロール ON 種別 | ACL |
| large object | 所有者 | 件数 |

| cluster.txt の section | name | detail |
|---|---|---|
| server | server_version_num | バージョン番号 |
| database | DB 名 | 所有者 \| エンコーディング \| collate \| ctype \| 接続許可 \| 接続数上限 \| ACL |
| role | ロール名 | superuser \| inherit \| createrole \| createdb \| login \| replication \| bypassrls \| 接続数上限 \| 有効期限 |
| role membership | メンバー -> ロール | 付与者 \| ADMIN OPTION |
| role setting | ロール名 | 設定値（カンマ区切り） |
| tablespace | 名前 | 所有者 |
| parameter | パラメータ名 | 値 \| 設定元（既定値から変更されたもののみ） |

## 実行ユーザ

| ケース | 推奨ユーザ | 比較方法・注意点 |
|---|---|---|
| スキーマ単位（`-m schema`） | スキーマユーザ（`-r` で件数も取る場合）、または CONNECT のみの専用チェック用ユーザ（構造のみの場合）。前後で同じユーザを使う | `-p off`（既定）で比較（`--no-owner` により所有者が、`-x` により GRANT が変わるため）。`recreate` モードの後は DB 単位（`-s` なし）でも取得し、`DROP SCHEMA ... CASCADE` による他スキーマの依存オブジェクト削除がないか確認。別名の DB へリストアした場合は `db.txt` の DB 名の差分は正常 |
| 指定 DB のみ（`-m db`） | マスターユーザ、またはチェック用ユーザ（`-r` を使う場合は `pg_read_all_data`、`-c` を使う場合は `pg_read_all_settings` を付与） | `-p on`（既定）で比較。件数・シーケンスの現在値は取得時点が異なると差分になる |
| AWS 復元（`-m aws`） | マスターユーザ、またはチェック用ユーザに `pg_read_all_settings`（`pg_settings` の全項目参照用）と、`-r` を使う場合は `pg_read_all_data`（PostgreSQL 14 以降。全テーブルの SELECT 用）を付与 | `-p on`（既定）で比較。物理的に丸ごと復元されるため、所有者・ACL・ロールまで完全一致が正常。パラメータグループは復元時に指定するため、指定漏れは `cluster.txt` の `parameter` 行の差分で検出できる。セキュリティグループ・IAM ロール等は AWS 側で別途確認 |

- 比較の基準は**バックアップ取得時に保存した結果**です（現在の本番と比較すると、その後の DDL 変更まで差分になります）。
- 一時オブジェクトを作らないため、リーダーエンドポイント（ホットスタンバイ）でも実行できます。

## 差分が出ても正常なもの

- `-p on` の場合の所有者・ACL（`--no-owner` / `-x` でリストアしたとき）
- 別名 DB へリストアした場合の `db.txt` の DB 名、ダンプに含まれない他スキーマの一覧
- 取得時点が異なる場合の `rowcount.txt` / `indexcount.txt`（その間の更新分）
- `cluster.txt` のうち、接続先ごとに異なるパラメータ（環境固有の設定）
- `clean` モードでリストアした場合に、ダンプ取得後に追加されたオブジェクトが残る
