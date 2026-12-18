-- =====================================================================
-- 00-build-perf.sql : benchmark database (separate from hotel_db)
--   createdb hotel_perf
--   psql -d hotel_perf -f perf/00-build-perf.sql
-- Builds the same schema, loads synthetic volume, runs the benchmarks.
-- Takes under a minute on a laptop.
-- =====================================================================
\set ON_ERROR_STOP on
\set QUIET on
\ir ../sql/01-schema.sql
\ir ../sql/02-views.sql
\ir ../sql/03-functions-triggers.sql
\ir 09-bulk-data.sql
\ir 10-benchmarks.sql
