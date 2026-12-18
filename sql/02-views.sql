-- =====================================================================
-- 02-views.sql : read models built on the normalised tables
-- =====================================================================

-- ---------------------------------------------------------------------
-- v_reservation_folio: one row per reservation with derived dates and
-- the running account. Each child table is aggregated in its own CTE
-- before joining, which avoids the fan-out trap (joining charges and
-- payments directly would multiply every payment by every charge).
-- For cancelled and no-show bookings the amount owed equals whatever
-- the hotel kept (deposit retained or fully refunded), so the balance
-- is always zero once the cancellation rules have run.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_reservation_folio AS
WITH rooms AS (
    SELECT reservation_id,
           min(lower(stay))  AS check_in,
           max(upper(stay))  AS check_out,
           count(*)          AS rooms_booked,
           sum(room_total)   AS room_total
    FROM   reservation_room
    GROUP  BY reservation_id
), charges AS (
    SELECT reservation_id, sum(quantity * unit_price) AS service_total
    FROM   service_charge
    GROUP  BY reservation_id
), paid AS (
    SELECT reservation_id, sum(amount) AS paid_total
    FROM   payment
    GROUP  BY reservation_id
)
SELECT r.reservation_id,
       r.hotel_id,
       h.name                                    AS hotel,
       r.guest_id,
       g.first_name || ' ' || g.last_name        AS guest_name,
       r.status,
       r.channel,
       rm.check_in,
       rm.check_out,
       rm.check_out - rm.check_in                AS nights,
       rm.rooms_booked,
       rm.room_total,
       coalesce(c.service_total, 0)              AS service_total,
       CASE WHEN r.status IN ('cancelled', 'no_show')
            THEN coalesce(p.paid_total, 0)
            ELSE rm.room_total + coalesce(c.service_total, 0)
       END                                       AS amount_due,
       coalesce(p.paid_total, 0)                 AS amount_paid,
       CASE WHEN r.status IN ('cancelled', 'no_show') THEN 0
            ELSE rm.room_total + coalesce(c.service_total, 0) - coalesce(p.paid_total, 0)
       END                                       AS balance
FROM   reservation r
JOIN   hotel h      ON h.hotel_id = r.hotel_id
JOIN   guest g      ON g.guest_id = r.guest_id
JOIN   rooms rm     ON rm.reservation_id = r.reservation_id
LEFT   JOIN charges c ON c.reservation_id = r.reservation_id
LEFT   JOIN paid p    ON p.reservation_id = r.reservation_id;

-- ---------------------------------------------------------------------
-- v_room_night: expands every active stay into one row per night.
-- Occupancy, average daily rate and RevPAR are all counts or sums over
-- room-nights, so the analytical queries share this one definition.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_room_night AS
SELECT rr.hotel_id,
       rr.room_id,
       rr.reservation_id,
       n.night::date                                         AS night,
       round(rr.room_total / (upper(rr.stay) - lower(rr.stay)), 2) AS night_revenue
FROM   reservation_room rr
JOIN   reservation r ON r.reservation_id = rr.reservation_id
CROSS  JOIN LATERAL generate_series(lower(rr.stay), upper(rr.stay) - 1, interval '1 day') AS n(night)
WHERE  rr.released_at IS NULL
AND    r.status IN ('confirmed', 'checked_in', 'checked_out');
