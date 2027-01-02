# duckdb-zig

公式 DuckDB 2.0.1 の C API (`duckdb.h` v1) を Zig 0.17.1 から直接扱う独立ライブラリです。既存 Zig バインダーに依存せず、コンパイル時の構造体列挙に縛られない実行時スキーマと、`DataChunk` / `Vector` / `ValidityMask` による列バッチ一括書込を提供します。

## 動作環境とビルド方法

### 動作環境

- OS / Arch: Linux `x86_64` (glibc; `musl` 不可)
- Zig: `0.17.1`
- DuckDB: `v2.0.1`（公式共有ライブラリ `duckdb-shared-libs-linux-amd64.tar.gz` を `build.zig.zon` の lazy dependency で自動取得）

### ローカル・オフライン環境でのライブラリ指定

ネットワーク取得を避ける場合や別環境の `duckdb.h` / `libduckdb.so` を使う場合は、ビルドオプションで差し替えられます。

- `-Dduckdb-dir=<path>`: `duckdb.h` と `libduckdb.so` の両方を含むディレクトリを指定
- `-Dduckdb-include-dir=<path>`: `duckdb.h` を含むディレクトリのみ上書き
- `-Dduckdb-lib-dir=<path>`: `libduckdb.so` を含むディレクトリのみ上書き
- `-Dbuild-rpath=<bool>`: 解決した `libduckdb.so` ディレクトリを `duckdb` モジュールの RPATH へ埋め込むか（既定 `true`。配布パッケージ等で実行時 RPATH を外す場合は `-Dbuild-rpath=false`）

他パッケージから依存として参照する場合、本パッケージは `namedLazyPath` として `"libduckdb.so"` / `"duckdb.h"` / `"duckdb-lib-dir"` / `"duckdb-include-dir"` を公開します（例: `b.addInstallLibFile(dep.namedLazyPath("libduckdb.so"), "libduckdb.so")`）。また、`test` / `example` / `bench` ステップと `wide_table` / `bulk_vs_row` 成果物はルートパッケージとしてビルドしたときのみ定義されます。

`x86_64-linux-gnu` 以外をターゲットに指定する場合は、`-Dduckdb-dir` または `-Dduckdb-include-dir` と `-Dduckdb-lib-dir` の両方を指定してください。指定しない場合は `install`（およびルートビルド時の `test` / `example` / `bench`）の各ステップがエラーで停止します。

### コマンド

```bash
# フォーマット検証
zig fmt --check build.zig build.zig.zon src tests examples bench

# ビルド（静的ライブラリ libduckdb-zig.a、libduckdb.so、wide_table、bulk_vs_row を zig-out/ へ配置）
zig build

# 単体テスト + 統合テスト
zig build test --summary all

# ワイドテーブルの実行例
zig build example

# 一括書込 vs 行ごと書込のベンチマーク（追加引数は -- 以降に渡す）
zig build bench -Doptimize=fast
zig build bench -Doptimize=fast -- --rows=20000 --runs=3 --threads=1

# インストール済みバイナリの直接実行（$ORIGIN/../lib の RPATH で libduckdb.so を解決）
./zig-out/bin/wide_table
./zig-out/bin/bulk_vs_row --rows=4500 --runs=3 --threads=1
```

## 使い方

実行時スキーマを持つワイドテーブルへ `DataChunk` で一括書込し、1-based パラメータ付き `Statement` と `Result.fetchChunk` で読み返す最小構成の例です。

```zig
const std = @import("std");
const duckdb = @import("duckdb");

pub fn example(gpa: std.mem.Allocator, metric_cols: usize, total_rows: usize) !void {
    var diag: duckdb.ErrorDetail = .empty;

    var cfg = try duckdb.Config.init();
    defer cfg.deinit();
    try cfg.set("threads", "2", &diag);

    var db = try duckdb.Database.openInMemory(&cfg, &diag);
    defer db.deinit();

    var conn = try db.connect(&diag);
    defer conn.deinit();

    // 実行時に組み立てた CREATE TABLE 文を実行（例: row_id BIGINT, label VARCHAR, m_000 DOUBLE, ...）
    var ddl: std.ArrayList(u8) = .empty;
    defer ddl.deinit(gpa);
    try ddl.appendSlice(gpa, "CREATE TABLE wide_table (row_id BIGINT, label VARCHAR");
    for (0..metric_cols) |m| {
        try ddl.print(gpa, ", m_{d:0>3} DOUBLE", .{m});
    }
    try ddl.append(gpa, ')');
    const ddl_z = try ddl.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(ddl_z);
    _ = try conn.exec(ddl_z, &diag);

    // 1. Appender + 再利用 DataChunk による列指向バッチ書込
    var app = try conn.tableAppender("wide_table", &diag);
    defer app.deinit();

    var chunk = try app.createDataChunk(gpa);
    defer chunk.deinit();

    const cap = chunk.capacity();
    var offset: usize = 0;
    while (offset < total_rows) {
        const batch_len = @min(cap, total_rows - offset);

        const v_id = try chunk.vector(0);
        const ids = try v_id.sliceMut(i64, batch_len);
        const v_label = try chunk.vector(1);

        for (0..batch_len) |r| {
            const global = offset + r;
            ids[r] = @intCast(global);
            const maybe_label: ?[]const u8 = if (global % 5 == 0) null else "東京";
            try v_label.setOptionalString(r, maybe_label);
        }

        for (0..metric_cols) |m| {
            const vec = try chunk.vector(2 + m);
            const dst = try vec.sliceMut(f64, batch_len);
            var validity: ?duckdb.ValidityMask = null;

            for (0..batch_len) |r| {
                const global = offset + r;
                if ((global + m) % 10 == 0) {
                    dst[r] = 0.0;
                    if (validity == null) validity = vec.ensureValidity();
                    validity.?.setNull(r);
                } else {
                    dst[r] = @as(f64, @floatFromInt(global + m)) * 0.25;
                }
            }
        }

        try chunk.setSize(batch_len);
        try app.appendChunk(&chunk, &diag);
        chunk.reset();
        offset += batch_len;
    }

    // フラッシュ・制約違反エラーは close(&diag) で受け取る
    try app.close(&diag);

    // 2. 1-based パラメータ付き Statement と fetchChunk / nextChunk / nextRow による読取
    var stmt = try conn.prepare(
        "SELECT row_id, label, m_000 FROM wide_table WHERE row_id >= $1 ORDER BY row_id",
        &diag,
    );
    defer stmt.deinit();
    try stmt.bind(1, 0);

    var res = try stmt.execute(&diag);
    defer res.deinit();

    while (try res.nextChunk(&diag)) |out| {
        const ids = try out.sliceConst(i64, 0);
        const labels = try out.strings(1);
        for (0..ids.len) |r| {
            _ = ids[r];
            _ = try labels.getOptional(r);
            _ = try out.get(?f64, 2, r);
        }
    }

    // 3. queryParams / execParams / scalar の簡易ヘルパー（0 引数は query へ委譲し複数文も可）
    const row_count = try conn.scalar(i64, gpa, "SELECT count(*) FROM wide_table WHERE row_id >= $1", .{0}, &diag);
    _ = row_count;
}
```

## モジュール構成

`src/` 内の各モジュールは循環のない依存順（DAG）で責務を分離しています。

- `src/c.zig`: DuckDB C API のインポート、ABI 静的検証、メモ化済み `vectorSize()`、C 文字列境界の NUL 検査（`checkNoInteriorNul`）
- `src/error.zig`: `Error` / `ErrorType` / 固定長 `ErrorDetail`（UTF-8 境界安全な切り詰め、`setFallback`、エラー経路での上書き）
- `src/types.zig`: `TypeId` / `LogicalType` / `Value` / `ReturnType` / `StatementType`
- `src/validity.zig`: `ValidityMask` ビット操作ラッパー
- `src/vector.zig`: `Vector` 非所有ビュー（不変メタデータ `type_id` / `capacity` のみキャッシュ、厳密な `getScalar` と可逆な拡大型読取 `getScalarWidened`）
- `src/chunk.zig`: `DataChunk`（型付き読取 `get` / `isNull` / `sliceConst` / `strings` / `view`）、非所有読取ビュー `ChunkView` / `Row` / `StringColumn`、共有コンストラクタ（`initFromRawLogicalTypes`）
- `src/result.zig`: `duckdb_fetch_chunk` ベースの `Result`（`fetchChunk` / `nextChunk` / `nextRow`）
- `src/statement.zig`: 1-based パラメータ対応の `Statement`（個別 `bind*`、汎用 `bind`、タプル一括 `bindAll`）
- `src/appender.zig`: `DataChunk` 一括書込と行ごと書込の両対応 `Appender`
- `src/database.zig`: `Config` / `Database` / `Connection`（`query` / `exec` / `queryParams` / `execParams` / `scalar` / `tableAppender` / `tableAppenderSlice`）
- `src/sql.zig`: DDL や `COPY ... TO` 向けの低レベル SQL 字句エスケープおよび C 文字列境界ヘルパー（`writeQuotedLiteral` / `writeQuotedIdentifier` / `quoteLiteral` / `quoteIdentifier` / `dupeZ`、いずれも内部 NUL バイトを拒否）

## 対応範囲と非対応（Non-Goals）

### 対応

- `Config` / `Database`（インメモリおよびファイル永続化）/ `Connection`
- SQL 実行（`Connection.query` / `exec` / `queryParams` / `execParams` / `scalar`）と Prepared Statement（`Statement.bind*` / `bind` / `bindAll`）
- テーブル名スライスから Appender を作成する `Connection.tableAppenderSlice`
- 基本型: `BOOLEAN`, `TINYINT`〜`BIGINT`, `UTINYINT`〜`UBIGINT`, `FLOAT`, `DOUBLE`, `VARCHAR`, `BLOB`, `NULL`
- `duckdb_fetch_chunk` によるチャンク単位の結果読取（`Result.fetchChunk` / `nextChunk` / `nextRow`）
- `DataChunk` / `ChunkView` / `Row` / `StringColumn` による型付き読取（非 optional 読みでの SQL NULL は `error.NullValue`、スカラーは `getScalarWidened` による可逆拡大）
- `DataChunk` / `Vector` / `ValidityMask` によるゼロコピー列バッチ書込（`Appender.createDataChunk` / `appendChunk`）と行ごと `Appender`（`beginRow` / `append*` / `endRow`）
- 厳密型チェックの `Vector.getScalar` に加え、カテゴリを保った可逆な拡大型読取 `Vector.getScalarWidened`（`i8→i16→i32→i64`, `u8→u16→u32→u64`, `f32→f64`。縮小や整数→浮動小数は `error.TypeMismatch`）
- C 文字列引数（SQL、パス、設定名・値、catalog/schema/table/column 名、`sql.*`）の内部 NUL バイト検査（長さ指定の `bindString` / `appendString` / `bindBlob` / `appendBlob` と `Vector` の文字列・BLOB 書込は内部 NUL を許容）
- 低レベル SQL 字句エスケープ（`sql.writeQuotedLiteral` / `writeQuotedIdentifier` / `quoteLiteral` / `quoteIdentifier` / `dupeZ`）
- 固定バッファによる診断情報（`ErrorDetail`）

### 非対象（Non-Goals）

- 不安定な C API v2（`duckdb_v2.h`）および DuckDB 拡張 ABI
- comptime 構造体 ORM / SQL ビルダー DSL
- 廃止済み C API（`duckdb_row_count`, `duckdb_column_data`, `duckdb_result_get_chunk`, `duckdb_appender_error` など）
- 複数 OS 向けビルド済みバイナリの自動取得（`-Dduckdb-dir` / `-Dduckdb-include-dir` / `-Dduckdb-lib-dir` による差し替えに対応）
- C++ ソースからの DuckDB ビルドおよび外部 Zig パッケージ依存

## 所有権・メモリ寿命・インデックス規約

### 所有権を持つハンドルと `deinit()`

| 型 | 所有リソース | 破棄メソッド |
| --- | --- | --- |
| `Config` | `duckdb_config` | `deinit()`（べき等） |
| `Database` | `duckdb_database` | `deinit()`（べき等） |
| `Connection` | `duckdb_connection` | `deinit()`（べき等） |
| `Statement` | `duckdb_prepared_statement` | `deinit()`（べき等） |
| `Result` | `duckdb_result` | `deinit()`（べき等） |
| `DataChunk` | `duckdb_data_chunk` | `deinit()`（べき等） |
| `LogicalType` | `duckdb_logical_type` | `deinit()`（べき等） |
| `Appender` | `duckdb_appender` | `close(diag)` + `deinit()`（ともにべき等） |

- `Appender.deinit()` は `defer` 用の安全網であり、破棄時に最終フラッシュ・制約エラーを返せません。必ず先に `try appender.close(&diag)` を呼んでフラッシュ・制約違反エラー（`error.CloseFailed` + `ErrorDetail`）を観測してください。
- `Appender.flush(&diag)` が `error.FlushFailed` を返した場合、DuckDB C API の契約に従いエラー詳細を `diag` に記録した直後に内部ハンドルを破棄・無効化します。以降の `flush` / `append*` は `error.InvalidArgument` を返し、`close` / `deinit` は安全な no-op になります。
- `Statement.paramName(gpa, idx)` が返す `[]u8` は呼び出し側の `gpa` で複製された所有スライスです。呼び出し側が `gpa.free()` します。

### 非所有ビューと借用寿命

- `ChunkView` / `Row` / `StringColumn` は親 `DataChunk`（または `Result` が内部保持する `current_chunk`）からの借用ビューです。`ChunkView` は `*const DataChunk` を保持するため、ビュー経由で `reset()` / `deinit()` / `setSize()` を呼ぶことはできません。親 `DataChunk` の `reset()` / `deinit()`、または `Result` の次の `nextChunk()` / チャンク境界をまたぐ `nextRow()` / `fetchChunk()` / `deinit()` で無効になります。
- `Result.nextChunk()` / `nextRow()` は 0 行チャンクを自動で破棄・スキップします。`nextChunk()` は返却チャンクを消費済みとして記録するため、直後に `nextRow()` を呼ぶと次チャンクの先頭行へ進みます。`fetchChunk()` は既存互換のため 0 行チャンクをスキップせず所有権付きで返します。
- `Vector` および `ValidityMask` は親 `DataChunk` からの借用ビューです。親 `DataChunk` に対して `reset()` または `deinit()` を呼んだ時点で、取得済みの `Vector` / `sliceMut` / `sliceConst` / `ValidityMask` ポインタは無効になります。
- `Vector.getString()` / `Vector.getBlob()` の戻り値 `[]const u8` は親 `DataChunk` が所有するバッファ（12 バイト以下のインライン領域またはヒープ領域）への借用スライスです。`reset()` または `deinit()` をまたいで保持する場合はコピーしてください。
- `Result.columnName()` の戻り値 `[]const u8` は `Result.deinit()` まで有効な借用スライスです。解放しないでください。
- `Appender.appendChunk(&chunk, &diag)` は `chunk` を自動リセットしません。再利用時は呼び出し側が `chunk.reset()` を呼んでください。

### `ErrorDetail`

- 固定長 `2048` バイトのインラインバッファ（`buf: [2048]u8`, `len: usize`, `truncated: bool`, `error_type: ErrorType`）を持つ出力引数です。
- `Allocator` を必要とせず、C API のエラー記録中に `OutOfMemory` が起きません。
- `2048` バイトを超えるメッセージは、有効なマルチバイト UTF-8 コードポイントの途中で切断されない位置（不正なバイト列では `2048` バイト位置）に切り詰められ、`truncated` が `true` になります。
- 失敗経路では `diag` が常に最新のエラー内容（またはフォールバック文言）で上書きされるため、成功経路で `reset()` を呼ばなくても古い診断が残りません。
- 同じ `diag` 変数を明示的に初期化したい場合は `diag.reset()` を使えます。

### インデックス規約

- 列インデックス（`Result.column*`, `DataChunk.vector`, `Appender.columnType`）と行インデックス（`Vector.*`, `ValidityMask.*`）は **0-based** です。
- Prepared Statement のパラメータインデックス（`Statement.bind*`, `paramName`, `paramType`）は SQL の `$1..$N` および DuckDB C API に合わせて **1-based** です。

## 検証とベンチマーク

### 検証内容（合成データのみ）

- `tests/integration_test.zig`:
  - 5 識別列 + 693 実行時数値列（`BIGINT` / `DOUBLE` 混在）= 698 列、4469 行（`2048 * 2 + 373`: 2 フルチャンク + 端数チャンク）の往復検証。NULL（全有効列での validity mask 未確保、疎・中・高 NULL 密度）、空文字・短 ASCII・境界 12B/13B・100B ASCII・短/長日本語 UTF-8（`東京`, `札幌`, 長文日本語）を含む全セルを照合。
  - 同一 698 列テーブルに対する列バッチ `DataChunk` 書込と行ごと `Appender` 書込の結果完全一致検証（2185 行）。
  - Prepared Statement の 1-based パラメータ束縛、名前付きパラメータ（`paramName` / `paramType`）、`clearBindings` 再実行、および全 14 基本型（bool、符号付き/符号なし整数 8〜64bit、f32/f64、VARCHAR、BLOB、NULL）の往復検証。
  - `ErrorDetail` 診断（不正 DB パス、SQL 構文エラー、`tableAppender` 不在、`appender.close()` 時の主キー制約違反、prepare/execute エラー）、型不一致・境界外エラー検証。
  - `std.testing.tmpDir(.{})` を使った 698 列テーブルのファイル永続化往復検証（2185 行）。
- `examples/wide_table.zig`: 698 列（5 識別列 + 693 `DOUBLE` 列）、4219 行の合成データ書込・NULL 件数集計・パラメータ付きクエリ抽出・チェックサム検証。

### ベンチマーク測定条件と実測結果

#### 測定条件

- 実行コマンド: `zig build bench -Doptimize=fast`
- ホスト環境: `Linux 6.18.40.1-microsoft-standard-WSL2 x86_64`, `13th Gen Intel(R) Core(TM) i7-13700KF`（12 コア / 24 論理スレッド）, メモリ `39GiB` / スワップ `8.0GiB`
- 負荷状況: 測定時のホスト load average は `80.60, 89.29, 91.26`（24 スレッドに対して高負荷）、スワップ使用量 `8.0GiB`（空き `43MiB`）
- ツールチェーン / 設定: Zig `0.17.1`, DuckDB `v2.0.1`, `-Doptimize=fast`, `threads=1`, インメモリ DB
- データ: 事前生成した同一の行指向合成データ（4500 行 × 698 列 = 3,141,000 セル、5 識別列 + 693 実行時 `DOUBLE` 列。NULL、空文字、境界 12B/13B、長 ASCII、短/長日本語 UTF-8 を含む）
- 入力走査順: `chunk` / `row` のどちらも `Dataset.metric_values` / `Dataset.metric_valid` を行外側・列内側で同じ連続順に読み出し、純粋な `DataChunk` バッチ書込と行ごと C API 書込の差を比較。`chunk` モードの `VARCHAR` 列は `Vector.writeOptionalStrings` で一括書込し、693 数値列の `Vector` / `sliceMut` / `ValidityMask` ハンドルはチャンクごとに再取得。
- 計測方式: `chunk` / `row` それぞれ 3 回ずつ独立した子プロセスで交互実行し、`/proc/self/status` から `VmRSS` / `VmHWM` を取得。タイマー範囲は `Appender` 作成〜全行書込〜`close()` まで（データ生成と検証クエリはタイマー外）。

#### 実測出力

```text
duckdb-zig bulk_vs_row benchmark
  Build mode : fast
  DuckDB     : v2.0.1
  Shape      : 4500 rows x 698 cols (5 identity + 693 runtime DOUBLE) = 3141000 cells
  Threads    : 1
  Runs       : 3 isolated child processes per mode

Throughput (timer: Appender create -> write all rows -> close):
  chunk      : median 341.91 ms (min 261.56, max 371.77) | 13161 rows/s | 9186612 cells/s
  row        : median 420.10 ms (min 328.01, max 673.40) | 10712 rows/s | 7476779 cells/s
  speedup    : 1.23x (row / chunk median)

Memory (median across runs; isolated process peak VmHWM):
  chunk      : VmRSS 47448 KiB (46.34 MiB) -> 186052 KiB (181.69 MiB), delta +138604 KiB (+135.36 MiB) | VmHWM 186052 KiB (181.69 MiB, max 186432 KiB)
  row        : VmRSS 47476 KiB (46.36 MiB) -> 184456 KiB (180.13 MiB), delta +136980 KiB (+133.77 MiB) | VmHWM 184456 KiB (180.13 MiB, max 184504 KiB)

Verification parity: PASS (all 3 chunk + 3 row runs matched identically)
  rows=4500 nn_entity=4050 nn_short=4050 nn_detail=4050 nn_active=4050
  nn_m000=4050 nn_m346=4050 nn_m692=4050
  sum_m000=4687.500 sum_m346=750.000 sum_m692=-3250.000
  empty_detail=450 short_jp=450 long_jp=450 long_str=2250
  checksum=0x5015d15ecfeda7d6
```

- 高負荷・スワップ逼迫下の実行であり、`row` モードの最大値は最小値の約 2.1 倍まで振れています。
- 両モードが同じ行指向データセットを同じ連続順で読み出す条件下で、`chunk` モードは中央値で `row` モード比 `1.23x`（`341.91 ms` vs `420.10 ms`）でした。
- 全 6 実行（`chunk` 3 回 + `row` 3 回）の件数・NULL 数・数値合計・UTF-8 文字列長判定・チェックサム（`0x5015d15ecfeda7d6`）は完全に一致しました。
