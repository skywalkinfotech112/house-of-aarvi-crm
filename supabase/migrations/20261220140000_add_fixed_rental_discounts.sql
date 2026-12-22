BEGIN;

ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS original_price NUMERIC NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS discount_type TEXT NOT NULL DEFAULT 'none',
  ADD COLUMN IF NOT EXISTS discount_value NUMERIC NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS discount_amount NUMERIC NOT NULL DEFAULT 0;

ALTER TABLE public.bookings
  DROP CONSTRAINT IF EXISTS bookings_discount_type_chk;
ALTER TABLE public.bookings
  ADD CONSTRAINT bookings_discount_type_chk
  CHECK (discount_type IN ('none', 'percentage', 'fixed', 'final'));

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.bookings'::REGCLASS
       AND conname = 'bookings_discount_value_range_chk'
  ) THEN
    ALTER TABLE public.bookings
      ADD CONSTRAINT bookings_discount_value_range_chk
      CHECK (
        original_price >= 0
        AND discount_value >= 0
        AND discount_amount >= 0
        AND discount_amount <= original_price
        AND (discount_type <> 'percentage' OR discount_value <= 100)
        AND (discount_type NOT IN ('fixed', 'final') OR discount_value <= original_price)
      );
  END IF;
END;
$$;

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
  );

COMMIT;
