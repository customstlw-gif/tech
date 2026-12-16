# struct_check（Aurora PostgreSQL 構造チェックツール）

バックアップ／リストアの前後で、オブジェクト構造（スキーマ定義）が過不足なく再現されたかを確認するための SQL とラッパースクリプトです。
`pg_catalog` のみを参照するため、**CONNECT 権限があればどのユーザで実行しても同じ結果**になります（`information_schema` は権限で見える範囲が変わるため不使用）。

対象：Aurora PostgreSQL / PostgreSQL 12 以降（psql 必須：`\if` と psql 変数を使用）

## ファイル

| ファイル | 単位 | 内容 |
|---|---|---|
| `struct_objects.sql` | スキーマ／DB | スキーマ内オブジェクトの種別件数・一覧（差分用／閲覧用） |
| `struct_db.sql` | DB | スキーマに属さないもの：DB 属性（エンコーディング・照合順序）、DB 単位パラメータ、スキーマ一覧、拡張機能、言語、キャスト、イベントトリガ、外部サーバ、パブリケーション、グローバルなデフォルト権限、ラージオブジェクト件数 |
| `struct_cluster.sql` | クラスタ | ロール、メンバーシップ、ロール単位パラメータ、DB 一覧、テーブル空間、既定値から変更されたパラメータ |
| `struct_snapshot.sh` | — | 上記を実行して結果をディレクトリに保存（前後で取得し `diff -r` で比較） |

## struct_objects.sql

```bash
# 種別ごとの件数（スキーマ単位）。最後に (TOTAL) 行で合計
psql -X -At -F'|' -v schema_re='^(sample_schema|sample_schema2)$' -v mode=count -f struct_objects.sql
# 種別ごとの件数（DB 単位：schema_re を省略するとシステムスキーマ以外の全スキーマ）
psql -X -At -F'|' -v mode=count -f struct_objects.sql
# オブジェクト一覧（差分比較用：定義・コメントは md5）スキーマ単位 / DB 単位
psql -X -At -F'|' -v schema_re='^sample_schema$' -v mode=list -v priv=off -f struct_objects.sql > sample_schema_list.txt
psql -X -At -F'|' -d sample_db -v mode=list -v priv=off -f struct_objects.sql > sample_db_list.txt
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

## struct_snapshot.sh

接続先は libpq の環境変数（`PGHOST` / `PGPORT` / `PGDATABASE` / `PGUSER` / `PGSSLMODE`）で指定します。

パスワードは次のいずれかで指定します（上から優先）。いずれもない場合は、入力待ちで止まらずにエラー終了します（`psql -w` を使用。cron 等のジョブで停止しないため）。

| 方法 | 指定例 | 用途 |
|---|---|---|
| `-W` オプション | `./struct_snapshot.sh -o before -W` | 手動実行。プロンプトで入力し、画面・コマンド履歴に残らない |
| 環境変数 `PGPASSWORD` | `export PGPASSWORD='********'` | ジョブ・手動実行。Secrets Manager 等から取得して設定する場合など |
| `~/.pgpass` | `host:port:db:user:password`（0600） | ジョブ・手動実行 |

```bash
# PGPASSWORD を使う例（AWS Secrets Manager から取得）
export PGPASSWORD=$(aws secretsmanager get-secret-value --secret-id sample/db/checker \
                    --query SecretString --output text | jq -r .password)
./struct_snapshot.sh -o before_cluster -a -c
unset PGPASSWORD
```

> `PGPASSWORD` は同じ OS ユーザ（および root）からプロセスの環境変数として参照できます。共用サーバでは `~/.pgpass` または `-W` を推奨します。また、`PGPASSWORD=... ./struct_snapshot.sh` のようにコマンドラインに直接書くとシェルの履歴に残るため、`export` は履歴に残らない方法（`read -rs` など）で行ってください。
> SQL ファイルを psql で直接実行する場合も、psql（libpq）が `PGPASSWORD` を参照するため、同じように利用できます。

| オプション | 内容 |
|---|---|
| `-o DIR` | 出力先（必須） |
| `-s RE` | 対象スキーマの正規表現（省略時は DB 内の全ユーザスキーマ） |
| `-p off` | 所有者・ACL を出力しない |
| `-a` | 全 DB を対象（DB ごとにサブディレクトリ） |
| `-c` | クラスタ単位の情報も取得 |
| `-W` | パスワードをプロンプトで入力（対話端末のみ） |

```bash
# スキーマ単位のバックアップ／リストア
PGDATABASE=sample_db ./struct_snapshot.sh -o before/sample_schema -s '^sample_schema$' -p off   # バックアップ時
PGDATABASE=sample_db ./struct_snapshot.sh -o after/sample_schema  -s '^sample_schema$' -p off   # リストア後
diff -r -x meta.txt before/sample_schema after/sample_schema && echo "構造一致"

# AWS のバックアップ（スナップショット／PITR／AWS Backup）からの復元
./struct_snapshot.sh -o before_cluster -a -c
./struct_snapshot.sh -o after_cluster  -a -c      # 復元したクラスタに接続して実行
diff -r -x meta.txt before_cluster after_cluster
```

出力ファイル：`objects_count.txt`（種別件数）、`objects_list.txt`（差分用一覧）、`objects_inventory.csv`（閲覧用一覧・定義本文つき）、`db.txt`、`[cluster.txt]`、`meta.txt`（取得日時・接続先。比較対象外）

## 実行ユーザ

| ケース | 推奨ユーザ | 比較方法・注意点 |
|---|---|---|
| スキーマ単位（pg_dump -n / pg_restore） | スキーマユーザ、または CONNECT のみの専用チェック用ユーザ。前後で同じユーザを使う | `-p off` で比較（`--no-owner` により所有者が、`-x` により GRANT が変わるため）。`recreate` モードの後は DB 単位（`-s` なし）でも取得し、`DROP SCHEMA ... CASCADE` による他スキーマの依存オブジェクト削除がないか確認。別名の DB へリストアした場合は `db.txt` の DB 名の差分は正常 |
| AWS のバックアップから復元 | マスターユーザ（rds_superuser）、または `pg_read_all_settings` を付与したチェック用ユーザ（権限がないと `pg_settings` の一部が見えない） | `-a -c`、`priv=on` で比較。物理的に丸ごと復元されるため、所有者・ACL・ロールまで完全一致が正常。パラメータグループは復元時に指定するため、指定漏れは `cluster.txt` の `parameter` 行の差分で検出できる。セキュリティグループ・IAM ロール等は AWS 側で別途確認 |

- 比較の基準は**バックアップ取得時に保存した結果**です（現在の本番と比較すると、その後の DDL 変更まで差分になります）。
- 一時オブジェクトを作らないため、リーダーエンドポイント（ホットスタンバイ）でも実行できます。

## 差分が出ても正常なもの

- `-p on` の場合の所有者・ACL（`--no-owner` / `-x` でリストアしたとき）
- 別名 DB へリストアした場合の `db.txt` の DB 名・所有者
- `cluster.txt` のうち、接続先ごとに異なるパラメータ（環境固有の設定）
- `clean` モードでリストアした場合に、ダンプ取得後に追加されたオブジェクトが残る
