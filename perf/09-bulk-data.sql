-- =====================================================================
-- 09-bulk-data.sql : synthetic volume for index benchmarks ONLY
-- Load into a separate database (hotel_perf) after 01 to 03. It creates
-- 30 hotels, 2,400 rooms, 100,000 guests and about 250,000 stays over
-- two years, so that index choices can be measured instead of assumed.
-- Stays are laid out in weekly slots per room (start offset 0 to 2 days,
-- 1 to 4 nights), which guarantees they never overlap, so the
-- exclusion constraint stays switched on during the load.
-- =====================================================================
\set ON_ERROR_STOP on
\timing on
SET client_min_messages = warning;

-- business-rule triggers are bypassed for the bulk load only
ALTER TABLE reservation    DISABLE TRIGGER USER;
ALTER TABLE service_charge DISABLE TRIGGER USER;

INSERT INTO hotel (name, city, address, star_rating, phone, email)
SELECT 'Fernhill Test ' || i, 'City ' || i, 'Test street ' || i, 3 + i % 3,
       '+49 30 555 ' || lpad(i::text, 4, '0'), 'hotel' || i || '@perf.example'
FROM   generate_series(1, 30) AS i;

INSERT INTO room_type (code, name, max_occupancy, bed_setup) VALUES
 ('STD', 'Standard Double', 2, 'One double bed'),
 ('TWN', 'Twin',            2, 'Two single beds'),
 ('DLX', 'Deluxe King',     3, 'King bed and sofa bed'),
 ('FAM', 'Family Room',     4, 'Double bed and two singles'),
 ('STE', 'Junior Suite',    3, 'King bed with separate lounge');

-- 80 rooms per hotel on 4 floors
INSERT INTO room (hotel_id, room_type_id, room_number, floor)
SELECT h.hotel_id,
       1 + (n % 5),
       ((1 + (n - 1) / 20) * 100 + 1 + (n - 1) % 20)::text,
       1 + (n - 1) / 20
FROM   hotel h CROSS JOIN generate_series(1, 80) AS n;

INSERT INTO room_rate (hotel_id, room_type_id, valid_during, nightly_rate)
SELECT h.hotel_id, rt.room_type_id, daterange('2025-01-01', '2028-01-01'),
       90 + 20 * rt.room_type_id + h.hotel_id
FROM   hotel h CROSS JOIN room_type rt;

INSERT INTO guest (first_name, last_name, email, nationality, created_at)
SELECT 'Guest', 'Number ' || i, 'guest' || i || '@perf.example', 'DE',
       timestamptz '2024-06-01' + (i % 500) * interval '1 day'
FROM   generate_series(1, 100000) AS i;

-- one candidate stay per room per week, 104 weeks from 6 January 2025
CREATE TEMP TABLE slot AS
SELECT row_number() OVER (ORDER BY r.room_id, w)                         AS id,
       r.room_id, r.hotel_id, r.room_type_id,
       date '2025-01-06' + 7 * w + (((r.room_id / 30) * 7 + w * 5) % 3) AS arrival,
       1 + ((r.room_id * 13 + w * 5) % 4)                                AS nights,
       1 + ((r.room_id * 7919 + w * 104729) % 100000)                    AS guest_id,
       (r.room_id * 31 + w * 17) % 100                                   AS dice
FROM   room r CROSS JOIN generate_series(0, 103) AS w;

INSERT INTO reservation (reservation_id, guest_id, hotel_id, channel, status, adults, booked_at)
OVERRIDING SYSTEM VALUE
SELECT id, guest_id, hotel_id,
       (ARRAY['website', 'ota', 'phone', 'walk_in'])[1 + dice % 4],
       CASE WHEN arrival >= date '2026-12-10' THEN 'confirmed'
            WHEN dice < 8 THEN 'cancelled'
            WHEN dice < 10 THEN 'no_show'
            ELSE 'checked_out' END,
       1 + dice % 2,
       arrival - (5 + dice) * interval '1 day'
FROM   slot;
SELECT setval(pg_get_serial_sequence('reservation', 'reservation_id'), (SELECT max(reservation_id) FROM reservation));

INSERT INTO reservation_room (reservation_id, room_id, hotel_id, stay, room_total, released_at)
SELECT s.id, s.room_id, s.hotel_id, daterange(s.arrival, s.arrival + s.nights),
       s.nights * (90 + 20 * s.room_type_id + s.hotel_id),
       CASE WHEN r.status IN ('cancelled', 'no_show') THEN s.arrival - interval '1 day' END
FROM   slot s JOIN reservation r ON r.reservation_id = s.id;

INSERT INTO payment (reservation_id, kind, method, amount, paid_at)
SELECT rr.reservation_id, 'deposit', 'card', round(rr.room_total * 0.2, 2), r.booked_at
FROM   reservation_room rr JOIN reservation r ON r.reservation_id = rr.reservation_id;

INSERT INTO payment (reservation_id, kind, method, amount, paid_at)
SELECT rr.reservation_id, 'balance', 'card', round(rr.room_total * 0.8, 2), upper(rr.stay)
FROM   reservation_room rr JOIN reservation r ON r.reservation_id = rr.reservation_id
WHERE  r.status = 'checked_out';

INSERT INTO service (name, category, unit_price) VALUES ('Breakfast buffet', 'food_beverage', 18.50);

INSERT INTO service_charge (reservation_id, service_id, quantity, unit_price, charged_at)
SELECT r.reservation_id, 1, 2, 18.50, lower(rr.stay) + interval '20 hours'
FROM   reservation r JOIN reservation_room rr ON rr.reservation_id = r.reservation_id
WHERE  r.status = 'checked_out' AND r.reservation_id % 5 < 3;

ALTER TABLE reservation    ENABLE TRIGGER USER;
ALTER TABLE service_charge ENABLE TRIGGER USER;
\timing off
VACUUM ANALYZE;

SELECT 'reservation' AS table_name, count(*) FROM reservation
UNION ALL SELECT 'reservation_room', count(*) FROM reservation_room
UNION ALL SELECT 'payment', count(*) FROM payment
UNION ALL SELECT 'service_charge', count(*) FROM service_charge
UNION ALL SELECT 'guest', count(*) FROM guest;
