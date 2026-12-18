-- =====================================================================
-- 07-integrity-tests.sql : does the database defend its own rules?
-- Each test tries one thing the design forbids (or, for T02, one thing
-- it must allow) and records what happened. A test passes only when
-- the database raises the expected class of error. Everything runs in
-- one transaction that is rolled back, so the data is not changed.
-- =====================================================================
\set ON_ERROR_STOP on
\set QUIET on
\pset footer off
BEGIN;

CREATE TEMP TABLE test_result (
    test     char(3) PRIMARY KEY,
    rule     text,
    outcome  text,
    sqlstate char(5),
    raised_by text
) ON COMMIT DROP;

-- helper: record a refusal, naming the constraint where there is one
CREATE FUNCTION pg_temp.refused(p_test text, p_rule text, p_state text, p_con text, p_msg text)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO test_result VALUES (p_test, p_rule, 'PASS', p_state,
        CASE WHEN coalesce(p_con, '') <> '' THEN p_con ELSE left(p_msg, 58) END);
$$;
CREATE FUNCTION pg_temp.accepted(p_test text, p_rule text, p_expected_ok boolean)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO test_result VALUES (p_test, p_rule,
        CASE WHEN p_expected_ok THEN 'PASS' ELSE 'FAIL' END, '00000',
        CASE WHEN p_expected_ok THEN 'accepted, as it should be' ELSE 'ACCEPTED: rule not enforced' END);
$$;

-- T01 two active stays in one room on overlapping nights
DO $$
DECLARE v record; v_id int; st text; con text; msg text;
BEGIN
    SELECT room_id, hotel_id, stay INTO v FROM reservation_room
    WHERE released_at IS NULL AND lower(stay) > date '2026-12-10' ORDER BY lower(stay) LIMIT 1;
    INSERT INTO reservation (guest_id, hotel_id, channel, adults)
    VALUES (1, v.hotel_id, 'website', 1) RETURNING reservation_id INTO v_id;
    INSERT INTO reservation_room (reservation_id, room_id, hotel_id, stay, room_total)
    VALUES (v_id, v.room_id, v.hotel_id, daterange(lower(v.stay), lower(v.stay) + 1), 100);
    PERFORM pg_temp.accepted('T01', 'Same room, overlapping nights', false);
EXCEPTION WHEN exclusion_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T01', 'Same room, overlapping nights', st, con, msg);
END $$;

-- T02 back-to-back stays: one guest leaves the morning the next arrives
DO $$
DECLARE v record; v_id int;
BEGIN
    SELECT rr.room_id, rr.hotel_id, rr.stay INTO v FROM reservation_room rr
    WHERE rr.released_at IS NULL AND lower(rr.stay) > date '2026-12-10'
    AND NOT EXISTS (SELECT 1 FROM reservation_room x WHERE x.room_id = rr.room_id
                    AND x.released_at IS NULL AND x.stay && daterange(upper(rr.stay), upper(rr.stay) + 1))
    ORDER BY lower(rr.stay) LIMIT 1;
    INSERT INTO reservation (guest_id, hotel_id, channel, adults)
    VALUES (1, v.hotel_id, 'website', 1) RETURNING reservation_id INTO v_id;
    INSERT INTO reservation_room (reservation_id, room_id, hotel_id, stay, room_total)
    VALUES (v_id, v.room_id, v.hotel_id, daterange(upper(v.stay), upper(v.stay) + 1), 100);
    PERFORM pg_temp.accepted('T02', 'Same room, back-to-back stays', true);
END $$;

-- T03 check-out date before check-in date
DO $$
DECLARE st text; con text; msg text;
BEGIN
    PERFORM book_room(1, 1, 'STD', '2027-02-10', '2027-02-08', 1);
    PERFORM pg_temp.accepted('T03', 'Check-out before check-in', false);
EXCEPTION WHEN invalid_parameter_value THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T03', 'Check-out before check-in', st, con, 'function book_room (dates)');
END $$;

-- T04 more guests than the room type sleeps
DO $$
DECLARE st text; con text; msg text;
BEGIN
    PERFORM book_room(1, 1, 'STD', '2027-02-08', '2027-02-10', 3);
    PERFORM pg_temp.accepted('T04', '3 adults in a 2-person room', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T04', '3 adults in a 2-person room', st, con, 'function book_room (capacity)');
END $$;

-- T05 a Munich room attached to a Berlin reservation
DO $$
DECLARE v_id int; v_room int; st text; con text; msg text;
BEGIN
    SELECT reservation_id INTO v_id FROM reservation WHERE hotel_id = 1 LIMIT 1;
    SELECT room_id INTO v_room FROM room WHERE hotel_id = 3 LIMIT 1;
    INSERT INTO reservation_room (reservation_id, room_id, hotel_id, stay, room_total)
    VALUES (v_id, v_room, 1, daterange('2027-09-01', '2027-09-02'), 100);
    PERFORM pg_temp.accepted('T05', 'Room from another hotel', false);
EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T05', 'Room from another hotel', st, con, msg);
END $$;

-- T06 a Hamburg receptionist recorded as taking a Berlin booking
DO $$
DECLARE v_staff int; st text; con text; msg text;
BEGIN
    SELECT staff_id INTO v_staff FROM staff WHERE hotel_id = 2 AND role = 'receptionist' LIMIT 1;
    INSERT INTO reservation (guest_id, hotel_id, booked_by_staff, channel, adults)
    VALUES (1, 1, v_staff, 'phone', 1);
    PERFORM pg_temp.accepted('T06', 'Staff booking for another hotel', false);
EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T06', 'Staff booking for another hotel', st, con, msg);
END $$;

-- T07 a deposit typed as a negative number
DO $$
DECLARE st text; con text; msg text;
BEGIN
    INSERT INTO payment (reservation_id, kind, method, amount) VALUES (1, 'deposit', 'card', -50);
    PERFORM pg_temp.accepted('T07', 'Negative deposit', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T07', 'Negative deposit', st, con, msg);
END $$;

-- T08 a rating outside 1 to 5
DO $$
DECLARE v_id int; st text; con text; msg text;
BEGIN
    SELECT reservation_id INTO v_id FROM reservation r WHERE status = 'checked_out'
    AND NOT EXISTS (SELECT 1 FROM review v WHERE v.reservation_id = r.reservation_id) LIMIT 1;
    INSERT INTO review (reservation_id, rating) VALUES (v_id, 6);
    PERFORM pg_temp.accepted('T08', 'Rating of 6 stars', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T08', 'Rating of 6 stars', st, con, msg);
END $$;

-- T09 the same email registered twice, differing only in case
DO $$
DECLARE st text; con text; msg text;
BEGIN
    INSERT INTO guest (first_name, last_name, email)
    SELECT 'Copy', 'Guest', upper(email) FROM guest WHERE guest_id = 1;
    PERFORM pg_temp.accepted('T09', 'Duplicate email, different case', false);
EXCEPTION WHEN unique_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T09', 'Duplicate email, different case', st, con, msg);
END $$;

-- T10 deleting a guest who has booking history
DO $$
DECLARE st text; con text; msg text;
BEGIN
    DELETE FROM guest WHERE guest_id = 1;
    PERFORM pg_temp.accepted('T10', 'Delete guest with bookings', false);
EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T10', 'Delete guest with bookings', st, con, msg);
END $$;

-- T11 moving a finished stay back to confirmed
DO $$
DECLARE st text; con text; msg text;
BEGIN
    UPDATE reservation SET status = 'confirmed'
    WHERE reservation_id = (SELECT min(reservation_id) FROM reservation WHERE status = 'checked_out');
    PERFORM pg_temp.accepted('T11', 'checked_out back to confirmed', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T11', 'checked_out back to confirmed', st, con, 'trigger reservation_status_guard');
END $$;

-- T12 reviewing a stay that has not happened yet
DO $$
DECLARE st text; con text; msg text;
BEGIN
    INSERT INTO review (reservation_id, rating)
    SELECT min(reservation_id), 5 FROM reservation WHERE status = 'confirmed';
    PERFORM pg_temp.accepted('T12', 'Review before check-out', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T12', 'Review before check-out', st, con, 'trigger review_guard');
END $$;

-- T13 two prices for the same nights
DO $$
DECLARE st text; con text; msg text;
BEGIN
    INSERT INTO room_rate (hotel_id, room_type_id, valid_during, nightly_rate)
    VALUES (1, 1, daterange('2026-12-01', '2026-12-31'), 99);
    PERFORM pg_temp.accepted('T13', 'Overlapping rate periods', false);
EXCEPTION WHEN exclusion_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T13', 'Overlapping rate periods', st, con, msg);
END $$;

-- T14 billing breakfast to a cancelled booking
DO $$
DECLARE st text; con text; msg text;
BEGIN
    INSERT INTO service_charge (reservation_id, service_id, quantity)
    SELECT min(reservation_id), 1, 2 FROM reservation WHERE status = 'cancelled';
    PERFORM pg_temp.accepted('T14', 'Extra on a cancelled booking', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T14', 'Extra on a cancelled booking', st, con, 'trigger service_charge_guard');
END $$;

-- T15 billing a discontinued service
DO $$
DECLARE st text; con text; msg text;
BEGIN
    INSERT INTO service_charge (reservation_id, service_id, quantity)
    SELECT min(reservation_id), (SELECT service_id FROM service WHERE NOT is_active LIMIT 1), 1
    FROM reservation WHERE status = 'checked_in';
    PERFORM pg_temp.accepted('T15', 'Discontinued service', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T15', 'Discontinued service', st, con, 'trigger service_charge_guard');
END $$;

-- T16 checking out while money is still owed
DO $$
DECLARE v_id int; st text; con text; msg text;
BEGIN
    SELECT min(reservation_id) INTO v_id FROM v_reservation_folio
    WHERE status = 'checked_in' AND balance > 0;
    CALL check_out(v_id);
    PERFORM pg_temp.accepted('T16', 'Check-out with balance owed', false);
EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T16', 'Check-out with balance owed', st, con, 'procedure check_out');
END $$;

-- T17 the only other suite is under maintenance, so the request fails
DO $$
DECLARE v daterange; st text; con text; msg text;
BEGIN
    SELECT rr.stay INTO v FROM reservation_room rr JOIN room r ON r.room_id = rr.room_id
    WHERE r.hotel_id = 1 AND r.room_number = '302' AND rr.released_at IS NULL
    AND lower(rr.stay) > date '2026-12-10' ORDER BY lower(rr.stay) LIMIT 1;
    PERFORM book_room(1, 1, 'STE', lower(v), upper(v), 2);
    PERFORM pg_temp.accepted('T17', 'Room under maintenance', false);
EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T17', 'Room under maintenance', st, con, 'function fn_assign_room');
END $$;

-- T18 a 45-night stay (limit is 30)
DO $$
DECLARE v_id int; v_room int; st text; con text; msg text;
BEGIN
    SELECT reservation_id INTO v_id FROM reservation WHERE hotel_id = 1 LIMIT 1;
    SELECT room_id INTO v_room FROM room WHERE hotel_id = 1 AND room_number = '303';
    INSERT INTO reservation_room (reservation_id, room_id, hotel_id, stay, room_total)
    VALUES (v_id, v_room, 1, daterange('2028-01-01', '2028-02-15'), 100);
    PERFORM pg_temp.accepted('T18', 'Stay longer than 30 nights', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T18', 'Stay longer than 30 nights', st, con, msg);
END $$;

-- T19 an email address without a domain
DO $$
DECLARE st text; con text; msg text;
BEGIN
    INSERT INTO guest (first_name, last_name, email) VALUES ('No', 'Domain', 'no.domain@');
    PERFORM pg_temp.accepted('T19', 'Malformed email address', false);
EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T19', 'Malformed email address', st, con, msg);
END $$;

-- T20 deleting a booking that has payments against it
DO $$
DECLARE st text; con text; msg text;
BEGIN
    DELETE FROM reservation WHERE reservation_id = (SELECT min(reservation_id) FROM payment);
    PERFORM pg_temp.accepted('T20', 'Delete booking with payments', false);
EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, con = CONSTRAINT_NAME, msg = MESSAGE_TEXT;
    PERFORM pg_temp.refused('T20', 'Delete booking with payments', st, con, msg);
END $$;

\echo
\echo '== Integrity test results'
SELECT * FROM test_result ORDER BY test;
SELECT count(*) FILTER (WHERE outcome = 'PASS') AS passed,
       count(*) FILTER (WHERE outcome = 'FAIL') AS failed
FROM   test_result;

ROLLBACK;
