-- Algohire QA | PostgreSQL | supplied synthetic dataset
-- Run setup.sql first. Fixed audit clock: 2026-03-01 00:00.
-- Status is normalized for operational queries; invalid date ranges are excluded from availability/night calculations.
-- Q01: Confirmed booking counts and booked value including rooms with no bookings (recorded values, even if anomalous).
SELECT r.id, r.room_number, COUNT(b.id) AS confirmed_bookings, COALESCE(SUM(b.totalprice),0) AS booked_value
FROM rooms r LEFT JOIN bookings b ON b.room_id=r.id AND lower(b.status)='confirmed'
GROUP BY r.id,r.room_number ORDER BY r.id;
-- Q02: Guests with multiple bookings, regardless of booking status.
SELECT g.id,g.firstname,g.lastname,COUNT(b.id) AS booking_count FROM guests g JOIN bookings b ON b.guest_id=g.id GROUP BY g.id,g.firstname,g.lastname HAVING COUNT(b.id)>1 ORDER BY g.id;
-- Q03: Rooms with no valid confirmed stay overlapping [March 12, March 14).
SELECT r.id,r.room_number,r.room_type FROM rooms r WHERE NOT EXISTS (SELECT 1 FROM bookings b WHERE b.room_id=r.id AND lower(b.status)='confirmed' AND b.checkout>b.checkin AND b.checkin<DATE '2026-03-14' AND b.checkout>DATE '2026-03-12') ORDER BY r.id;
-- Availability is date-only; duplicate room numbers and invalid rates must be resolved separately before sale.
-- Q04: March confirmed room-nights, clipped to month; count distinct nights to avoid double-counting occupancy.
SELECT r.id,r.room_number,COUNT(DISTINCT d.night::date) AS occupied_nights,COUNT(d.night) AS booked_nights_including_overlap
FROM rooms r LEFT JOIN bookings b ON b.room_id=r.id AND lower(b.status)='confirmed' AND b.checkout>b.checkin AND b.checkin<DATE '2026-04-01' AND b.checkout>DATE '2026-03-01'
LEFT JOIN LATERAL generate_series(GREATEST(b.checkin,DATE '2026-03-01')::timestamp,(LEAST(b.checkout,DATE '2026-04-01')-1)::timestamp,interval '1 day') d(night) ON b.id IS NOT NULL
GROUP BY r.id,r.room_number ORDER BY r.id;
-- A01: Overlapping confirmed bookings; possible missing atomic availability check; prevent with exclusion constraint on room_id and daterange (half-open), for confirmed valid stays.
SELECT a.room_id,a.id AS booking_a,b.id AS booking_b,GREATEST(a.checkin,b.checkin) AS overlap_start,LEAST(a.checkout,b.checkout) AS overlap_end FROM bookings a JOIN bookings b ON a.room_id=b.room_id AND a.id<b.id AND a.checkin<b.checkout AND b.checkin<a.checkout WHERE lower(a.status)='confirmed' AND lower(b.status)='confirmed' AND a.checkout>a.checkin AND b.checkout>b.checkin;
-- A02: Reversed/zero-night stays; missing date validation; NOT NULL and CHECK(checkout>checkin).
SELECT id,checkin,checkout,checkout-checkin AS nights FROM bookings WHERE checkout<=checkin OR checkin IS NULL OR checkout IS NULL;
-- A03: Reservations created after check-in; possible missing past-date guard; CHECK(created_at::date<=checkin) if retrospective entries prohibited.
SELECT id,checkin,checkout,created_at FROM bookings WHERE created_at::date>checkin;
-- A04: Orphan room references; missing referential integrity; FK bookings.room_id -> rooms.id.
SELECT b.id,b.room_id FROM bookings b LEFT JOIN rooms r ON r.id=b.room_id WHERE r.id IS NULL;
-- A05: Orphan guest references; missing referential integrity; FK bookings.guest_id -> guests.id.
SELECT b.id,b.guest_id FROM bookings b LEFT JOIN guests g ON g.id=b.guest_id WHERE g.id IS NULL;
-- A06: Duplicate room numbers; possible duplicate room creation; UNIQUE(room_number) if property has one numbering scope.
SELECT room_number,array_agg(id ORDER BY id) AS room_ids,COUNT(*) FROM rooms GROUP BY room_number HAVING COUNT(*)>1;
-- A07: Missing/nonpositive room price; incomplete validation; NOT NULL and CHECK(price_per_night>0) if complimentary rooms not allowed.
SELECT id,room_number,price_per_night FROM rooms WHERE price_per_night IS NULL OR price_per_night<=0;
-- A08: Case-insensitive duplicate guest email; possible duplicate account creation; unique index on lower(trim(email)) if one guest per email.
SELECT lower(trim(email)) AS normalized_email,array_agg(id ORDER BY id) AS guest_ids,COUNT(*) FROM guests GROUP BY lower(trim(email)) HAVING COUNT(*)>1;
-- A09: Malformed email; missing format validation; application validation and basic CHECK, not proof of deliverability.
SELECT id,email FROM guests WHERE email IS NULL OR email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$';
-- A10: Missing phone; potential contact data issue; NOT NULL only if phone required.
SELECT id,phone FROM guests WHERE phone IS NULL OR trim(phone)='';
-- A11: Booking status casing/domain mismatch; missing canonical enum; CHECK(status IN ('confirmed','cancelled')) for supplied domain, extend to approved states.
SELECT id,status FROM bookings WHERE status IS NULL OR status NOT IN ('confirmed','cancelled');
-- A12: Stored price differs from nights times current rate; possible stale price calculation; validate against immutable booked rate and fee policy, not current rate alone.
SELECT b.id,b.totalprice,(b.checkout-b.checkin)*r.price_per_night AS expected_base_price,b.totalprice-(b.checkout-b.checkin)*r.price_per_night AS difference FROM bookings b JOIN rooms r ON r.id=b.room_id WHERE b.checkout>b.checkin AND r.price_per_night>0 AND b.totalprice IS DISTINCT FROM (b.checkout-b.checkin)*r.price_per_night;
-- A13: Duplicate captured payment signature; possible retry without idempotency; unique provider transaction or idempotency key (signature alone may not prove duplicate charge).
SELECT booking_id,amount,kind,status,paid_at,array_agg(id ORDER BY id) AS payment_ids,COUNT(*) FROM payments WHERE status='captured' GROUP BY booking_id,amount,kind,status,paid_at HAVING COUNT(*)>1;
-- A14: Orphan payment; missing FK payments.booking_id -> bookings.id.
SELECT p.id,p.booking_id FROM payments p LEFT JOIN bookings b ON b.id=p.booking_id WHERE b.id IS NULL;
-- A15: Net captured amount differs from booking total (overcharge or outstanding balance); reconcile using transaction ledger; partial deposits may be legitimate.
WITH totals AS (SELECT booking_id,SUM(CASE WHEN kind='charge' THEN amount WHEN kind='refund' THEN -amount ELSE 0 END) AS net FROM payments WHERE status='captured' GROUP BY booking_id)
SELECT b.id,b.totalprice,COALESCE(t.net,0) AS net_captured,COALESCE(t.net,0)-b.totalprice AS difference FROM bookings b LEFT JOIN totals t ON t.booking_id=b.id WHERE lower(b.status)='confirmed' AND COALESCE(t.net,0)<>b.totalprice ORDER BY b.id;
-- A16: Deposit marked paid without captured charge, or captured charge with deposit false; possible state synchronization failure; transactional ledger-derived flag (confirm deposit semantics).
SELECT b.id,b.depositpaid FROM bookings b WHERE b.depositpaid IS DISTINCT FROM EXISTS(SELECT 1 FROM payments p WHERE p.booking_id=b.id AND p.kind='charge' AND p.status='captured' AND p.amount>0);
-- A17: Cancelled booking retains captured funds; possible missing refund; reconcile under cancellation policy, not automatically a defect.
SELECT b.id,SUM(CASE WHEN p.kind='charge' THEN p.amount WHEN p.kind='refund' THEN -p.amount ELSE 0 END) AS net_captured FROM bookings b JOIN payments p ON p.booking_id=b.id AND p.status='captured' WHERE lower(b.status)='cancelled' GROUP BY b.id HAVING SUM(CASE WHEN p.kind='charge' THEN p.amount WHEN p.kind='refund' THEN -p.amount ELSE 0 END)>0;
-- A18: Payment predates booking creation; possible ordering/timestamp error; transactional check or trigger after confirming payment workflow.
SELECT p.id,p.booking_id,p.paid_at,b.created_at FROM payments p JOIN bookings b ON b.id=p.booking_id WHERE p.paid_at<b.created_at;
-- A19: Orphan message; missing FK messages.guest_id -> guests.id if guest association required.
SELECT m.id,m.guest_id FROM messages m LEFT JOIN guests g ON g.id=m.guest_id WHERE g.id IS NULL;
-- A20: Confirmed stays already ended at fixed audit clock; potential stale lifecycle status, verify whether historical confirmed status is allowed.
SELECT id,status,checkout FROM bookings WHERE lower(status)='confirmed' AND checkout<=DATE '2026-03-01';
-- A21: Distinct room IDs with same room number and overlapping confirmed stays; physical room identity risk; unique room identifier plus overlap constraint.
SELECT a.id AS booking_a,b.id AS booking_b,r.room_number FROM bookings a JOIN rooms r ON r.id=a.room_id JOIN rooms s ON s.room_number=r.room_number AND s.id<>r.id JOIN bookings b ON b.room_id=s.id AND a.id<b.id WHERE lower(a.status)='confirmed' AND lower(b.status)='confirmed' AND a.checkout>a.checkin AND b.checkout>b.checkin AND a.checkin<b.checkout AND b.checkin<a.checkout;
