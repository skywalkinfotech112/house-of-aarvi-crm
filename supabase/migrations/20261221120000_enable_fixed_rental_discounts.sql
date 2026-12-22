DO $migration$
BEGIN
  IF pg_catalog.to_regclass('public.bookings') IS NULL THEN
    RAISE EXCEPTION 'Required table public.bookings does not exist';
  END IF;
  LOCK TABLE public.bookings IN ACCESS EXCLUSIVE MODE;

  IF EXISTS (
    SELECT 1
      FROM (
        VALUES
          ('price', 'numeric'::REGTYPE),
          ('original_price', 'numeric'::REGTYPE),
          ('discount_type', 'text'::REGTYPE),
          ('discount_value', 'numeric'::REGTYPE),
          ('discount_amount', 'numeric'::REGTYPE)
      ) AS required(column_name, expected_type)
      LEFT JOIN pg_catalog.pg_attribute AS a
        ON a.attrelid = 'public.bookings'::REGCLASS
       AND a.attname = required.column_name
       AND a.attnum > 0
       AND NOT a.attisdropped
     WHERE a.attnum IS NULL
        OR a.atttypid <> required.expected_type
        OR NOT a.attnotnull
  ) THEN
    RAISE EXCEPTION
      'Booking price and discount columns are missing or have incompatible types/nullability';
  END IF;

  ALTER TABLE public.bookings
    DROP CONSTRAINT IF EXISTS bookings_discount_type_chk;
  ALTER TABLE public.bookings
    ADD CONSTRAINT bookings_discount_type_chk
    CHECK (discount_type IN ('none', 'percentage', 'fixed', 'final')) NOT VALID;
  ALTER TABLE public.bookings
    VALIDATE CONSTRAINT bookings_discount_type_chk;

  ALTER TABLE public.bookings
    DROP CONSTRAINT IF EXISTS bookings_discount_value_range_chk;
  ALTER TABLE public.bookings
    ADD CONSTRAINT bookings_discount_value_range_chk
    CHECK (
      original_price >= 0
      AND discount_value >= 0
      AND discount_amount >= 0
      AND discount_amount <= original_price
      AND (discount_type <> 'percentage' OR discount_value <= 100)
      AND (discount_type NOT IN ('fixed', 'final') OR discount_value <= original_price)
    ) NOT VALID;
  ALTER TABLE public.bookings
    VALIDATE CONSTRAINT bookings_discount_value_range_chk;

  ALTER TABLE public.bookings
    DROP CONSTRAINT IF EXISTS bookings_discount_calculation_chk;
  ALTER TABLE public.bookings
    ADD CONSTRAINT bookings_discount_calculation_chk
    CHECK (
      (
        discount_type = 'none'
        AND discount_value = 0
        AND discount_amount = 0
        AND (original_price = 0 OR ROUND(price, 2) = ROUND(original_price, 2))
      )
      OR (
        discount_type = 'percentage'
        AND discount_value <= 100
        AND ROUND(discount_amount, 2) = ROUND(original_price * discount_value / 100, 2)
        AND ROUND(price, 2) = ROUND(original_price - discount_amount, 2)
      )
      OR (
        discount_type = 'fixed'
        AND discount_value <= original_price
        AND ROUND(discount_amount, 2) = ROUND(discount_value, 2)
        AND ROUND(price, 2) = ROUND(original_price - discount_amount, 2)
      )
      OR (
        discount_type = 'final'
        AND discount_value <= original_price
        AND ROUND(price, 2) = ROUND(discount_value, 2)
        AND ROUND(discount_amount, 2) = ROUND(original_price - price, 2)
      )
    ) NOT VALID;
  ALTER TABLE public.bookings
    VALIDATE CONSTRAINT bookings_discount_calculation_chk;

END;
$migration$;
