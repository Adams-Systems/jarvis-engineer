# Schema Design & Index Health Checklist

Use this checklist whenever a diff creates or alters a table, column, constraint, partition, or index.

## 1. Index Proliferation & Write Amplification (ALWAYS CHECK)

Before approving any `CREATE INDEX` / `ADD INDEX` / `ADD UNIQUE`, count **all existing indexes** on the table (from repo schema/migrations and, when available, live DB catalog).

### Thresholds & Trade-Offs
- **1–5 indexes**: normal for OLTP tables.
- **6–9 indexes**: audit for redundancy, overlap, and write frequency before adding another.
- **10–15 indexes**: **HIGH** risk on write-active or large tables — flag unless the new index clearly replaces/consolidates existing ones or the table is strictly read-mostly/small.
- **16–30+ indexes**: **HIGH** (or **CRITICAL** on high-write hot tables) — every `INSERT` and `DELETE` updates every index; every `UPDATE` touching an indexed column updates each affected index.
  - **PostgreSQL impact**: breaks **HOT (Heap-Only Tuple)** updates whenever any indexed column changes, multiplying table/index bloat, WAL volume, `VACUUM` load, buffer cache pressure, and query planner time (planner evaluates every index on every query).
  - **MySQL/InnoDB impact**: every secondary index stores the full clustered PK, inflates disk & `innodb_buffer_pool_size` usage, saturates the InnoDB change buffer, increases redo/undo log volume, and slows replication apply.
- **Actionable recommendation**: before adding a new index to an already heavily indexed table, require checking whether an existing composite index can be extended/reordered to serve both queries, whether unused indexes (`idx_scan = 0` in Postgres, `COUNT_READ = 0` in MySQL `performance_schema`) or redundant prefix indexes can be dropped in the same effort, or whether the query belongs on a read replica / analytics store.

## 2. Redundant, Duplicate & Overlapping Indexes

Check every new index against the table's full existing index list (PK, UNIQUE, and secondary indexes):
- **Exact duplicate**: same columns in the same order (even with a different name or index type).
- **Leftmost-prefix redundancy (B-tree)**:
  - Adding `(a)` when `(a, b)` already exists is redundant (unless `(a)` is `UNIQUE` and `(a, b)` is not).
  - Adding `(a, b)` when `(a)` already exists makes `(a)` redundant (unless `(a)` is `UNIQUE`) — flag that `(a)` should be dropped to avoid bloat.
  - In **MySQL/InnoDB**, the clustered PK is implicitly appended to every secondary index: `(a, pk)` is redundant with `(a)`.
- **Constraint-backed duplicates**: adding a plain index on a column that already has a `PRIMARY KEY` or `UNIQUE` constraint (both already create an index).
- **Partial / filtered index overlap**: in PostgreSQL, check whether an existing partial index already covers the predicate or whether the new index should be partial (`WHERE status = 'active'`, `WHERE deleted_at IS NULL`) to stay small.

## 3. Composite, Covering & Specialized Indexes

- **Column ordering (B-tree equality-first rule)**:
  1. Equality predicates (`=`, `IN` with few values) first — higher selectivity / reusable prefix first.
  2. Sort (`ORDER BY`) or range (`>`, `<`, `BETWEEN`) column next. A range predicate stops B-tree index usage for subsequent columns in the same index.
- **Index width**: avoid indexing wide `VARCHAR(500+)`, `TEXT`, or `JSON` columns directly in B-tree (use prefix index in MySQL if acceptable, hash/generated column, or GIN/full-text/trigram in PostgreSQL).
- **Covering indexes**: for hot queries, `INCLUDE (col)` (PostgreSQL) or trailing columns (MySQL) can enable Index-Only Scans — but do not bloat an index with many wide columns on a write-heavy table.
- **PostgreSQL index types**:
  - `GIN` for `JSONB` (`@>`, `?`, `?&`, `?|`), arrays (`@>`, `&&`), `tsvector`, `pg_trgm`. Warn that `GIN` has higher write cost (pending list / `fastupdate`) on high-churn tables; prefer `jsonb_path_ops` when only `@>` is needed.
  - `GiST` for ranges, geometric/PostGIS, exclusion constraints.
  - `BRIN` for very large, naturally append-only / physically ordered time-series tables (tiny footprint compared to B-tree).
- **Low-cardinality standalone indexes**: indexing a boolean or 2–3 value status column alone on a large table rarely helps B-tree scans unless paired in a composite index or made a PostgreSQL partial index for the rare value.

## 4. Table Size, Growth & Hot-Table Awareness

Assess whether the affected table is **large or high-churn** (from live catalog stats when available, or from domain/schema clues: events, logs, audit, transactions, orders, payments, messages, sessions, ledger, metrics, outbox):
- **Table & index size ratio**: if total index size already exceeds table data size (e.g., >1.5x–2x table size), adding more indexes is a strong red flag for memory/buffer-pool exhaustion.
- **Partitioning**:
  - Consider time/range partitioning for append-only tables expected to exceed tens/hundreds of millions of rows (retrofitting later requires a full rebuild).
  - Verify the partition key is included in `PRIMARY KEY` and all `UNIQUE` constraints (required by both MySQL and PostgreSQL).
  - Verify queries filter on the partition key (otherwise partition pruning fails and every partition is scanned).
  - Verify a partition creation / retention strategy exists (and `MAXVALUE` / `DEFAULT` catch-all where appropriate).

## 5. Primary Keys & Data Types

- **Primary Key**:
  - Every table should have an explicit `PRIMARY KEY` (especially InnoDB, which otherwise creates a hidden 6-byte row-id with global mutex contention, and replication/CDC tools that require PKs).
  - **32-bit integer overflow**: flag `INT` / `SERIAL` PKs on high-growth, event, log, or transactional tables — require `BIGINT` (`BIGINT UNSIGNED AUTO_INCREMENT` in MySQL, `BIGINT GENERATED ALWAYS AS IDENTITY` / `BIGSERIAL` in PostgreSQL).
  - **Clustered PK in MySQL/InnoDB**: flag random `UUIDv4` (especially `CHAR(36)`/`VARCHAR(36)`) as InnoDB PK — causes severe B-tree page splits, random I/O, fragmentation, and appends 36 bytes to every secondary index. Prefer monotonic `BIGINT` (with UUID in a secondary `UNIQUE` column) or binary `UUIDv7` (`BINARY(16)`).
- **Numeric & Monetary**:
  - Never use `FLOAT`/`DOUBLE`/`REAL` for money, rates, or exact quantities — require `DECIMAL(p, s)` / `NUMERIC(p, s)` or integer minor units (`BIGINT` cents).
- **Date & Time**:
  - MySQL: prefer `DATETIME(6)` over `TIMESTAMP` (which overflows in 2038) for general/future dates; store UTC consistently.
  - PostgreSQL: prefer `TIMESTAMPTZ` (`TIMESTAMP WITH TIME ZONE`) over `TIMESTAMP` without time zone for instants.
- **Strings, Charsets & Collations**:
  - MySQL: require `utf8mb4` (never `utf8` / `utf8mb3` which truncates 4-byte UTF-8). Check that joined/compared columns share the same charset and collation (mismatches force implicit conversion and disable index usage).
  - PostgreSQL: `TEXT` and `VARCHAR(n)` have identical storage/performance; prefer `TEXT` + `CHECK` constraint over arbitrary `VARCHAR(255)` limits unless a hard length cap is a domain requirement.
- **JSON**:
  - PostgreSQL: always `JSONB`, never `JSON` (unless exact whitespace/key-order preservation is required).
  - Avoid dumping relational/frequently-filtered/joined entities into JSON blobs without proper columns or generated/indexed fields.
- **Nullability & Constraints**:
  - Prefer `NOT NULL` with sensible defaults on required columns (prevents 3-valued logic bugs and simplifies optimizer plans).
  - Avoid `ENUM` for frequently changing statuses (ALTERing ENUMs can cause table rebuilds in MySQL or non-removable values in PostgreSQL); prefer lookup tables or `TEXT` + `CHECK` constraint.

## 6. Foreign Keys, Referential Integrity & Cascading

- **PostgreSQL unindexed foreign keys**: PostgreSQL does **not** automatically create an index on the referencing (child) column of a `FOREIGN KEY`. Deleting or updating a parent PK triggers a sequential scan and lock on the entire child table. Flag missing child-side FK indexes on non-trivial tables.
- **MySQL foreign keys**: InnoDB auto-creates an index on the referencing column if none exists — verify this doesn't silently add a redundant index when a composite index already starts with that column.
- **Cascade bombs**: flag `ON DELETE CASCADE` / `ON UPDATE CASCADE` on relationships where a parent row can own thousands/millions of child rows (causes huge locks, undo/WAL spikes, and replication lag).
- **Orphan & uniqueness protection**: verify `UNIQUE` constraints enforce business uniqueness in the database (not only in application code).

## 7. PII & Sensitive Columns

- Flag newly added or modified columns holding PII (email, phone, SSN/CPF/tax ID, national ID, address, DOB, IP, payment/bank/card data, auth tokens):
  - Check whether plaintext storage is necessary or if hashing/encryption/tokenization is expected.
  - Flag indexing raw sensitive PII unnecessarily (leaks into index pages, backups, query logs/stats, and bloats writes).
  - Check whether soft-delete / retention / anonymization impacts `UNIQUE` constraints (e.g., unique email on active users via partial index in Postgres or nullable/generated column in MySQL).
