-- =====================================================================
-- 05-crud-operations.sql : Create, Read, Update, Delete on live data
-- Run with psql. Everything happens inside one transaction that is
-- rolled back at the end, so the script can be run again and again
-- without changing the sample data used by the other scripts.
-- The sample data describes 10 December 2026, so dates are explicit.
-- =====================================================================
\set ON_ERROR_STOP on
\set QUIET on
\pset footer off
BEGIN;

-- ---------------------------------------------------------------- CREATE
\echo
\echo '== C1  Register a new guest (email kept in mixed case on purpose)'
INSERT INTO guest (first_name, last_name, email, phone, nationality)
VALUES ('Mina', 'Seo', 'Mina.Seo@mail.example', '+82 555 0199', 'KR')
RETURNING guest_id, first_name, last_name, email \gset new_
SELECT :new_guest_id AS guest_id, :'new_first_name' AS first_name, :'new_email' AS email;

\echo '== C2  Book a Deluxe King in Berlin, 12 to 15 March 2027, through book_room()'
SELECT * FROM book_room(:new_guest_id, 1, 'DLX', '2027-03-12', '2027-03-15', 2) \gset bk_
SELECT :bk_reservation_id AS reservation_id, :'bk_room_number' AS room_number, :bk_room_total AS room_total;

\echo '== C3  Take the 20 per cent deposit'
INSERT INTO payment (reservation_id, kind, method, amount)
SELECT reservation_id, 'deposit', 'card', round(room_total * 0.20, 2)
FROM   v_reservation_folio WHERE reservation_id = :bk_reservation_id
RETURNING payment_id, reservation_id, kind, amount;

-- ------------------------------------------------------------------ READ
\echo '== R1  The new booking as the front desk sees it (folio view)'
SELECT reservation_id, guest_name, check_in, nights, room_total, amount_paid, balance
FROM   v_reservation_folio WHERE reservation_id = :bk_reservation_id;

\echo '== R2  Guest history looked up by email typed in capitals (case-insensitive index)'
SELECT r.reservation_id, h.city, f.check_in, f.nights, r.status, f.amount_due
FROM   guest g
JOIN   reservation r          ON r.guest_id = g.guest_id
JOIN   hotel h                ON h.hotel_id = r.hotel_id
JOIN   v_reservation_folio f  ON f.reservation_id = r.reservation_id
WHERE  lower(g.email) = lower('OMAR.RAMAN@MAIL.EXAMPLE')
ORDER  BY f.check_in
LIMIT  8;

\echo '== R3  Arrivals list for Fernhill Berlin Mitte on 20 December 2026'
SELECT rm.room_number, rt.code AS type, g.first_name || ' ' || g.last_name AS guest,
       upper(rr.stay) - lower(rr.stay) AS nights, r.adults, r.children, r.special_requests
FROM   reservation_room rr
JOIN   reservation r ON r.reservation_id = rr.reservation_id
JOIN   guest g       ON g.guest_id = r.guest_id
JOIN   room rm       ON rm.room_id = rr.room_id
JOIN   room_type rt  ON rt.room_type_id = rm.room_type_id
WHERE  rr.hotel_id = 1
AND    lower(rr.stay) = DATE '2026-12-20'
AND    rr.released_at IS NULL
ORDER  BY rm.room_number;

-- ---------------------------------------------------------------- UPDATE
\echo '== U1  Guest changes phone number'
UPDATE guest SET phone = '+82 555 0777'
WHERE  guest_id = :new_guest_id
RETURNING guest_id, first_name, phone;

\echo '== U2  Check-out for reservation 240 (Munich). First attempt: balance still open'
\set ON_ERROR_STOP off
SAVEPOINT before_checkout;
CALL check_out(240);
ROLLBACK TO SAVEPOINT before_checkout;
\set ON_ERROR_STOP on

\echo '== U2  Settle the balance, then check out; the trigger writes the audit trail'
INSERT INTO payment (reservation_id, kind, method, amount)
SELECT reservation_id, 'balance', 'card', balance
FROM   v_reservation_folio WHERE reservation_id = 240
RETURNING payment_id, kind, amount;
CALL check_out(240);
SELECT old_status, new_status, to_char(changed_at, 'YYYY-MM-DD HH24:MI') AS changed_at
FROM   reservation_status_log WHERE reservation_id = 240 ORDER BY log_id;

\echo '== U3  Berlin raises summer 2027 prices by 5 per cent'
UPDATE room_rate rr
SET    nightly_rate = round(nightly_rate * 1.05, 0)
FROM   room_type t
WHERE  t.room_type_id = rr.room_type_id
AND    rr.hotel_id = 1
AND    rr.valid_during = daterange('2027-05-01', '2027-10-01')
RETURNING t.code, rr.valid_during, rr.nightly_rate AS new_rate;

\echo '== U3  Booking 220 keeps the price agreed when it was made; a new quote uses the new rate'
SELECT rr.reservation_id, rr.stay, rr.room_total AS agreed_total,
       fn_stay_price(rr.hotel_id, rm.room_type_id, rr.stay) AS price_today
FROM   reservation_room rr JOIN room rm ON rm.room_id = rr.room_id
WHERE  rr.reservation_id = 220;

-- ---------------------------------------------------------------- DELETE
\echo '== D1  A spa charge was posted to the wrong guest: remove it'
INSERT INTO service_charge (reservation_id, service_id, quantity)
VALUES (148, 3, 2)
RETURNING charge_id, reservation_id, quantity, unit_price \gset wrong_
DELETE FROM service_charge WHERE charge_id = :wrong_charge_id
RETURNING charge_id, reservation_id, service_id, quantity, unit_price;

\echo '== D2  Cancellations are soft deletes: 11 days ahead = refund, 4 days ahead = fee'
SELECT 72 AS reservation_id, cancel_reservation(72, '2026-12-10') AS refunded
UNION ALL
SELECT 197, cancel_reservation(197, '2026-12-10');

\echo '== D2  Rooms released by trigger, history kept'
SELECT reservation_id, room_id, stay, released_at IS NOT NULL AS released
FROM   reservation_room WHERE reservation_id IN (72, 197);

\echo '== D3  Erase a guest with no stays (GDPR request); a guest with history is protected'
INSERT INTO guest (first_name, last_name, email) VALUES ('Test', 'Person', 'test.person@mail.example');
DELETE FROM guest WHERE email = 'test.person@mail.example' RETURNING guest_id, email;
DO $$
BEGIN
    DELETE FROM guest WHERE guest_id = 2;
EXCEPTION WHEN foreign_key_violation THEN
    RAISE NOTICE 'Guest 2 not deleted: %', SQLERRM;
END $$;

ROLLBACK;
\echo
\echo 'All CRUD steps rolled back; sample data unchanged.'
