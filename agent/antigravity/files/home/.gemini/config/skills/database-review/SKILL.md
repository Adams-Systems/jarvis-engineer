---
name: database-review
description: Comprehensive production database review rubric for relational databases (MySQL/InnoDB, PostgreSQL, and general SQL). Covers mandatory schema and catalog inspection, index proliferation and write amplification, table size and hot-table risk, online DDL and lock safety, zero-downtime migrations, query and ORM performance, transactions and locking, data modeling, integrity, PII, and severity calibration.
---

# Database Review Rubric

Use this skill whenever reviewing SQL files, migrations, DDL/schema changes, embedded SQL, query builders, or ORM/repository code.

Never review a query, index, or `ALTER TABLE` statement in isolation. Every database change must be evaluated against the **current table schema, full existing index set, table size/hotness, write/read profile, and rolling-deploy compatibility**.

## Phase 1: Mandatory Context & Schema Inspection

Before judging any change, gather context for **every table** touched by the diff:

1. **Identify the database engine**
   - Default to MySQL/InnoDB unless the diff or repository shows PostgreSQL markers (`pgx`, `lib/pq`, `psycopg`, `asyncpg`, `JSONB`, `TIMESTAMPTZ`, `ON CONFLICT`, `RETURNING`, `pg_`, `SERIAL`, `BIGSERIAL`, `CREATE EXTENSION`, `USING gin`, `USING gist`, `CONCURRENTLY`).
2. **Inspect the current schema in the repository**
   - Read the table's current definition from schema dumps (`schema.sql`, `structure.sql`), migration history, or ORM models/entities (GORM, Prisma, Drizzle, TypeORM, SQLAlchemy, Hibernate, Ent, sqlc).
   - List **every existing index** (including PK and UNIQUE constraints), foreign keys, triggers, partitioning, column types, nullability, charsets/collations, and defaults.
3. **Inspect live catalog metadata when a read-only DB MCP is available**
   - Use the read-only MCP tool matching the engine (`mcp__mysql__mysql_query` for MySQL, `mcp__postgres__postgres_mcp_query` for PostgreSQL) with the read-only queries in [catalog-inspection.md](references/catalog-inspection.md).
   - Check: **total index count**, **redundant or unused indexes**, **estimated row count, table size, and total index size**, **current columns/constraints**, and **`EXPLAIN` plans** (SELECT-only; never run writes or `EXPLAIN ANALYZE` on mutating statements).
   - If no live DB is available, rely on the repository schema/migrations and explicitly note in any size-dependent finding that live row count / index usage could not be verified — still report every structural defect (e.g., excessive index count in schema, redundant index, missing online DDL, full-scan query).
4. **Trace application call sites**
   - Inspect the callers of every changed query or ORM call: loops (N+1), transaction boundaries (external I/O inside tx), pagination, retry/idempotency logic, and error handling.

## Phase 2: Modular Deep-Dive Checklists

Read every reference file that applies to the diff:

- **Schema, tables, columns, PKs, FKs, indexes, index count, partitioning, PII**: [schema-and-indexes.md](references/schema-and-indexes.md)
- **Migrations, DDL, locking, zero-downtime deploy, backfills, rollback**: [migrations-and-ddl.md](references/migrations-and-ddl.md)
- **Queries, ORM calls, execution plans, pagination, transactions, deadlocks, concurrency**: [queries-and-transactions.md](references/queries-and-transactions.md)
- **Read-only MySQL & PostgreSQL catalog / `EXPLAIN` queries**: [catalog-inspection.md](references/catalog-inspection.md)

## Phase 3: Severity Calibration (Critical / High / Medium / Low)

Map every verified defect to one severity from the `code-review` rule, based on actual production impact and likelihood:

### CRITICAL — Outage, prolonged lock, or data loss/corruption
- **Blocking DDL on a large or hot table**: PostgreSQL `CREATE INDEX` / `DROP INDEX` without `CONCURRENTLY`; `ALTER COLUMN TYPE` rewriting the table; adding `NOT NULL` without a safe default or `NOT VALID` check; `ADD CONSTRAINT` (FK/CHECK/UNIQUE) without `NOT VALID` + `VALIDATE CONSTRAINT`; MySQL `ALTER TABLE` forcing `ALGORITHM=COPY` or exclusive lock without online DDL (`ALGORITHM=INSTANT`/`INPLACE`, `LOCK=NONE`) or `gh-ost`/`pt-osc`.
- **Rolling-deploy breakage**: dropping or renaming a table or column still read/written by currently deployed application code in a single release; tightening a constraint or changing a column type incompatibly before code stops writing old values.
- **Destructive or unguarded DML/DDL**: `DROP TABLE`/`TRUNCATE`/irreversible column drop without backup/expand-contract; `UPDATE` or `DELETE` without a selective `WHERE` clause; unbatched full-table backfill `UPDATE`/`DELETE` inside one migration/transaction.
- **Runaway query / OOM**: accidental Cartesian join, unbounded query loading an entire large table into memory.
- **Transaction holding locks across external I/O** (HTTP, RPC, queue publish, sleep) on a hot/contended table.
- **Key exhaustion**: 32-bit signed `INT` primary key / `AUTO_INCREMENT` / `SERIAL` on a high-growth or append-only table.

### HIGH (Important) — Severe performance degradation, write amplification, contention, or integrity defect
- **Over-indexing / index proliferation**: adding an index to a table that already has a high index count (scrutinize at >=6–8 indexes; flag strongly at >=10–15; treat 20–30+ indexes on a relational table as a severe write-amplification, memory/buffer-pool, planner-overhead, and PostgreSQL HOT-update / InnoDB change-buffer hazard) without consolidating or dropping unused/redundant indexes.
- **Redundant or duplicate index**: new index duplicates an existing index/PK/UNIQUE, is already covered by a leftmost prefix of an existing composite index, or makes an existing index redundant without removing it.
- **Missing or unusable index on a non-trivial query**: `WHERE`, `JOIN`, `ORDER BY`, or `GROUP BY` causing a full table scan (`type: ALL` / `Seq Scan`) or expensive filesort on a growing/large table; non-sargable predicate (`FUNCTION(col)`, implicit type/collation cast, leading wildcard `LIKE '%foo'`) defeating an existing index.
- **N+1 query loop**: executing a query or ORM lazy-load inside a loop over a result set.
- **Unbounded result set or deep `OFFSET` pagination** on a growing/large table (`LIMIT` missing, or `OFFSET` scaling linearly with page depth).
- **Locking, deadlock, or MVCC/undo hazard**: inconsistent lock acquisition order across transactions; broad `SELECT ... FOR UPDATE` without `SKIP LOCKED`/`NOWAIT` or tight index predicate; MySQL `REPEATABLE READ` gap-lock contention on non-indexed/range updates; long-running transaction blocking PostgreSQL `VACUUM` (bloat/XID wraparound) or MySQL undo log purge.
- **Data integrity / concurrency race**: check-then-insert or read-modify-write without a `UNIQUE` constraint + atomic upsert (`ON CONFLICT` / `ON DUPLICATE KEY UPDATE`) or proper row/optimistic locking; unindexed foreign key referencing column in PostgreSQL (causes full child scan and lock on parent delete/update); `ON DELETE CASCADE` on a large child table.
- **Incorrect data types for domain integrity**: `FLOAT`/`DOUBLE` for money or exact decimals; MySQL `TIMESTAMP` (2038 overflow) for long-lived/future dates; PostgreSQL `TIMESTAMP` without time zone for instants; MySQL `utf8` (`utf8mb3`) instead of `utf8mb4` or mismatched charset/collation between joined columns.
- **Unsafe migration mechanics**: non-idempotent or unrecoverable migration mixing DDL and DML; missing `lock_timeout` / `statement_timeout` on risky PostgreSQL DDL; missing rollback plan for destructive or locking schema changes.

### MEDIUM (Recommended) — Material performance, scalability, or maintainability risk
- **Suboptimal composite index design**: wrong column order (range before equality), low-selectivity leading column without justification, overly wide index (>4–5 columns or large `VARCHAR`/`TEXT`), or missing covering/partial/expression index where hot queries repeatedly hit the heap.
- **Clustered PK / fragmentation penalty**: random UUIDv4 as MySQL/InnoDB clustered primary key (causes B-tree page splits, fragmentation, and bloats every secondary index with 16–36 bytes).
- **Inefficient query patterns**: `SELECT *` fetching wide/TEXT/BLOB/JSON columns or preventing index-only scans; `COUNT(*)` on large tables for pagination/UI badges; `DISTINCT` masking a broken join; correlated subquery replaceable by `JOIN` or window function; `OR` across different columns defeating index usage; large unbounded `IN (...)` lists.
- **Schema hygiene with real impact**: missing `NOT NULL` on logically required columns; `ENUM` on frequently changing value sets (especially in MySQL/Postgres DDL friction); partitioning without partition key in PK/UNIQUE/queries or missing catch-all/future partitions.
- **PII handling in schema**: newly added PII columns stored in plaintext or unnecessarily indexed (increasing leak surface and write/storage overhead) without hashing, encryption, or retention consideration.
- **Dialect mismatch**: syntax or semantics from the wrong engine (e.g., PostgreSQL `NULLS LAST`/`ILIKE`/partial index syntax in MySQL, or MySQL `AUTO_INCREMENT`/`ON DUPLICATE KEY` in PostgreSQL).

### LOW — Minor actionable best practice
- Avoidable `UNION` instead of `UNION ALL` when duplicates cannot occur or do not matter.
- Redundant `ORDER BY` inside subqueries/CTEs that the outer query ignores.
- Implicit column lists in `INSERT INTO tbl VALUES (...)` (fragile against future column additions).
- Minor naming inconsistency or missing `IF EXISTS`/`IF NOT EXISTS` where the repo's migration style expects it.

## Guardrails

- **Verify before reporting**: check existing migrations, models, callers, and (when available) live catalog metadata so findings are grounded in evidence, not guesses.
- **Do not duplicate**: report each underlying database defect once at its highest applicable severity.
- **Stay in scope**: leave SQL injection, grants/roles, and secrets to the security reviewer, and non-database logic/style/tests to the code reviewer (unless that reviewer was omitted from `Reviewers in this run:` and the defect is CRITICAL/HIGH).
- **Never write to the database**: only read-only catalog queries and `EXPLAIN` on `SELECT` statements are permitted.
