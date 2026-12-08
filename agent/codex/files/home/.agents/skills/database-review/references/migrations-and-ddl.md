# Migrations, Online DDL & Deploy Safety Checklist

Use this checklist whenever a diff adds or modifies SQL migrations, schema files, or ORM auto-migrations.

## 1. Locking & Online DDL — PostgreSQL

Every `ALTER TABLE` / `CREATE INDEX` acquires locks. On busy tables, even a brief `ACCESS EXCLUSIVE` lock queues behind long-running queries and **blocks all subsequent reads and writes** (lock queue pile-up).

- **`CREATE INDEX` / `DROP INDEX` / `REINDEX`**:
  - **CRITICAL** on large/hot tables if missing `CONCURRENTLY` (`CREATE INDEX` takes `SHARE` lock, blocking all writes; `DROP INDEX` takes `ACCESS EXCLUSIVE`, blocking reads and writes).
  - Note: `CREATE INDEX CONCURRENTLY` cannot run inside a transaction block (`BEGIN ... COMMIT`). Verify the migration runner disables transactions for that migration (e.g., `-- +goose NO TRANSACTION`, Flyway non-transactional, Prisma/knex/golang-migrate settings).
  - Remind that a failed `CREATE INDEX CONCURRENTLY` leaves an `INVALID` index that still incurs write overhead and must be dropped/rebuilt.
- **Lock timeouts**:
  - Flag risky DDL (`ALTER TABLE`, `ADD CONSTRAINT`, `DROP`, `RENAME`) on hot tables when `SET lock_timeout` (e.g., `2s`–`5s`) is absent — without it, a waiting `ACCESS EXCLUSIVE` lock will stall the entire application behind one slow query.
- **Adding columns**:
  - PostgreSQL 11+: `ADD COLUMN ... DEFAULT <non-volatile constant>` is metadata-only (fast, brief `ACCESS EXCLUSIVE` lock).
  - **CRITICAL** on large tables: volatile defaults (`random()`, `gen_random_uuid()`, `clock_timestamp()`, etc.) force a **full table rewrite** under `ACCESS EXCLUSIVE` lock.
- **Adding `NOT NULL` to an existing column**:
  - **CRITICAL** on large tables if done directly (`ALTER TABLE t ALTER COLUMN c SET NOT NULL` scans the whole table under `ACCESS EXCLUSIVE` lock).
  - Safe pattern: `ALTER TABLE t ADD CONSTRAINT c_not_null CHECK (c IS NOT NULL) NOT VALID;` (brief lock) → `ALTER TABLE t VALIDATE CONSTRAINT c_not_null;` (`SHARE UPDATE EXCLUSIVE`, allows reads/writes) → on PG 12+, `SET NOT NULL` can then reuse the validated check without a full scan.
- **Adding constraints (`FOREIGN KEY`, `CHECK`, `UNIQUE`)**:
  - **HIGH/CRITICAL** on large tables: `ADD CONSTRAINT ... FOREIGN KEY` / `CHECK` without `NOT VALID` scans the table under strong locks (`SHARE ROW EXCLUSIVE` / `ACCESS EXCLUSIVE`, and locks the referenced table too). Use `NOT VALID` followed by `VALIDATE CONSTRAINT`.
  - For `UNIQUE` constraints on large tables: create a `UNIQUE INDEX CONCURRENTLY` first, then `ALTER TABLE t ADD CONSTRAINT uq UNIQUE USING INDEX idx_uq`.
- **Changing column type (`ALTER COLUMN ... TYPE`)**:
  - **CRITICAL** on large tables if it triggers a table rewrite (e.g., `INT` → `BIGINT`, `VARCHAR` → `INT`, narrowing `VARCHAR`, changing `TIMESTAMP` → `TIMESTAMPTZ`). Only binary-coercible widenings (e.g., `VARCHAR(50)` → `VARCHAR(100)` or `TEXT`) skip the rewrite.

## 2. Locking & Online DDL — MySQL / InnoDB

MySQL chooses `INSTANT`, `INPLACE`, or `COPY` silently unless specified. A surprise `COPY` on a large table blocks all writes for the entire rebuild.

- **Explicit `ALGORITHM` & `LOCK`**:
  - Flag `ALTER TABLE` on large/hot tables that omits `ALGORITHM=...` and `LOCK=NONE` (where applicable), because MySQL can silently fall back to `COPY` or `LOCK=SHARED`/`EXCLUSIVE`.
  - Verify whether the operation actually supports `INSTANT` (MySQL 8.0+: adding/dropping/renaming columns under eligible conditions), `INPLACE` (adding/dropping secondary indexes, extending `VARCHAR` within the same length-byte boundary: `<=255` bytes vs `>=256` bytes — crossing 255 bytes in `utf8mb4` forces `COPY`!), or requires `COPY` (changing column type, changing `NULL`↔`NOT NULL` in many cases, changing PK, changing charset, reducing `VARCHAR` length).
  - **Metadata Lock (MDL) queue**: even `INPLACE` / `INSTANT` acquires a brief exclusive MDL at start and commit. Long-running transactions block MDL acquisition and stall all subsequent queries on the table.
  - For very large or high-write tables undergoing `COPY` or heavy `INPLACE` rebuilds, recommend `gh-ost` or `pt-online-schema-change`.
- **Adding `NOT NULL` / `DEFAULT`**:
  - Check whether `STRICT_TRANS_TABLES` / existing NULLs will fail the migration or trigger a table rebuild.

## 3. Zero-Downtime & Rolling-Deploy Ordering (Expand & Contract)

During a rolling deployment, **old and new application versions run simultaneously** against the same database schema.

- **CRITICAL — Breaking old code**:
  - Dropping a column or table still referenced by currently deployed code (or `SELECT *` / ORM models mapping all columns).
  - Renaming a column or table in place.
  - Adding a `NOT NULL` column without a `DEFAULT` (old app `INSERT`s omit the column and fail).
  - Narrowing a column length, removing an `ENUM` value, or adding a `CHECK`/`UNIQUE` constraint that old app writes violate.
- **Required multi-step Expand & Contract sequence**:
  1. **Expand**: add new column/table (nullable or with default), deploy dual-write/tolerant code.
  2. **Backfill**: populate existing rows in small throttled batches.
  3. **Switch**: deploy code reading/writing the new structure and stop referencing the old one.
  4. **Contract**: in a later migration after rollout completes, add `NOT NULL` / drop old column/table.

## 4. Data Backfills & Bulk DML in Migrations

- **CRITICAL**: unbounded `UPDATE t SET ...` or `DELETE FROM t WHERE ...` on a large table inside a migration:
  - Holds row/gap locks for minutes/hours, causing timeouts and deadlocks.
  - Bloats MySQL InnoDB undo logs / binlogs and causes severe **replication lag**.
  - Bloats PostgreSQL dead tuples / WAL and overwhelms autovacuum.
- **Required pattern**:
  - Run large backfills outside blocking deploy migrations (or in throttled batches of e.g. 500–5,000 rows by PK range, committing per batch with brief pauses and monitoring replication lag).
  - Ensure backfills are **idempotent** and **resumable** if interrupted mid-way.

## 5. Rollback, Idempotency & Transaction Safety

- **Irreversible changes**: flag destructive migrations (`DROP COLUMN`, `DROP TABLE`, lossy data transformation) that lack a safe rollback strategy or explicit backup/archive step.
- **Missing or broken down-migration**: if the project maintains `up`/`down` migrations, verify the `down` script exists, matches the `up` script, and does not silently drop unrelated data or fail on constraints.
- **Mixed DDL + DML**: in MySQL, **every DDL statement causes an implicit `COMMIT`**, breaking transaction atomicity if a later statement in the same migration fails. Flag multi-DDL migrations that leave partial schema state without idempotency (`IF NOT EXISTS` / `IF EXISTS`) or recovery plan.
- **ORM auto-migrations**: flag production startup hooks running `AutoMigrate` / `synchronize: true` / `ddl-auto: update` on production databases.
