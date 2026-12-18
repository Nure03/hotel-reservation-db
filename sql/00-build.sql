-- =====================================================================
-- 00-build.sql : one command builds the whole database with sample data
--   createdb hotel_db
--   psql -d hotel_db -f sql/00-build.sql
-- \ir includes each file relative to this one, so it works from any
-- folder and on Windows, macOS or Linux.
-- =====================================================================
\set ON_ERROR_STOP on
\set QUIET on
\echo 'Building Fernhill Hotels database...'
\ir 01-schema.sql
\echo '  01 schema, constraints and indexes'
\ir 02-views.sql
\echo '  02 views'
\ir 03-functions-triggers.sql
\echo '  03 functions, procedure and triggers'
\ir 04-seed-data.sql
\echo '  04 sample data'
\set QUIET off
\pset footer off
SELECT (SELECT count(*) FROM hotel)            AS hotels,
       (SELECT count(*) FROM room)             AS rooms,
       (SELECT count(*) FROM guest)            AS guests,
       (SELECT count(*) FROM reservation)      AS reservations,
       (SELECT count(*) FROM reservation_room) AS room_bookings,
       (SELECT count(*) FROM payment)          AS payments,
       (SELECT count(*) FROM review)           AS reviews;
