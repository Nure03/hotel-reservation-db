#!/usr/bin/env bash
# =====================================================================
# concurrency-test.sh : two front-desk sessions booking at the same time
#
#   Part A  naive "check, then insert" with no constraint: both sessions
#           see the room as free and both write. Result: double booking.
#   Part B  the real design, last free Junior Suite in Berlin: session B
#           waits for A's lock, then the exclusion constraint refuses it.
#   Part C  two free Standard rooms: B loses the first room to A, catches
#           the exclusion_violation inside fn_assign_room and takes the
#           next room instead. Nobody gets an error.
#
# Usage:  bash tests/concurrency-test.sh [database]   (default hotel_db)
# Connection settings come from the usual PGHOST / PGUSER / PGPORT.
# The script removes every row it creates, so the sample data is unchanged.
# =====================================================================
set -u
DB="${1:-hotel_db}"
PSQL=(psql -X -q -d "$DB" -v ON_ERROR_STOP=0 -v VERBOSITY=terse --pset=footer=off)
STAY_IN="2027-02-01"
STAY_OUT="2027-02-04"
MARK="2026-12-10 08:59:59+01"     # booked_at value used only by this test, for clean-up

stamp() { date +%H:%M:%S; }

echo "== Part A: naive check-then-insert, no constraint"
"${PSQL[@]}" -c "SET client_min_messages = warning; DROP TABLE IF EXISTS naive_booking;
                 CREATE TABLE naive_booking (id serial PRIMARY KEY, room text, stay daterange, session text);"

naive_session() {
    "${PSQL[@]}" -v who="$1" <<SQL
BEGIN;
SELECT count(*) = 0 AS looks_free FROM naive_booking
WHERE room = '302' AND stay && daterange('$STAY_IN', '$STAY_OUT') \gset
\echo '   session' :who 'checked availability, room looks free:' :looks_free
SELECT pg_sleep(1.5) \gset
-- (the pause above is the gap an application leaves between reading and writing)
INSERT INTO naive_booking (room, stay, session) VALUES ('302', daterange('$STAY_IN', '$STAY_OUT'), :'who');
COMMIT;
SQL
}
naive_session A & sleep 0.3; naive_session B & wait
"${PSQL[@]}" -c "SELECT session, room, stay FROM naive_booking ORDER BY id;"
echo "   -> two rows for the same room and nights: the race condition is real"
"${PSQL[@]}" -c "DROP TABLE naive_booking;"

echo
echo "== Part B: book_room() for the last free Junior Suite in Berlin, two sessions"
"${PSQL[@]}" -c "SELECT count(*) AS free_suites FROM room r
                 WHERE r.hotel_id = 1 AND r.room_type_id = (SELECT room_type_id FROM room_type WHERE code = 'STE')
                 AND r.status = 'in_service'
                 AND NOT EXISTS (SELECT 1 FROM reservation_room x WHERE x.room_id = r.room_id
                                 AND x.released_at IS NULL AND x.stay && daterange('$STAY_IN', '$STAY_OUT'));"
(
  "${PSQL[@]}" <<SQL
BEGIN;
SELECT 'A' AS session, * FROM book_room(5, 1, 'STE', '$STAY_IN', '$STAY_OUT', 2, 0, 'website', NULL, '$MARK');
SELECT pg_sleep(2) \gset
-- (A holds its uncommitted row while B arrives)
COMMIT;
SQL
  echo "   session A committed at $(stamp)"
) &
sleep 0.5
(
  echo "   session B starts at $(stamp) and has to wait for A"
  "${PSQL[@]}" -c "SELECT 'B' AS session, * FROM book_room(6, 1, 'STE', '$STAY_IN', '$STAY_OUT', 2, 0, 'website', NULL, '$MARK');" 2>&1 | sed 's/^/   /'
  echo "   session B finished at $(stamp)"
) &
wait

echo
echo "== Part C: two free Standard rooms, two sessions at once"
(
  "${PSQL[@]}" <<SQL
BEGIN;
SELECT 'A' AS session, * FROM book_room(7, 1, 'STD', '$STAY_IN', '$STAY_OUT', 2, 0, 'website', NULL, '$MARK');
SELECT pg_sleep(2) \gset
COMMIT;
SQL
) &
sleep 0.5
"${PSQL[@]}" -c "SELECT 'B' AS session, * FROM book_room(8, 1, 'STD', '$STAY_IN', '$STAY_OUT', 2, 0, 'website', NULL, '$MARK');" 2>&1 &
wait
echo "   -> B tried A's room first, lost it, and was moved to the next free room"

echo
echo "== Clean-up"
"${PSQL[@]}" -c "DELETE FROM reservation WHERE booked_at = timestamptz '$MARK' RETURNING reservation_id;"
