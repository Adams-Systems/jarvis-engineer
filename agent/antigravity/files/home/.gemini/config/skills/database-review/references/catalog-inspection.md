# Read-Only Catalog & Plan Inspection Queries

When a read-only database MCP server is available (`mcp__mysql__mysql_query` for MySQL, `mcp__postgres__postgres_mcp_query` for PostgreSQL), run these strictly **read-only** queries to ground your review in real schema, index count, table size, and execution plans.

**Never** run `INSERT`, `UPDATE`, `DELETE`, `DDL`, or `EXPLAIN ANALYZE` on mutating statements.

---

## MySQL / InnoDB (`mcp__mysql__mysql_query`)

### 1. Full table definition (columns, PK, indexes, FKs, charset, engine)
```sql
SHOW CREATE TABLE <schema>.<table>;
```

### 2. Existing index count & index columns
```sql
SELECT
  index_name,
  non_unique,
  index_type,
  GROUP_CONCAT(column_name ORDER BY seq_in_index) AS columns
FROM information_schema.STATISTICS
WHERE table_schema = '<schema>'
  AND table_name = '<table>'
GROUP BY index_name, non_unique, index_type
ORDER BY index_name;
```

### 3. Approximate row count, data size, and index size
```sql
SELECT
  table_name,
  engine,
  table_rows AS approx_rows,
  ROUND(data_length / 1024 / 1024, 2) AS data_mb,
  ROUND(index_length / 1024 / 1024, 2) AS index_mb,
  ROUND((data_length + index_length) / 1024 / 1024, 2) AS total_mb
FROM information_schema.TABLES
WHERE table_schema = '<schema>'
  AND table_name = '<table>';
```

### 4. Redundant indexes (MySQL 5.7+ `sys` schema)
```sql
SELECT
  table_name,
  redundant_index_name,
  redundant_index_columns,
  dominant_index_name,
  dominant_index_columns
FROM sys.schema_redundant_indexes
WHERE table_schema = '<schema>'
  AND table_name = '<table>';
```

### 5. Unused indexes since last restart (`performance_schema`)
```sql
SELECT
  object_name AS table_name,
  index_name,
  count_read,
  count_write
FROM performance_schema.table_io_waits_summary_by_index_usage
WHERE object_schema = '<schema>'
  AND object_name = '<table>'
  AND index_name IS NOT NULL
  AND index_name <> 'PRIMARY'
ORDER BY count_read ASC, count_write DESC;
```

### 6. Execution plan (SELECT-only)
```sql
EXPLAIN FORMAT=TREE SELECT ...;
-- Fallback if older MySQL:
EXPLAIN SELECT ...;
```

---

## PostgreSQL (`mcp__postgres__postgres_mcp_query`)

### 1. Existing indexes, definitions, and sizes
```sql
SELECT
  i.indexname,
  pg_size_pretty(pg_relation_size(c.oid)) AS index_size,
  s.idx_scan,
  s.idx_tup_read,
  s.idx_tup_fetch,
  i.indexdef
FROM pg_indexes i
JOIN pg_class c ON c.relname = i.indexname
JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = i.schemaname
LEFT JOIN pg_stat_user_indexes s
  ON s.schemaname = i.schemaname AND s.indexrelname = i.indexname
WHERE i.schemaname = 'public'
  AND i.tablename = '<table>'
ORDER BY pg_relation_size(c.oid) DESC;
```

### 2. Total index count, estimated rows, table size vs index size, write churn
```sql
SELECT
  relname AS table_name,
  n_live_tup AS approx_live_rows,
  n_dead_tup AS approx_dead_rows,
  n_tup_ins,
  n_tup_upd,
  n_tup_del,
  n_tup_hot_upd,
  pg_size_pretty(pg_table_size(relid)) AS table_size,
  pg_size_pretty(pg_indexes_size(relid)) AS indexes_size,
  pg_size_pretty(pg_total_relation_size(relid)) AS total_size,
  (SELECT COUNT(*) FROM pg_indexes WHERE schemaname = s.schemaname AND tablename = s.relname) AS index_count
FROM pg_stat_user_tables s
WHERE schemaname = 'public'
  AND relname = '<table>';
```

### 3. Columns, types, nullability, and defaults
```sql
SELECT
  column_name,
  data_type,
  character_maximum_length,
  is_nullable,
  column_default
FROM information_schema.columns
WHERE table_schema = 'public'
  AND table_name = '<table>'
ORDER BY ordinal_position;
```

### 4. Constraints (PK, UNIQUE, FK, CHECK)
```sql
SELECT
  conname,
  contype,
  convalidated,
  pg_get_constraintdef(oid) AS definition
FROM pg_constraint
WHERE conrelid = 'public.<table>'::regclass
ORDER BY contype, conname;
```

### 5. Execution plan (SELECT-only; use `EXPLAIN` without `ANALYZE` first to avoid executing heavy queries)
```sql
EXPLAIN (COSTS, VERBOSE, FORMAT TEXT) SELECT ...;
```
