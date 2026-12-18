-- =====================================================================
-- Fernhill Hotels: relational reservation database
-- 01-schema.sql : tables, keys, constraints and secondary indexes
-- Target DBMS   : PostgreSQL 16 (uses range types and btree_gist)
-- Re-runnable   : drops and recreates every object it owns
-- =====================================================================

SET client_min_messages = warning;

-- All hotels are in Germany. timestamptz values are stored in UTC and
-- shown in Berlin time for every future session on this database.
DO $$ BEGIN
    EXECUTE format('ALTER DATABASE %I SET timezone = %L', current_database(), 'Europe/Berlin');
END $$;
SET timezone = 'Europe/Berlin';

DROP TABLE IF EXISTS reservation_status_log, review, payment, service_charge,
                     service, reservation_room, reservation, staff, guest,
                     room_rate, room, room_type, hotel CASCADE;

-- btree_gist lets a GiST index combine plain equality (room_id =)
-- with range overlap (stay &&). The double-booking rule depends on it.
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ---------------------------------------------------------------------
-- HOTEL: one row per property in the group
-- ---------------------------------------------------------------------
CREATE TABLE hotel (
    hotel_id     integer      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name         varchar(100) NOT NULL UNIQUE,
    city         varchar(60)  NOT NULL,
    address      varchar(200) NOT NULL,
    star_rating  smallint     NOT NULL CHECK (star_rating BETWEEN 1 AND 5),
    phone        varchar(20)  NOT NULL,
    email        varchar(120) NOT NULL UNIQUE
);

-- ---------------------------------------------------------------------
-- ROOM_TYPE: shared catalogue of room categories
-- ---------------------------------------------------------------------
CREATE TABLE room_type (
    room_type_id   smallint    GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code           varchar(5)  NOT NULL UNIQUE CHECK (code = upper(code)),
    name           varchar(50) NOT NULL UNIQUE,
    max_occupancy  smallint    NOT NULL CHECK (max_occupancy BETWEEN 1 AND 8),
    bed_setup      varchar(50) NOT NULL
);

-- ---------------------------------------------------------------------
-- ROOM: a physical room in one hotel
-- UNIQUE (room_id, hotel_id) is redundant as a key but gives child
-- tables a composite target, so a booking can never pair a room with
-- the wrong hotel (see reservation_room).
-- ---------------------------------------------------------------------
CREATE TABLE room (
    room_id       integer     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    hotel_id      integer     NOT NULL REFERENCES hotel (hotel_id) ON DELETE RESTRICT,
    room_type_id  smallint    NOT NULL REFERENCES room_type (room_type_id) ON DELETE RESTRICT,
    room_number   varchar(6)  NOT NULL,
    floor         smallint    NOT NULL CHECK (floor BETWEEN -1 AND 60),
    status        varchar(12) NOT NULL DEFAULT 'in_service'
                  CHECK (status IN ('in_service', 'maintenance', 'retired')),
    CONSTRAINT room_number_per_hotel_uk UNIQUE (hotel_id, room_number),
    CONSTRAINT room_hotel_uk            UNIQUE (room_id, hotel_id)
);

-- ---------------------------------------------------------------------
-- ROOM_RATE: nightly price for a room type in a hotel over a period.
-- valid_during is a half-open date range [from, to). The exclusion
-- constraint stops two prices applying to the same night.
-- ---------------------------------------------------------------------
CREATE TABLE room_rate (
    rate_id       integer      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    hotel_id      integer      NOT NULL REFERENCES hotel (hotel_id) ON DELETE CASCADE,
    room_type_id  smallint     NOT NULL REFERENCES room_type (room_type_id) ON DELETE RESTRICT,
    valid_during  daterange    NOT NULL
                  CHECK (NOT isempty(valid_during) AND NOT lower_inf(valid_during)
                         AND NOT upper_inf(valid_during)),
    nightly_rate  numeric(8,2) NOT NULL CHECK (nightly_rate > 0),
    CONSTRAINT room_rate_no_overlap
        EXCLUDE USING gist (hotel_id WITH =, room_type_id WITH =, valid_during WITH &&)
);

-- ---------------------------------------------------------------------
-- GUEST: only the personal data a booking needs (GDPR minimisation)
-- Uniqueness of email is case-insensitive through an expression index.
-- ---------------------------------------------------------------------
CREATE TABLE guest (
    guest_id     integer      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    first_name   varchar(50)  NOT NULL,
    last_name    varchar(50)  NOT NULL,
    email        varchar(120) NOT NULL
                 CHECK (email ~* '^[^@[:space:]]+@[^@[:space:]]+\.[a-z]{2,}$'),
    phone        varchar(20),
    nationality  char(2)      CHECK (nationality ~ '^[A-Z]{2}$'),
    created_at   timestamptz  NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX guest_email_ci_uk ON guest (lower(email));

-- ---------------------------------------------------------------------
-- STAFF: employees, with a self-referencing reporting line
-- ---------------------------------------------------------------------
CREATE TABLE staff (
    staff_id    integer      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    hotel_id    integer      NOT NULL REFERENCES hotel (hotel_id) ON DELETE RESTRICT,
    manager_id  integer      REFERENCES staff (staff_id) ON DELETE SET NULL,
    first_name  varchar(50)  NOT NULL,
    last_name   varchar(50)  NOT NULL,
    role        varchar(20)  NOT NULL
                CHECK (role IN ('general_manager', 'front_office_mgr', 'receptionist',
                                'revenue_manager', 'housekeeping_lead', 'housekeeper')),
    email       varchar(120) NOT NULL UNIQUE,
    hired_on    date         NOT NULL,
    CONSTRAINT staff_not_own_manager CHECK (manager_id <> staff_id),
    CONSTRAINT staff_hotel_uk        UNIQUE (staff_id, hotel_id)
);

-- ---------------------------------------------------------------------
-- RESERVATION: the booking header (who, where, how, current state).
-- Dates live on reservation_room because each booked room carries
-- its own stay; the folio view derives check-in and check-out.
-- The composite FK on (booked_by_staff, hotel_id) means a member of
-- staff can only take bookings for the hotel they work in.
-- ---------------------------------------------------------------------
CREATE TABLE reservation (
    reservation_id   integer     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    guest_id         integer     NOT NULL REFERENCES guest (guest_id) ON DELETE RESTRICT,
    hotel_id         integer     NOT NULL REFERENCES hotel (hotel_id) ON DELETE RESTRICT,
    booked_by_staff  integer,
    channel          varchar(8)  NOT NULL
                     CHECK (channel IN ('website', 'phone', 'walk_in', 'ota')),
    status           varchar(11) NOT NULL DEFAULT 'confirmed'
                     CHECK (status IN ('confirmed', 'checked_in', 'checked_out',
                                       'cancelled', 'no_show')),
    adults           smallint    NOT NULL CHECK (adults BETWEEN 1 AND 10),
    children         smallint    NOT NULL DEFAULT 0 CHECK (children BETWEEN 0 AND 10),
    booked_at        timestamptz NOT NULL DEFAULT now(),
    special_requests varchar(500),
    CONSTRAINT reservation_hotel_uk UNIQUE (reservation_id, hotel_id),
    CONSTRAINT reservation_staff_same_hotel_fk
        FOREIGN KEY (booked_by_staff, hotel_id) REFERENCES staff (staff_id, hotel_id)
        ON DELETE SET NULL (booked_by_staff)
);

-- ---------------------------------------------------------------------
-- RESERVATION_ROOM: junction table resolving reservation M:N room.
-- hotel_id appears here on purpose: two composite foreign keys tie it
-- to both the reservation and the room, so the database itself refuses
-- a booking at hotel A for a room in hotel B.
-- released_at is set by trigger when a reservation is cancelled or a
-- no-show; the partial exclusion constraint then ignores the row and
-- the room becomes bookable again while history is kept.
-- ---------------------------------------------------------------------
CREATE TABLE reservation_room (
    reservation_id  integer       NOT NULL,
    room_id         integer       NOT NULL,
    hotel_id        integer       NOT NULL,
    stay            daterange     NOT NULL,
    room_total      numeric(10,2) NOT NULL CHECK (room_total >= 0),
    released_at     timestamptz,
    PRIMARY KEY (reservation_id, room_id),
    CONSTRAINT rr_reservation_fk FOREIGN KEY (reservation_id, hotel_id)
        REFERENCES reservation (reservation_id, hotel_id) ON DELETE CASCADE,
    CONSTRAINT rr_room_fk FOREIGN KEY (room_id, hotel_id)
        REFERENCES room (room_id, hotel_id) ON DELETE RESTRICT,
    CONSTRAINT rr_stay_valid CHECK (
        NOT isempty(stay) AND NOT lower_inf(stay) AND NOT upper_inf(stay)
        AND upper(stay) - lower(stay) <= 30),
    CONSTRAINT rr_no_double_booking
        EXCLUDE USING gist (room_id WITH =, stay WITH &&) WHERE (released_at IS NULL)
);

-- ---------------------------------------------------------------------
-- SERVICE and SERVICE_CHARGE: extras billed to a reservation.
-- service_charge.unit_price records the price at the time of sale, so
-- later price changes never rewrite old invoices.
-- ---------------------------------------------------------------------
CREATE TABLE service (
    service_id  smallint     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        varchar(60)  NOT NULL UNIQUE,
    category    varchar(15)  NOT NULL
                CHECK (category IN ('food_beverage', 'wellness', 'transport', 'laundry', 'other')),
    unit_price  numeric(8,2) NOT NULL CHECK (unit_price >= 0),
    is_active   boolean      NOT NULL DEFAULT true
);

CREATE TABLE service_charge (
    charge_id       integer      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id  integer      NOT NULL REFERENCES reservation (reservation_id) ON DELETE CASCADE,
    service_id      smallint     NOT NULL REFERENCES service (service_id) ON DELETE RESTRICT,
    quantity        smallint     NOT NULL CHECK (quantity BETWEEN 1 AND 50),
    unit_price      numeric(8,2) NOT NULL CHECK (unit_price >= 0),
    charged_at      timestamptz  NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- PAYMENT: money in (deposit, balance) and money out (refund).
-- ON DELETE RESTRICT: financial records outlive the booking.
-- The sign rule makes refunds negative and everything else positive.
-- ---------------------------------------------------------------------
CREATE TABLE payment (
    payment_id      integer       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id  integer       NOT NULL REFERENCES reservation (reservation_id) ON DELETE RESTRICT,
    kind            varchar(7)    NOT NULL CHECK (kind IN ('deposit', 'balance', 'refund')),
    method          varchar(13)   NOT NULL
                    CHECK (method IN ('card', 'cash', 'bank_transfer', 'paypal')),
    amount          numeric(10,2) NOT NULL CHECK (amount <> 0),
    paid_at         timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT payment_refund_sign CHECK ((kind = 'refund') = (amount < 0))
);

-- ---------------------------------------------------------------------
-- REVIEW: at most one per reservation (PK is also the FK: 1 to 0..1)
-- ---------------------------------------------------------------------
CREATE TABLE review (
    reservation_id  integer       PRIMARY KEY REFERENCES reservation (reservation_id) ON DELETE CASCADE,
    rating          smallint      NOT NULL CHECK (rating BETWEEN 1 AND 5),
    comment         varchar(2000),
    created_at      timestamptz   NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- RESERVATION_STATUS_LOG: audit trail written only by trigger
-- ---------------------------------------------------------------------
CREATE TABLE reservation_status_log (
    log_id          bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id  integer      NOT NULL REFERENCES reservation (reservation_id) ON DELETE CASCADE,
    old_status      varchar(11),
    new_status      varchar(11)  NOT NULL,
    changed_at      timestamptz  NOT NULL DEFAULT now(),
    changed_by      text         NOT NULL DEFAULT current_user
);

-- =====================================================================
-- Secondary indexes. PostgreSQL does not index foreign keys on its own.
-- Each index below serves a named query; perf/10-benchmarks.sql
-- measures them. Small lookup tables (hotel, room_type, service,
-- staff) are left unindexed beyond their keys on purpose.
-- =====================================================================
CREATE INDEX reservation_guest_idx      ON reservation (guest_id);           -- guest history (B1)
CREATE INDEX service_charge_resv_idx    ON service_charge (reservation_id);  -- folio (B2)
CREATE INDEX payment_resv_idx           ON payment (reservation_id);         -- folio (B2)
CREATE INDEX rr_arrival_idx             ON reservation_room (hotel_id, lower(stay))
                                        WHERE released_at IS NULL;           -- arrivals list (B3)
CREATE INDEX room_hotel_type_idx        ON room (hotel_id, room_type_id);    -- availability candidates
CREATE INDEX status_log_resv_idx        ON reservation_status_log (reservation_id);

COMMENT ON CONSTRAINT rr_no_double_booking ON reservation_room IS
    'A room cannot hold two active stays whose date ranges overlap';
