BEGIN;

ALTER TABLE public.shop_settings
  ADD COLUMN IF NOT EXISTS logo_path text;

CREATE OR REPLACE FUNCTION public.create_sale_with_customer_details(
  p_owner_id uuid,
  p_customer_name text,
  p_customer_phone text,
  p_customer_address text,
  p_items jsonb,
  p_discount numeric,
  p_gst_enabled boolean,
  p_payments jsonb
)
RETURNS TABLE(sale_id uuid, invoice_number text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_sale_id uuid;
  v_invoice_number text;
  v_customer_id uuid;
  v_total numeric;
  v_paid numeric;
  v_name text := NULLIF(btrim(p_customer_name), '');
  v_phone text := NULLIF(btrim(p_customer_phone), '');
  v_address text := NULLIF(btrim(p_customer_address), '');
BEGIN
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

  SELECT COALESCE(sum(p.amount), 0)
  INTO v_paid
  FROM public.payments AS p
  WHERE p.sale_id = v_sale_id AND p.owner_id = p_owner_id;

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

  RETURN QUERY SELECT v_sale_id, v_invoice_number;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_sale_with_customer_details(uuid, text, text, text, jsonb, numeric, boolean, jsonb)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_sale_with_customer_details(uuid, text, text, text, jsonb, numeric, boolean, jsonb)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.save_shop_logo(
  p_owner_id uuid,
  p_logo_path text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF (SELECT auth.uid()) IS NULL
    OR COALESCE(public.shop_role(p_owner_id), '') NOT IN ('owner', 'manager') THEN
    RAISE EXCEPTION 'Only the owner or manager can change the shop logo';
  END IF;

  IF p_logo_path IS NOT NULL
    AND p_logo_path NOT LIKE p_owner_id::text || '/shop/%' THEN
    RAISE EXCEPTION 'Invalid shop logo path';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.shop_settings AS ss WHERE ss.owner_id = p_owner_id
  ) THEN
    PERFORM public.save_shop_settings(
      p_owner_id,
      'Friend''s Bakery',
      NULL,
      NULL,
      NULL,
      NULL,
      'FB',
      false,
      NULL,
      'Thank you for shopping with us!',
      '#16845a'
    );
  END IF;

  UPDATE public.shop_settings
  SET logo_path = p_logo_path, updated_at = now()
  WHERE owner_id = p_owner_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.save_shop_logo(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_shop_logo(uuid, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_public_bakery_catalog()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT jsonb_build_object(
    'shop_name',
    COALESCE(
      (SELECT ss.shop_name
       FROM public.shop_settings AS ss
       WHERE ss.owner_id = 'fd581563-a9fc-4a11-aca8-5514c815dcde'::uuid),
      'Friend''s Bakery'
    ),
    'logo_path',
    (SELECT ss.logo_path
     FROM public.shop_settings AS ss
     WHERE ss.owner_id = 'fd581563-a9fc-4a11-aca8-5514c815dcde'::uuid),
    'products',
    COALESCE(
      (
        SELECT jsonb_agg(
          jsonb_build_object(
            'name', p.name,
            'category', COALESCE(p.category, 'Bakery'),
            'price', p.price,
            'unit', p.unit,
            'image_path', p.image_path,
            'variants',
            COALESCE(
              (
                SELECT jsonb_agg(
                  jsonb_build_object(
                    'name', pv.variant_name,
                    'price', pv.price,
                    'unit', pv.unit,
                    'base_unit_multiplier', pv.base_unit_multiplier
                  )
                  ORDER BY pv.variant_name
                )
                FROM public.product_variants AS pv
                WHERE pv.product_id = p.id
                  AND pv.owner_id = p.owner_id
                  AND pv.is_active
              ),
              '[]'::jsonb
            )
          )
          ORDER BY p.name
        )
        FROM public.products AS p
        WHERE p.owner_id = 'fd581563-a9fc-4a11-aca8-5514c815dcde'::uuid
          AND p.is_active
      ),
      '[]'::jsonb
    )
  );
$function$;

REVOKE ALL ON FUNCTION public.get_public_bakery_catalog() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_bakery_catalog() TO anon, authenticated;

COMMIT;
