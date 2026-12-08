# Queries, ORM Calls, Transactions & Concurrency Checklist

Use this checklist whenever a diff adds or modifies SQL queries, views, stored procedures, query builders, or ORM/repository code.

## 1. Execution Plans & Index Usability Against the Current Schema

For every new or modified query, check its `WHERE`, `JOIN ON`, `ORDER BY`, `GROUP BY`, and `DISTINCT` columns against the **actual indexes on the table**:

- **Full table scans on growing/large tables**:
  - MySQL `EXPLAIN` red flags: `type: ALL`, `type: index` (full index scan), `key: NULL`, `Using filesort`, `Using temporary`, huge `rows` estimate relative to returned rows.
  - PostgreSQL `EXPLAIN` red flags: `Seq Scan` on large tables, `Sort` spilling to disk (`external merge`), `Nested Loop` with high outer row count, `Hash Join` with large batches, `Filter` discarding most scanned rows.
- **Non-sargable predicates (index killers)**:
  - Functions or arithmetic on indexed columns: `WHERE YEAR(created_at) = 2026`, `WHERE LOWER(email) = ?` (without a matching functional/expression index), `WHERE amount + 10 > 100`.
  - Leading wildcards: `LIKE '%term%'` or `LIKE '%term'` on B-tree indexes (requires trigram `pg_trgm` GIN in Postgres, FULLTEXT, or search engine).
  - **Implicit type or collation conversion**: comparing a `VARCHAR` column to an integer (`WHERE code = 12345`), or joining columns with different data types / charsets / collations (`utf8mb4_unicode_ci` vs `utf8mb4_0900_ai_ci`) forces row-by-row casts and disables index lookups.
  - Negations (`!=`, `<>`, `NOT IN`, `IS NOT NULL`) on low-selectivity columns; `NOT IN` also has `NULL`-trap semantics (returns zero rows if the subquery yields any `NULL` — prefer `NOT EXISTS`).
- **Composite index mismatch**:
  - Query filters on `(b)` when the only index is `(a, b)` (violates leftmost prefix).
  - Query has range on `a` and equality on `b` (`WHERE a > ? AND b = ?`) against index `(a, b)` — `b` is not used for B-tree seeking.
  - `ORDER BY` direction mismatch or non-indexed sort column forcing `filesort` / `Sort` on large intermediate sets.
- **`OR` across different columns**: `WHERE a = ? OR b = ?` often defeats single B-tree index usage; check if `UNION ALL` (with disjoint conditions) or `UNION` is needed.

## 2. Query Shape, Pagination & Result Size

- **Unbounded result sets**: `SELECT` on a growing table without `LIMIT` (or without a bounded selective filter like PK/unique key). Can cause memory spikes, timeouts, and network saturation.
- **Deep `OFFSET` pagination**: `ORDER BY ... LIMIT 20 OFFSET 50000` scans and discards 50,000+ rows on every page. Flag on large/user-facing lists and recommend **keyset / cursor pagination** (`WHERE (created_at, id) < (?, ?) ORDER BY created_at DESC, id DESC LIMIT 20`).
- **`SELECT *`**:
  - Pulls unnecessary wide `TEXT`/`BLOB`/`JSON` columns (extra I/O, TOAST/off-page fetches, network/deserialization cost).
  - Prevents Index-Only / Covering Index scans.
  - Breaks silently when columns are added/reordered.
- **Expensive `COUNT(*)`**: `SELECT COUNT(*)` on large tables (especially in PostgreSQL MVCC where `COUNT(*)` must scan heap/visibility map, or MySQL with unindexed filters) just to check existence (use `EXISTS` / `LIMIT 1`) or render total page counts (consider estimates or cursor pagination without total count).
- **Large unbounded `IN (...)` lists**: passing user- or query-derived slices of hundreds/thousands of IDs into `IN (?, ?, ...)` degrades planner cache/performance and hits parameter/packet limits (MySQL `max_allowed_packet`, Postgres 65,535 bind params). Recommend batching or `= ANY($1)` (Postgres) / temp table / JOIN.
- **JOINs, Subqueries & CTEs**:
  - Accidental Cartesian product (missing/wrong `ON` predicate).
  - `LEFT JOIN` turned into `INNER JOIN` by a `WHERE right_table.col = ...` filter (logic bug + suboptimal plan).
  - Correlated subquery in `SELECT` or `WHERE` executing once per outer row — replace with `JOIN`, `EXISTS`, or window function.
  - `DISTINCT` used to paper over a fan-out join (causes expensive sort/hash dedup and hides a data-modeling or join bug).
  - `UNION` instead of `UNION ALL` when duplicates are impossible or irrelevant (forces unnecessary sort/hash dedup).
  - Repeatedly executing row-by-row `INSERT`/`UPDATE` in a loop instead of batched multi-row `INSERT` / `UNNEST` / `COPY`.

## 3. ORM & Application Call-Site Pitfalls

Always inspect the calling code around SQL/ORM changes:
- **N+1 query loops**: issuing a query (or triggering ORM lazy-loading of a relation) inside a `for`/`map`/iterator loop. Require eager loading (`Preload`/`JOIN`/`IN` batch fetch).
- **Hidden ORM queries**: checking whether an ORM hook, serializer, or getter fires extra queries per row, or whether an ORM `Save()` updates all columns (breaking PostgreSQL HOT updates and overwriting concurrent changes) instead of updating only changed columns.
- **Missing query/context timeouts**: database calls without `context.Context` / `statement_timeout` / `max_execution_time` can tie up connection pool slots indefinitely.
- **Connection pool exhaustion**: opening new connections per request, forgetting to close `rows`/`Rows.Close()`, or holding connections idle in transaction.

## 4. Transactions, Isolation, Locking & Concurrency

- **External I/O inside a transaction (CRITICAL on hot tables)**: calling HTTP APIs, gRPC services, message brokers, file/object storage, or `sleep` while a DB transaction is open holds row locks and connection pool slots for the duration of network latency/retries.
- **Long-running transactions**:
  - **PostgreSQL**: prevents `VACUUM` from reclaiming dead tuples across the whole database (table/index bloat, XID wraparound risk) and blocks DDL metadata locks.
  - **MySQL/InnoDB**: prevents undo-log purge (history list length growth), slows all MVCC reads, and increases lock wait timeouts.
- **Deadlock risk**:
  - Transactions acquiring locks on multiple rows or tables in **inconsistent order** (e.g., tx A locks `orders` then `accounts`, tx B locks `accounts` then `orders`, or batch updates without deterministic `ORDER BY id`). Require a consistent lock order and deadlock retry handling (MySQL error 1213 / Postgres `40P01`).
- **Row & gap locking**:
  - `SELECT ... FOR UPDATE` without a tight indexed predicate locks far more rows than intended (in MySQL `REPEATABLE READ`, locks **every scanned row and gap** — a full scan under `FOR UPDATE` effectively locks the whole table!).
  - Job queues / worker claim queries should use `FOR UPDATE SKIP LOCKED` (and `NOWAIT` where fast-fail is desired).
- **Race conditions / lost updates**:
  - Check-then-insert (`SELECT` to see if exists, then `INSERT`) without a `UNIQUE` constraint + atomic upsert (`INSERT ... ON CONFLICT DO UPDATE/NOTHING` in Postgres, `INSERT ... ON DUPLICATE KEY UPDATE` in MySQL).
  - Read-modify-write counters/balances (`SELECT balance`, compute in app, `UPDATE balance = ?`) without atomic SQL (`SET balance = balance - ? WHERE balance >= ?`), row lock (`FOR UPDATE`), or optimistic concurrency (`WHERE version = ?`).
- **Isolation level mismatches**:
  - Relying on read-your-writes across a **read replica** right after a write (replication lag → stale reads).
  - Assuming `READ COMMITTED` prevents phantom reads or non-repeatable reads across two statements in one transaction.
