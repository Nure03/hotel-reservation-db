# Fernhill Hotels: relational reservation database

A PostgreSQL 16 database for a fictional group of three city hotels (Berlin, Hamburg, Munich, 25 rooms). It covers the whole booking life cycle: quoting and booking rooms, assigning them, deposits, extras, check-in, check-out, cancellation under a refund policy, reviews and management reporting.

The central design goal is that the database itself enforces the business rules. A room cannot be double booked even when two sessions book at the same moment, prices are calculated night by night from seasonal rates and frozen at booking, and illegal status changes, negative deposits or reviews before check-out are all refused by constraints or triggers.

- Report: `[add the link or file name of the PDF report]`
- Video demonstration: `[add the YouTube or OneDrive link]`

![Entity relationship diagram](docs/erd.png)

## Quick start

You need PostgreSQL 16 or later with the `psql` client. Nothing else is required to build and run the database.

```bash
createdb hotel_db
psql -d hotel_db -f sql/00-build.sql
```

`00-build.sql` runs scripts 01 to 04 in order and prints a row count summary:

```
 hotels | rooms | guests | reservations | room_bookings | payments | reviews
--------+-------+--------+--------------+---------------+----------+---------
      3 |    25 |     90 |          347 |           361 |      474 |      84
```

On Windows, run the same two commands from the SQL Shell (psql) or a terminal where `psql` is on the PATH. If your server needs a user name, add `-U postgres` to each command. The schema script sets the database time zone to Europe/Berlin and enables the `btree_gist` extension, which ships with PostgreSQL.

To rebuild from scratch at any time, run `00-build.sql` again (it drops and recreates every table), or drop and recreate the database.

## Running the demonstrations

Each script prints labelled sections. Scripts 05, 07 and 08 roll back their changes at the end, so they can be run as often as you like without altering the sample data.

```bash
psql -d hotel_db -f sql/05-crud-operations.sql     # create, read, update, delete with business rules
psql -d hotel_db -f sql/06-analytical-queries.sql  # 11 reporting queries (read only)
psql -d hotel_db -f sql/07-integrity-tests.sql     # 20 automated rule tests, expects 20 passed
psql -d hotel_db -f sql/08-transactions.sql        # atomic group booking and savepoints
bash tests/concurrency-test.sh hotel_db            # two sessions booking at the same moment
```

The concurrency test needs a bash shell (Linux, macOS, or Git Bash on Windows).

Benchmarks run in a separate database so the sample data stays small:

```bash
createdb hotel_perf
psql -d hotel_perf -f perf/00-build-perf.sql       # about 250,000 stays, then the index measurements
```

The output of every script, as run for the report, is saved in `outputs/`.

## Repository layout

| Path | Content |
|---|---|
| `sql/00-build.sql` | one-command build (runs 01 to 04) |
| `sql/01-schema.sql` | 13 tables, primary and foreign keys, CHECK, UNIQUE and exclusion constraints, secondary indexes |
| `sql/02-views.sql` | `v_reservation_folio` (account per booking) and `v_room_night` (one row per sold night) |
| `sql/03-functions-triggers.sql` | `book_room`, `add_room`, `fn_assign_room`, `fn_stay_price`, `cancel_reservation`, the `check_out` procedure and four triggers |
| `sql/04-seed-data.sql` | sample data as at 10 December 2026 |
| `sql/05` to `sql/08` | demonstration scripts listed above |
| `perf/` | bulk data generator and index benchmarks |
| `tests/concurrency-test.sh` | naive check-then-insert against the real design, two live sessions |
| `tools/generate-seed.py` | produces `04-seed-data.sql` by replaying bookings through `book_room()` |
| `tools/make-erd.py` | draws `docs/erd.png` and `docs/erd.svg` with Graphviz |
| `docs/` | ER diagram and the screenshots used in the report |
| `outputs/` | captured output of every script |

## Data model in brief

| Table | Purpose | Key rules |
|---|---|---|
| `hotel` | the three properties | unique name and email, star rating 1 to 5 |
| `room_type` | shared catalogue (STD, TWN, DLX, FAM, STE) | capacity 1 to 8 |
| `room` | physical rooms | room number unique within a hotel, status in service / maintenance / retired |
| `room_rate` | nightly price per hotel, room type and season | no two prices for the same night (exclusion constraint) |
| `guest` | people who book | email unique regardless of letter case, format checked |
| `staff` | employees with a line manager | self-referencing foreign key |
| `reservation` | booking header | status state machine, staff must belong to the same hotel |
| `reservation_room` | which rooms a booking holds and for which nights | no overlapping active stays per room, room and booking must be in the same hotel |
| `service`, `service_charge` | extras and what was billed | price copied at the time of sale |
| `payment` | deposits, balances, refunds | refunds are the only negative amounts; payments cannot be deleted with their booking |
| `review` | one optional review per stay | rating 1 to 5, only after check-out |
| `reservation_status_log` | audit trail | written by trigger |

### Why a range type and an exclusion constraint?

Checking availability in application code and then inserting is not safe: two sessions can both see a room as free before either one writes. Instead every stay is a half-open `daterange` and the table carries

```sql
CONSTRAINT rr_no_double_booking
    EXCLUDE USING gist (room_id WITH =, stay WITH &&) WHERE (released_at IS NULL)
```

so the database refuses the second of two overlapping stays whatever client sends it. A guest leaving on the morning another arrives is not a conflict, because the range does not include its end date. When a booking is cancelled, a trigger sets `released_at`, which takes the stay out of the constraint while keeping it as history. `tests/concurrency-test.sh` shows the naive approach producing a double booking and this design preventing it.

### Business rules held in the database

- `book_room(guest, hotel, room_type, check_in, check_out, adults, children, channel, staff, booked_at)` validates the dates and capacity, prices the stay night by night, creates the reservation and assigns a room in one call.
- `fn_assign_room` tries free rooms in order and, if a concurrent session takes one, catches the exclusion violation and moves to the next.
- `cancel_reservation(id, as_of)` refunds the deposit when arrival is 7 or more days away and keeps it as a fee otherwise.
- `CALL check_out(id)` refuses while money is still owed.
- Triggers enforce the status flow (confirmed to checked_in, cancelled or no_show; checked_in to checked_out), log every change, release rooms on cancellation, allow reviews only after check-out and block extras on closed bookings.

## Indexes and measured effect

PostgreSQL does not index foreign keys automatically, so each secondary index was added for a named query and measured on 249,600 stays (median of 9 runs):

| Query | Without index | With index | Effect |
|---|---|---|---|
| Guest history by email | 24.1 ms | 0.03 ms | 862x faster |
| Folio totals for one booking | 28.0 ms | 0.02 ms | 1,557x faster |
| Arrivals list for one hotel and day | 15.6 ms | 0.02 ms | 652x faster |
| Availability search (GiST) | 24.7 ms | 0.36 ms | 69x faster |
| Insert 50,000 payments | 94.0 ms | 127.2 ms | 35% slower |

Absolute times depend on the machine; the change from sequential scans to index scans does not.

## Sample data

There is no external dataset. The sample data is fictional (names, `.example` email domains, invented addresses) and was generated by `tools/generate-seed.py`, which replays every booking through the real `book_room()` function in a scratch database and writes out only statements that succeeded, with the amounts the database calculated. The result is plain SQL that loads in psql, pgAdmin or DBeaver. Regenerating it needs Python 3 with `psycopg2-binary`; using the database does not.

## Known limitations and next steps

- Some rules (room maintenance status, room capacity) are enforced in `book_room()` rather than by constraints, so a user with direct INSERT rights could bypass them. Production use would revoke table privileges and grant EXECUTE on the booking functions only.
- Maintenance has no date history, so occupancy reports treat rooms under maintenance as available. A `room_out_of_order` table with date ranges would fix this.
- Row-level security per hotel and yearly partitioning of `reservation_room` would follow as volumes grow.
