-- =====================================================================
-- 03-functions-triggers.sql : business logic that lives in the database
--   fn_stay_price        price a stay night by night from room_rate
--   fn_assign_room       race-safe assignment of a free room
--   book_room            validate, price and book in one call
--   add_room             extra room on an existing booking (M:N)
--   cancel_reservation   cancel and apply the 7-day refund policy
--   check_out            procedure: refuse check-out with money owed
--   triggers             status state machine, audit log, room release,
--                        review rule, service charge pricing
-- =====================================================================

-- ---------------------------------------------------------------------
-- fn_stay_price: sums the rate that applies to each night of the stay,
-- so a stay that crosses from off-peak into peak is priced correctly.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_stay_price(p_hotel_id integer,
                                         p_room_type_id smallint,
                                         p_stay daterange)
RETURNS numeric
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_nights integer := upper(p_stay) - lower(p_stay);
    v_priced integer;
    v_total  numeric(10,2);
BEGIN
    SELECT count(*), sum(rr.nightly_rate)
    INTO   v_priced, v_total
    FROM   generate_series(lower(p_stay), upper(p_stay) - 1, interval '1 day') AS n(night)
    JOIN   room_rate rr
           ON  rr.hotel_id     = p_hotel_id
           AND rr.room_type_id = p_room_type_id
           AND rr.valid_during @> n.night::date;

    IF v_priced < v_nights THEN
        RAISE EXCEPTION 'No rate defined for % of the % nights requested', v_nights - v_priced, v_nights
              USING ERRCODE = 'P0002';
    END IF;
    RETURN v_total;
END $$;

-- ---------------------------------------------------------------------
-- fn_assign_room: give a reservation one free room of the wanted type.
-- The availability check alone is not safe under concurrency, because
-- two sessions can both see the same room as free. The exclusion
-- constraint is the real guard: if another session wins the room, the
-- insert raises exclusion_violation, which is caught, and the next
-- candidate room is tried. Shared by book_room and add_room.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_assign_room(p_reservation_id integer,
                                          p_hotel_id       integer,
                                          p_room_type_id   smallint,
                                          p_stay           daterange,
                                          p_room_total     numeric)
RETURNS varchar
LANGUAGE plpgsql AS $$
DECLARE
    v_room record;
BEGIN
    FOR v_room IN
        SELECT r.room_id, r.room_number
        FROM   room r
        WHERE  r.hotel_id     = p_hotel_id
        AND    r.room_type_id = p_room_type_id
        AND    r.status       = 'in_service'
        AND    NOT EXISTS (SELECT 1
                           FROM   reservation_room x
                           WHERE  x.room_id = r.room_id
                           AND    x.released_at IS NULL
                           AND    x.stay && p_stay)
        ORDER  BY r.room_number
    LOOP
        BEGIN
            INSERT INTO reservation_room (reservation_id, room_id, hotel_id, stay, room_total)
            VALUES (p_reservation_id, v_room.room_id, p_hotel_id, p_stay, p_room_total);
            RETURN v_room.room_number;
        EXCEPTION WHEN exclusion_violation THEN
            -- another session took this room a moment ago: try the next one
            RAISE NOTICE 'Room % was just taken by another booking, trying the next room',
                         v_room.room_number;
        END;
    END LOOP;

    RAISE EXCEPTION 'No free room of the requested type at hotel % for %', p_hotel_id, p_stay
          USING ERRCODE = 'P0001';
END $$;

-- ---------------------------------------------------------------------
-- book_room: validate the request, price it, create the reservation and
-- assign a room in one call. An error anywhere rolls back the whole
-- call, so a reservation header can never exist without a room.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION book_room(p_guest_id       integer,
                                     p_hotel_id       integer,
                                     p_room_type_code varchar,
                                     p_check_in       date,
                                     p_check_out      date,
                                     p_adults         integer,
                                     p_children       integer     DEFAULT 0,
                                     p_channel        varchar     DEFAULT 'website',
                                     p_staff_id       integer     DEFAULT NULL,
                                     p_booked_at      timestamptz DEFAULT now())
RETURNS TABLE (reservation_id integer, room_number varchar, room_total numeric)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    v_type_id   smallint;
    v_capacity  smallint;
    v_stay      daterange;
    v_total     numeric(10,2);
    v_res_id    integer;
BEGIN
    IF p_check_out <= p_check_in THEN
        RAISE EXCEPTION 'Check-out (%) must be after check-in (%)', p_check_out, p_check_in
              USING ERRCODE = '22023';
    END IF;
    v_stay := daterange(p_check_in, p_check_out, '[)');

    SELECT rt.room_type_id, rt.max_occupancy
    INTO   v_type_id, v_capacity
    FROM   room_type rt
    WHERE  rt.code = upper(p_room_type_code);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown room type %', p_room_type_code USING ERRCODE = 'P0002';
    END IF;

    IF p_adults + p_children > v_capacity THEN
        RAISE EXCEPTION 'Room type % sleeps %, but % guests were requested',
              upper(p_room_type_code), v_capacity, p_adults + p_children
              USING ERRCODE = '23514';
    END IF;

    v_total := fn_stay_price(p_hotel_id, v_type_id, v_stay);

    INSERT INTO reservation (guest_id, hotel_id, booked_by_staff, channel,
                             adults, children, booked_at)
    VALUES (p_guest_id, p_hotel_id, p_staff_id, p_channel,
            p_adults, p_children, p_booked_at)
    RETURNING reservation_id INTO v_res_id;

    RETURN QUERY
    SELECT v_res_id, fn_assign_room(v_res_id, p_hotel_id, v_type_id, v_stay, v_total), v_total;
END $$;

-- ---------------------------------------------------------------------
-- add_room: a second (or third) room on an existing confirmed booking,
-- for the same dates. This is what makes reservation to room M:N.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION add_room(p_reservation_id integer, p_room_type_code varchar)
RETURNS TABLE (room_number varchar, room_total numeric)
LANGUAGE plpgsql AS $$
DECLARE
    v_hotel_id integer;
    v_status   varchar(11);
    v_stay     daterange;
    v_type_id  smallint;
    v_total    numeric(10,2);
BEGIN
    SELECT r.hotel_id, r.status INTO v_hotel_id, v_status
    FROM   reservation r WHERE r.reservation_id = p_reservation_id FOR UPDATE;
    IF v_status IS DISTINCT FROM 'confirmed' THEN
        RAISE EXCEPTION 'Rooms can only be added to a confirmed reservation' USING ERRCODE = '23514';
    END IF;

    SELECT rr.stay INTO v_stay
    FROM   reservation_room rr WHERE rr.reservation_id = p_reservation_id LIMIT 1;

    SELECT rt.room_type_id INTO v_type_id FROM room_type rt WHERE rt.code = upper(p_room_type_code);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown room type %', p_room_type_code USING ERRCODE = 'P0002';
    END IF;

    v_total := fn_stay_price(v_hotel_id, v_type_id, v_stay);
    RETURN QUERY
    SELECT fn_assign_room(p_reservation_id, v_hotel_id, v_type_id, v_stay, v_total), v_total;
END $$;

-- ---------------------------------------------------------------------
-- cancel_reservation: deposit refunded in full when cancelled at least
-- 7 days before arrival; otherwise the deposit is kept as the fee.
-- Room release is not coded here: the status trigger does it, so every
-- path that cancels a booking frees the room the same way.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cancel_reservation(p_reservation_id integer,
                                              p_as_of date DEFAULT current_date)
RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE
    v_status  varchar(11);
    v_arrival date;
    v_paid    numeric(10,2);
    v_refund  numeric(10,2) := 0;
BEGIN
    SELECT status INTO v_status
    FROM   reservation
    WHERE  reservation_id = p_reservation_id
    FOR    UPDATE;                                   -- lock the row for this transaction
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Reservation % does not exist', p_reservation_id USING ERRCODE = 'P0002';
    END IF;

    SELECT min(lower(stay)) INTO v_arrival
    FROM   reservation_room WHERE reservation_id = p_reservation_id;

    UPDATE reservation SET status = 'cancelled' WHERE reservation_id = p_reservation_id;

    SELECT coalesce(sum(amount), 0) INTO v_paid
    FROM   payment WHERE reservation_id = p_reservation_id;

    IF v_arrival - p_as_of >= 7 AND v_paid > 0 THEN
        v_refund := v_paid;
        INSERT INTO payment (reservation_id, kind, method, amount, paid_at)
        VALUES (p_reservation_id, 'refund', 'card', -v_refund, p_as_of::timestamptz);
    END IF;
    RETURN v_refund;
END $$;

-- ---------------------------------------------------------------------
-- check_out: a procedure (no return value, invoked with CALL)
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE check_out(p_reservation_id integer)
LANGUAGE plpgsql AS $$
DECLARE
    v_balance numeric(10,2);
BEGIN
    SELECT balance INTO v_balance
    FROM   v_reservation_folio WHERE reservation_id = p_reservation_id;

    IF v_balance > 0 THEN
        RAISE EXCEPTION 'Reservation % still owes EUR %', p_reservation_id, v_balance
              USING ERRCODE = 'P0001';
    END IF;
    UPDATE reservation SET status = 'checked_out' WHERE reservation_id = p_reservation_id;
END $$;

-- =====================================================================
-- TRIGGERS
-- =====================================================================

-- 1. State machine: only these moves are legal
--    confirmed  -> checked_in | cancelled | no_show
--    checked_in -> checked_out
--    checked_out, cancelled, no_show are final
CREATE OR REPLACE FUNCTION trg_reservation_status_guard()
RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = OLD.status THEN
        RETURN NEW;
    END IF;
    IF (OLD.status, NEW.status) NOT IN (('confirmed',  'checked_in'),
                                        ('confirmed',  'cancelled'),
                                        ('confirmed',  'no_show'),
                                        ('checked_in', 'checked_out')) THEN
        RAISE EXCEPTION 'Illegal status change % -> % for reservation %',
              OLD.status, NEW.status, OLD.reservation_id USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE TRIGGER reservation_status_guard
BEFORE UPDATE OF status ON reservation
FOR EACH ROW EXECUTE FUNCTION trg_reservation_status_guard();

-- 2. Audit trail plus room release on cancellation or no-show
CREATE OR REPLACE FUNCTION trg_reservation_status_after()
RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO reservation_status_log (reservation_id, old_status, new_status)
        VALUES (NEW.reservation_id,
                CASE WHEN TG_OP = 'UPDATE' THEN OLD.status END,
                NEW.status);
    END IF;

    IF TG_OP = 'UPDATE' AND NEW.status IN ('cancelled', 'no_show')
       AND OLD.status <> NEW.status THEN
        UPDATE reservation_room
        SET    released_at = now()
        WHERE  reservation_id = NEW.reservation_id
        AND    released_at IS NULL;
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE TRIGGER reservation_status_after
AFTER INSERT OR UPDATE OF status ON reservation
FOR EACH ROW EXECUTE FUNCTION trg_reservation_status_after();

-- 3. Only guests who have checked out may leave a review
CREATE OR REPLACE FUNCTION trg_review_guard()
RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM reservation
                   WHERE reservation_id = NEW.reservation_id
                   AND   status = 'checked_out') THEN
        RAISE EXCEPTION 'Reservation % has not checked out, so it cannot be reviewed',
              NEW.reservation_id USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE TRIGGER review_guard
BEFORE INSERT ON review
FOR EACH ROW EXECUTE FUNCTION trg_review_guard();

-- 4. Service charges: copy the current list price when none is given,
--    refuse inactive services and dead reservations
CREATE OR REPLACE FUNCTION trg_service_charge_guard()
RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_price  numeric(8,2);
    v_active boolean;
BEGIN
    SELECT unit_price, is_active INTO v_price, v_active
    FROM   service WHERE service_id = NEW.service_id;

    IF NOT v_active THEN
        RAISE EXCEPTION 'Service % is no longer offered', NEW.service_id USING ERRCODE = '23514';
    END IF;
    IF EXISTS (SELECT 1 FROM reservation
               WHERE reservation_id = NEW.reservation_id
               AND   status IN ('cancelled', 'no_show')) THEN
        RAISE EXCEPTION 'Reservation % is closed; extras cannot be charged',
              NEW.reservation_id USING ERRCODE = '23514';
    END IF;

    NEW.unit_price := coalesce(NEW.unit_price, v_price);
    RETURN NEW;
END $$;

CREATE OR REPLACE TRIGGER service_charge_guard
BEFORE INSERT ON service_charge
FOR EACH ROW EXECUTE FUNCTION trg_service_charge_guard();
