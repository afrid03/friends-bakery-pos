BEGIN;

ALTER TABLE public.customers
  ADD COLUMN IF NOT EXISTS loyalty_points bigint NOT NULL DEFAULT 0
    CHECK (loyalty_points >= 0),
  ADD COLUMN IF NOT EXISTS loyalty_spend_remainder numeric(12, 2) NOT NULL DEFAULT 0
    CHECK (loyalty_spend_remainder >= 0 AND loyalty_spend_remainder < 100);

CREATE OR REPLACE FUNCTION public.award_customer_loyalty_points()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  UPDATE public.customers AS c
  SET loyalty_points = c.loyalty_points +
        floor((c.loyalty_spend_remainder + NEW.amount) / 100)::bigint,
      loyalty_spend_remainder =
        mod(c.loyalty_spend_remainder + NEW.amount, 100)
  FROM public.sales AS s
  WHERE s.id = NEW.sale_id
    AND s.owner_id = NEW.owner_id
    AND s.customer_id = c.id
    AND c.owner_id = NEW.owner_id
    AND NEW.amount > 0;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.award_customer_loyalty_points() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS payments_award_customer_loyalty_points ON public.payments;
CREATE TRIGGER payments_award_customer_loyalty_points
  AFTER INSERT ON public.payments
  FOR EACH ROW
  EXECUTE FUNCTION public.award_customer_loyalty_points();

COMMIT;
