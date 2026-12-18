-- =====================================================================
-- 06-analytical-queries.sql : the questions the business asks
-- Read-only. Each query names the use case it serves and the SQL
-- features it shows. Sample data date: 10 December 2026.
-- =====================================================================
\set QUIET on
\pset footer off

\echo
\echo '== Q1  Availability: free rooms in Berlin, 8 to 11 January 2027, for 2 adults'
\echo '       (anti-join with range overlap, function call per group)'
SELECT rt.code,
       rt.name,
       count(*)                                                                 AS free_rooms,
       fn_stay_price(1, rt.room_type_id, daterange('2027-01-08', '2027-01-11')) AS quote_3_nights
FROM   room r
JOIN   room_type rt ON rt.room_type_id = r.room_type_id
WHERE  r.hotel_id = 1
AND    r.status = 'in_service'
AND    rt.max_occupancy >= 2
AND    NOT EXISTS (SELECT 1
                   FROM   reservation_room x
                   WHERE  x.room_id = r.room_id
                   AND    x.released_at IS NULL
                   AND    x.stay && daterange('2027-01-08', '2027-01-11'))
GROUP  BY rt.room_type_id, rt.code, rt.name
ORDER  BY quote_3_nights;

\echo '== Q2  November 2026 performance: occupancy, ADR and RevPAR per hotel'
\echo '       (CTEs, generate_series for room-night supply, derived ratios)'
WITH nights AS (
    SELECT d::date AS night
    FROM   generate_series(date '2026-11-01', date '2026-11-30', interval '1 day') AS d
), supply AS (
    SELECT r.hotel_id, count(*) AS available
    FROM   room r CROSS JOIN nights
    WHERE  r.status <> 'retired'
    GROUP  BY r.hotel_id
), sold AS (
    SELECT hotel_id, count(*) AS sold, sum(night_revenue) AS revenue
    FROM   v_room_night
    WHERE  night BETWEEN date '2026-11-01' AND date '2026-11-30'
    GROUP  BY hotel_id
)
SELECT h.city,
       s.available                                         AS room_nights_available,
       coalesce(d.sold, 0)                                 AS room_nights_sold,
       round(100.0 * coalesce(d.sold, 0) / s.available, 1) AS occupancy_pct,
       round(d.revenue / nullif(d.sold, 0), 2)             AS adr_eur,
       round(coalesce(d.revenue, 0) / s.available, 2)      AS revpar_eur
FROM   hotel h
JOIN   supply s    ON s.hotel_id = h.hotel_id
LEFT   JOIN sold d ON d.hotel_id = h.hotel_id
ORDER  BY revpar_eur DESC;

\echo '== Q3  Realised revenue per hotel and month with a running total'
\echo '       (FULL JOIN of two aggregates, window SUM OVER PARTITION)'
WITH room_rev AS (
    SELECT hotel_id, date_trunc('month', night)::date AS month, sum(night_revenue) AS rooms
    FROM   v_room_night
    WHERE  night < date '2026-12-10'
    GROUP  BY 1, 2
), extra_rev AS (
    SELECT r.hotel_id, date_trunc('month', sc.charged_at)::date AS month,
           sum(sc.quantity * sc.unit_price) AS extras
    FROM   service_charge sc
    JOIN   reservation r ON r.reservation_id = sc.reservation_id
    GROUP  BY 1, 2
), monthly AS (
    SELECT coalesce(a.hotel_id, b.hotel_id) AS hotel_id,
           coalesce(a.month, b.month)       AS month,
           coalesce(a.rooms, 0)             AS rooms,
           coalesce(b.extras, 0)            AS extras
    FROM   room_rev a
    FULL   JOIN extra_rev b ON b.hotel_id = a.hotel_id AND b.month = a.month
)
SELECT h.city,
       to_char(m.month, 'Mon YYYY')                       AS month,
       m.rooms                                            AS room_revenue,
       m.extras                                           AS extras_revenue,
       m.rooms + m.extras                                 AS total,
       sum(m.rooms + m.extras) OVER (PARTITION BY m.hotel_id
                                     ORDER BY m.month)    AS running_total
FROM   monthly m
JOIN   hotel h ON h.hotel_id = m.hotel_id
ORDER  BY h.city, m.month;

\echo '== Q4  Top 10 guests by spend on completed stays, with loyalty tier'
\echo '       (GROUP BY, RANK window function, CASE)'
SELECT rank() OVER (ORDER BY sum(amount_due) DESC) AS rank,
       guest_name,
       count(*)                                     AS stays,
       sum(nights)                                  AS nights,
       sum(amount_due)                              AS spend_eur,
       CASE WHEN sum(nights) >= 15 THEN 'Gold'
            WHEN sum(nights) >= 10 THEN 'Silver'
            ELSE 'Bronze' END                       AS tier
FROM   v_reservation_folio
WHERE  status = 'checked_out'
GROUP  BY guest_id, guest_name
ORDER  BY rank
LIMIT  10;

\echo '== Q5  Lost business by booking channel'
\echo '       (conditional aggregation with FILTER, date arithmetic)'
SELECT r.channel,
       count(*)                                                    AS bookings,
       count(*) FILTER (WHERE r.status = 'cancelled')              AS cancelled,
       count(*) FILTER (WHERE r.status = 'no_show')                AS no_shows,
       round(100.0 * count(*) FILTER (WHERE r.status IN ('cancelled', 'no_show'))
             / count(*), 1)                                        AS lost_pct,
       round(avg(f.check_in - (r.booked_at AT TIME ZONE 'Europe/Berlin')::date), 1) AS avg_lead_days
FROM   reservation r
JOIN   v_reservation_folio f ON f.reservation_id = r.reservation_id
GROUP  BY r.channel
ORDER  BY lost_pct DESC;

\echo '== Q6  Guests in house with money still owed, by departure date'
\echo '       (view over three pre-aggregated child tables)'
SELECT reservation_id, guest_name, hotel, check_out, amount_due, amount_paid, balance
FROM   v_reservation_folio
WHERE  status = 'checked_in'
AND    balance > 0
ORDER  BY check_out, balance DESC;

\echo '== Q7  Extras revenue by city and category, with subtotals'
\echo '       (GROUP BY ROLLUP, GROUPING for labels)'
SELECT CASE WHEN grouping(h.city) = 1 THEN 'ALL HOTELS' ELSE h.city END            AS city,
       CASE WHEN grouping(s.category) = 1 THEN '(subtotal)' ELSE s.category END    AS category,
       sum(sc.quantity)                                                              AS units,
       sum(sc.quantity * sc.unit_price)                                              AS revenue_eur
FROM   service_charge sc
JOIN   service s     ON s.service_id = sc.service_id
JOIN   reservation r ON r.reservation_id = sc.reservation_id
JOIN   hotel h       ON h.hotel_id = r.hotel_id
GROUP  BY ROLLUP (h.city, s.category)
ORDER  BY grouping(h.city), h.city, grouping(s.category), revenue_eur DESC;

\echo '== Q8  Berlin reporting lines'
\echo '       (recursive CTE over the self-referencing staff table)'
WITH RECURSIVE chain AS (
    SELECT staff_id, first_name || ' ' || last_name AS name, role, 0 AS depth,
           (first_name || ' ' || last_name)::text AS path
    FROM   staff
    WHERE  manager_id IS NULL AND hotel_id = 1
    UNION ALL
    SELECT s.staff_id, s.first_name || ' ' || s.last_name, s.role, c.depth + 1,
           c.path || ' > ' || s.first_name || ' ' || s.last_name
    FROM   staff s
    JOIN   chain c ON s.manager_id = c.staff_id
)
SELECT repeat('    ', depth) || name AS org_chart, role, depth
FROM   chain
ORDER  BY path;

\echo '== Q9  Guest satisfaction per hotel (hotels with at least 5 reviews)'
\echo '       (HAVING, FILTER, RANK over an aggregate)'
SELECT h.name                                                              AS hotel,
       count(*)                                                            AS reviews,
       round(avg(rv.rating), 2)                                            AS avg_rating,
       round(100.0 * count(*) FILTER (WHERE rv.rating = 5) / count(*), 1)  AS five_star_pct,
       rank() OVER (ORDER BY avg(rv.rating) DESC)                          AS rank
FROM   review rv
JOIN   reservation r ON r.reservation_id = rv.reservation_id
JOIN   hotel h       ON h.hotel_id = r.hotel_id
GROUP  BY h.hotel_id, h.name
HAVING count(*) >= 5
ORDER  BY rank;

\echo '== Q10 Guests who have stayed at more than one Fernhill hotel'
\echo '       (COUNT DISTINCT, ordered string_agg, HAVING)'
SELECT g.first_name || ' ' || g.last_name                      AS guest,
       count(DISTINCT r.hotel_id)                              AS hotels,
       string_agg(DISTINCT h.city, ', ' ORDER BY h.city)       AS cities,
       count(*)                                                AS completed_stays
FROM   guest g
JOIN   reservation r ON r.guest_id = g.guest_id
JOIN   hotel h       ON h.hotel_id = r.hotel_id
WHERE  r.status = 'checked_out'
GROUP  BY g.guest_id, g.first_name, g.last_name
HAVING count(DISTINCT r.hotel_id) >= 2
ORDER  BY hotels DESC, completed_stays DESC
LIMIT  10;

\echo '== Q11 Booking pace: reservations taken per month and change on the month before'
\echo '       (LAG window function)'
WITH m AS (
    SELECT date_trunc('month', booked_at)::date AS month, count(*) AS bookings
    FROM   reservation
    GROUP  BY 1
)
SELECT to_char(month, 'YYYY-MM')                       AS month,
       bookings,
       bookings - lag(bookings) OVER (ORDER BY month)  AS change_vs_prior
FROM   m
ORDER  BY month;
