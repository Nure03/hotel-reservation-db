-- =====================================================================
-- 10-benchmarks.sql : measure each secondary index instead of assuming
-- Run in hotel_perf after 09-bulk-data.sql. For every query, the median
-- execution time of 9 runs is taken from EXPLAIN ANALYZE, first with
-- the index dropped and then with it rebuilt. B4 tests the GiST index
-- that the double-booking constraint creates; because that index cannot
-- be dropped without dropping the constraint, B4 switches index use off
-- in the planner instead. W1 measures the cost side: inserts get slower
-- when there is one more index to maintain.
-- =====================================================================
\set ON_ERROR_STOP on
\set QUIET on
\pset footer off
SET client_min_messages = warning;

CREATE TEMP TABLE bench_result (
    id text, query text, phase text, median_ms numeric, scans text
);

-- median of n runs of EXPLAIN ANALYZE, plus the scan types the plan used
CREATE PROCEDURE pg_temp.bench(p_id text, p_label text, p_phase text, p_sql text, p_runs int DEFAULT 9)
LANGUAGE plpgsql AS $$
DECLARE
    v_plan  jsonb;
    v_times numeric[] := '{}';
BEGIN
    FOR i IN 1..p_runs LOOP
        EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) ' || p_sql INTO v_plan;
        v_times := v_times || (v_plan -> 0 ->> 'Execution Time')::numeric;
    END LOOP;
    INSERT INTO bench_result
    SELECT p_id, p_label, p_phase,
           (SELECT round(percentile_cont(0.5) WITHIN GROUP (ORDER BY t)::numeric, 3) FROM unnest(v_times) t),
           (SELECT string_agg(DISTINCT n #>> '{}', ', ')
            FROM   jsonb_path_query(v_plan, 'strict $.**."Node Type"') n
            WHERE  n #>> '{}' LIKE '%Scan%');
END $$;

-- the queries under test ------------------------------------------------
\set b1 'SELECT r.reservation_id, rr.stay FROM guest g JOIN reservation r ON r.guest_id = g.guest_id JOIN reservation_room rr ON rr.reservation_id = r.reservation_id WHERE lower(g.email) = ''guest4242@perf.example'''
\set b2 'SELECT (SELECT coalesce(sum(amount), 0) FROM payment WHERE reservation_id = 123456) AS paid, (SELECT coalesce(sum(quantity * unit_price), 0) FROM service_charge WHERE reservation_id = 123456) AS extras'
\set b3 'SELECT rr.reservation_id, rr.room_id FROM reservation_room rr WHERE rr.hotel_id = 17 AND lower(rr.stay) = DATE ''2026-03-02'' AND rr.released_at IS NULL'
\set b4 'SELECT r.room_id FROM room r WHERE r.hotel_id = 17 AND r.room_type_id = 3 AND NOT EXISTS (SELECT 1 FROM reservation_room x WHERE x.room_id = r.room_id AND x.released_at IS NULL AND x.stay && daterange(''2026-03-04'', ''2026-03-07''))'

-- phase 1: without the secondary indexes --------------------------------
DROP INDEX IF EXISTS reservation_guest_idx, payment_resv_idx, service_charge_resv_idx, rr_arrival_idx;
ANALYZE;
CALL pg_temp.bench('B1', 'Guest history by email',      'before', :'b1');
CALL pg_temp.bench('B2', 'Folio totals, one booking',    'before', :'b2');
CALL pg_temp.bench('B3', 'Arrivals list, hotel and day', 'before', :'b3');

SET enable_indexscan = off; SET enable_bitmapscan = off;
CALL pg_temp.bench('B4', 'Availability search (GiST)',   'before', :'b4');
RESET enable_indexscan; RESET enable_bitmapscan;

-- phase 2: with the indexes from 01-schema.sql --------------------------
CREATE INDEX reservation_guest_idx   ON reservation (guest_id);
CREATE INDEX service_charge_resv_idx ON service_charge (reservation_id);
CREATE INDEX payment_resv_idx        ON payment (reservation_id);
CREATE INDEX rr_arrival_idx          ON reservation_room (hotel_id, lower(stay)) WHERE released_at IS NULL;
ANALYZE;
CALL pg_temp.bench('B1', 'Guest history by email',      'after', :'b1');
CALL pg_temp.bench('B2', 'Folio totals, one booking',    'after', :'b2');
CALL pg_temp.bench('B3', 'Arrivals list, hotel and day', 'after', :'b3');
CALL pg_temp.bench('B4', 'Availability search (GiST)',   'after', :'b4');

-- W1: write cost of one extra index, measured on an empty copy of payment
CREATE TEMP TABLE payment_copy (LIKE payment INCLUDING ALL);   -- keeps PK, identity, CHECKs
CALL pg_temp.bench('W1', 'Insert 50,000 payments', 'before',
       'INSERT INTO payment_copy (reservation_id, kind, method, amount) SELECT 1 + g % 200000, ''deposit'', ''card'', 10 FROM generate_series(1, 50000) g', 5);
TRUNCATE payment_copy;
CREATE INDEX ON payment_copy (reservation_id);
CALL pg_temp.bench('W1', 'Insert 50,000 payments', 'after',
       'INSERT INTO payment_copy (reservation_id, kind, method, amount) SELECT 1 + g % 200000, ''deposit'', ''card'', 10 FROM generate_series(1, 50000) g', 5);
DROP TABLE payment_copy;

\echo
\echo '== Index benchmarks on 249,600 stays (median of 9 runs; W1 median of 5)'
SELECT b.id,
       b.query,
       b.median_ms                          AS without_ms,
       a.median_ms                          AS with_ms,
       CASE WHEN b.id = 'W1'
            THEN round(100.0 * (a.median_ms - b.median_ms) / b.median_ms, 0) || '% slower'
            ELSE round(b.median_ms / nullif(a.median_ms, 0), 0) || 'x faster' END AS effect,
       b.scans                              AS plan_without,
       a.scans                              AS plan_with
FROM   bench_result b
JOIN   bench_result a ON a.id = b.id AND a.phase = 'after'
WHERE  b.phase = 'before'
ORDER  BY b.id;

\echo '== Storage cost of the indexes'
SELECT indexrelid::regclass AS index_name,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM   pg_index
WHERE  indexrelid::regclass::text IN ('reservation_guest_idx', 'payment_resv_idx',
                                      'service_charge_resv_idx', 'rr_arrival_idx',
                                      'rr_no_double_booking')
ORDER  BY pg_relation_size(indexrelid) DESC;
