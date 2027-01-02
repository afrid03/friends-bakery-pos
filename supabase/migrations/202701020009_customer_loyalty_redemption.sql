BEGIN;

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS loyalty_points_redeemed bigint NOT NULL DEFAULT 0
    CHECK (loyalty_points_redeemed >= 0);

CREATE OR REPLACE FUNCTION public.create_sale_with_loyalty_redemption(
  p_owner_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_customer_address text,
  p_items jsonb,
  p_discount numeric,
  p_gst_enabled boolean,
  p_payments jsonb,
  p_loyalty_points_redeemed bigint DEFAULT 0
)
RETURNS TABLE(sale_id uuid, invoice_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := (SELECT auth.uid());
  v_role text;
  v_name text := NULLIF(btrim(p_customer_name), '');
  v_phone text := NULLIF(btrim(p_customer_phone), '');
  v_address text := NULLIF(btrim(p_customer_address), '');
  v_redeemed bigint := COALESCE(p_loyalty_points_redeemed, 0);
  v_redeem_customer_id uuid;
  v_customer_id uuid;
  v_available_points bigint;
  v_sale_id uuid;
  v_invoice_number text;
  v_total numeric;
  v_paid numeric;
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Authentication is required';
  END IF;

  v_role := public.shop_role(p_owner_id);
  IF v_role IS NULL OR v_role NOT IN ('owner', 'manager', 'cashier') THEN
    RAISE EXCEPTION 'You do not have access to this bakery';
  END IF;
  IF v_redeemed < 0 THEN
    RAISE EXCEPTION 'Loyalty points to redeem cannot be negative';
  END IF;

  IF v_redeemed > 0 THEN
    IF v_phone IS NULL THEN
      RAISE EXCEPTION 'Enter the saved customer phone number to redeem loyalty points';
    END IF;

    SELECT c.id, c.loyalty_points
    INTO v_redeem_customer_id, v_available_points
    FROM public.customers AS c
    WHERE c.owner_id = p_owner_id AND c.phone = v_phone
    ORDER BY c.created_at
    LIMIT 1
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'No saved customer matches this phone number';
    END IF;
    IF v_redeemed > v_available_points THEN
      RAISE EXCEPTION 'The customer does not have enough loyalty points';
    END IF;
  END IF;

  SELECT created.sale_id, created.invoice_number
  INTO v_sale_id, v_invoice_number
  FROM public.create_sale(
    p_owner_id,
    p_customer_name,
    p_customer_phone,
    p_items,
    p_discount,
    p_gst_enabled,
    p_payments
  ) AS created;

  SELECT s.customer_id, s.total
  INTO v_customer_id, v_total
  FROM public.sales AS s
  WHERE s.id = v_sale_id AND s.owner_id = p_owner_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The sale was not created';
  END IF;
  IF v_redeemed > 0 AND v_customer_id IS DISTINCT FROM v_redeem_customer_id THEN
    RAISE EXCEPTION 'The selected sale customer does not match the loyalty account';
  END IF;
  IF v_redeemed > floor(v_total) THEN
    RAISE EXCEPTION 'Loyalty redemption cannot exceed the bill total';
  END IF;

  SELECT COALESCE(sum(p.amount), 0)
  INTO v_paid
  FROM public.payments AS p
  WHERE p.sale_id = v_sale_id AND p.owner_id = p_owner_id;

  v_total := round(v_total - v_redeemed, 2);
  IF v_paid > v_total THEN
    RAISE EXCEPTION 'Payments cannot exceed the bill total after loyalty redemption';
  END IF;

  IF round(v_total - v_paid, 2) > 0 THEN
    IF v_name IS NULL
      OR lower(v_name) = 'walk-in customer'
      OR v_phone IS NULL
      OR v_address IS NULL THEN
      RAISE EXCEPTION 'Udhar requires the customer name, phone number, and address; walk-in credit is not allowed';
    END IF;

    IF length(regexp_replace(v_phone, '[^0-9]', '', 'g')) NOT BETWEEN 7 AND 15 THEN
      RAISE EXCEPTION 'Enter a valid customer phone number for Udhar';
    END IF;
  END IF;

  IF v_customer_id IS NOT NULL AND v_address IS NOT NULL THEN
    UPDATE public.customers
    SET address = v_address
    WHERE id = v_customer_id AND owner_id = p_owner_id;
  END IF;

  IF v_redeemed > 0 THEN
    UPDATE public.customers
    SET loyalty_points = loyalty_points - v_redeemed
    WHERE id = v_redeem_customer_id
      AND owner_id = p_owner_id
      AND loyalty_points >= v_redeemed;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'The customer does not have enough loyalty points';
    END IF;
  END IF;

  UPDATE public.sales
  SET total = v_total,
      loyalty_points_redeemed = v_redeemed,
      status = CASE WHEN v_paid >= v_total THEN 'paid' ELSE 'partially_paid' END
  WHERE id = v_sale_id AND owner_id = p_owner_id;

  RETURN QUERY SELECT v_sale_id, v_invoice_number;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_sale_with_loyalty_redemption(
  uuid, text, text, text, jsonb, numeric, boolean, jsonb, bigint
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_sale_with_loyalty_redemption(
  uuid, text, text, text, jsonb, numeric, boolean, jsonb, bigint
) TO authenticated;

COMMIT;
