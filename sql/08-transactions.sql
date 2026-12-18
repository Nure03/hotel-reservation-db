-- =====================================================================
-- 08-transactions.sql : atomicity and savepoints
-- TX1 shows that a multi-step booking is all or nothing.
-- TX2 shows a savepoint recovering from one bad line without losing
--     the rest of the work.
-- Concurrency (two sessions at once) is in tests/concurrency-test.sh.
-- =====================================================================
\set QUIET on
\pset footer off
\set ON_ERROR_STOP off

\echo
\echo '== TX1  A family asks for a Family Room plus a Junior Suite in Munich.'
\echo '        Munich has no suites, so the second step fails and the whole booking must vanish.'
SELECT count(*) AS bookings_for_guest_30_before FROM reservation WHERE guest_id = 30;

BEGIN;
SELECT * FROM book_room(30, 3, 'FAM', '2027-01-22', '2027-01-25', 2, 2) \gset tx1_
\echo '   step 1 done inside the transaction: reservation' :tx1_reservation_id 'room' :tx1_room_number
SELECT * FROM add_room(:tx1_reservation_id, 'STE');
\echo '   step 2 failed, so the transaction is aborted; ROLLBACK undoes step 1 as well'
ROLLBACK;

SELECT count(*) AS bookings_for_guest_30_after FROM reservation WHERE guest_id = 30;

\echo
\echo '== TX2  Posting a guest''s extras at check-out. One line is mistyped (quantity 99).'
BEGIN;
SELECT reservation_id, guest_name, service_total AS extras_before
FROM   v_reservation_folio WHERE reservation_id = 148;

INSERT INTO service_charge (reservation_id, service_id, quantity) VALUES (148, 1, 2);  -- breakfast x2
SAVEPOINT after_breakfast;
INSERT INTO service_charge (reservation_id, service_id, quantity) VALUES (148, 6, 99); -- typo: fails CHECK
ROLLBACK TO SAVEPOINT after_breakfast;
\echo '   rolled back to the savepoint: the breakfast line survives, the bad line is gone'
INSERT INTO service_charge (reservation_id, service_id, quantity) VALUES (148, 6, 1);  -- corrected
SELECT reservation_id, guest_name, service_total AS extras_after
FROM   v_reservation_folio WHERE reservation_id = 148;
\echo '   (a real front desk would COMMIT here; the demo rolls back to keep the sample data unchanged)'
ROLLBACK;
