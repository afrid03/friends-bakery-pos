BEGIN;

ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS low_stock_threshold numeric NOT NULL DEFAULT 0
    CHECK (low_stock_threshold >= 0);

ALTER TABLE public.product_variants
  ADD COLUMN IF NOT EXISTS base_unit_multiplier numeric NOT NULL DEFAULT 1
    CHECK (base_unit_multiplier > 0);

ALTER TABLE public.sale_items
  ADD COLUMN IF NOT EXISTS variant_id uuid,
  ADD COLUMN IF NOT EXISTS original_unit_price numeric,
  ADD COLUMN IF NOT EXISTS price_override_reason text,
  ADD COLUMN IF NOT EXISTS price_override_by uuid REFERENCES auth.users(id);

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS gst_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS created_by uuid REFERENCES auth.users(id);

ALTER TABLE public.shop_settings
  ADD COLUMN IF NOT EXISTS gst_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS upi_id text,
  ADD COLUMN IF NOT EXISTS invoice_footer text NOT NULL DEFAULT 'Thank you for shopping with us!',
  ADD COLUMN IF NOT EXISTS invoice_accent text NOT NULL DEFAULT '#16845a',
  ADD COLUMN IF NOT EXISTS email text;

CREATE TABLE IF NOT EXISTS public.invoice_sequences (
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  invoice_date date NOT NULL,
  last_number integer NOT NULL CHECK (last_number > 0),
  PRIMARY KEY (owner_id, invoice_date)
);

CREATE TABLE IF NOT EXISTS public.inventory_movements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  product_id uuid NOT NULL,
  variant_id uuid,
  source_sale_id uuid,
  movement_kind text NOT NULL CHECK (movement_kind IN ('sale', 'adjustment')),
  quantity_delta numeric NOT NULL CHECK (quantity_delta <> 0),
  reason text,
  staff_id uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inventory_movements_product_fkey
    FOREIGN KEY (product_id) REFERENCES public.products(id),
  CONSTRAINT inventory_movements_variant_fkey
    FOREIGN KEY (variant_id) REFERENCES public.product_variants(id),
  CONSTRAINT inventory_movements_sale_fkey
    FOREIGN KEY (source_sale_id) REFERENCES public.sales(id)
);

CREATE TABLE IF NOT EXISTS public.price_override_audit (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sale_item_id uuid NOT NULL REFERENCES public.sale_items(id) ON DELETE CASCADE,
  changed_by uuid NOT NULL REFERENCES auth.users(id),
  original_unit_price numeric NOT NULL CHECK (original_unit_price >= 0),
  sale_unit_price numeric NOT NULL CHECK (sale_unit_price >= 0),
  reason text,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.inventory_movements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.price_override_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.invoice_sequences ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Bakery managers can view inventory movements"
  ON public.inventory_movements FOR SELECT TO authenticated
  USING (public.is_shop_member(owner_id, ARRAY['manager']::text[]) OR owner_id = (SELECT auth.uid()));

CREATE POLICY "Bakery managers can view price override audit"
  ON public.price_override_audit FOR SELECT TO authenticated
  USING (public.is_shop_member(owner_id, ARRAY['manager']::text[]) OR owner_id = (SELECT auth.uid()));

REVOKE ALL ON public.invoice_sequences FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.inventory_movements, public.price_override_audit FROM PUBLIC, anon;
REVOKE INSERT, UPDATE, DELETE ON public.inventory_movements FROM anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.price_override_audit FROM anon, authenticated;
GRANT SELECT ON public.inventory_movements, public.price_override_audit TO authenticated;

CREATE OR REPLACE FUNCTION public.shop_role(p_owner_id uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT CASE
    WHEN p_owner_id = (SELECT auth.uid()) THEN 'owner'
    ELSE (
      SELECT sm.role
      FROM public.shop_memberships AS sm
      WHERE sm.owner_id = p_owner_id
        AND sm.user_id = (SELECT auth.uid())
      LIMIT 1
    )
  END;
$function$;

REVOKE ALL ON FUNCTION public.shop_role(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.shop_role(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_sale(
  p_owner_id uuid,
  p_customer_name text,
  p_customer_phone text,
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
  v_actor uuid := (SELECT auth.uid());
  v_role text;
  v_customer_id uuid;
  v_customer_name text := NULLIF(btrim(p_customer_name), '');
  v_customer_phone text := NULLIF(btrim(p_customer_phone), '');
  v_invoice_date date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_sequence integer;
  v_invoice_number text;
  v_item jsonb;
  v_payment jsonb;
  v_product_id uuid;
  v_variant_id uuid;
  v_quantity numeric;
  v_unit_price numeric;
  v_default_price numeric;
  v_gst_rate numeric;
  v_multiplier numeric;
  v_product_stock numeric;
  v_variant_stock numeric;
  v_line_total numeric;
  v_line_discount numeric;
  v_subtotal numeric := 0;
  v_discount numeric := COALESCE(p_discount, 0);
  v_tax numeric := 0;
  v_total numeric;
  v_paid numeric := 0;
  v_method text;
  v_sale_id uuid;
  v_item_id uuid;
  v_shop_gst boolean := false;
  v_reason text;
  v_stock_approved boolean;
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Authentication is required';
  END IF;

  v_role := public.shop_role(p_owner_id);
  IF v_role IS NULL OR v_role NOT IN ('owner', 'manager', 'cashier') THEN
    RAISE EXCEPTION 'You do not have access to this bakery';
  END IF;
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'A bill must contain items as a list';
  END IF;
  IF jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'A bill must contain at least one item';
  END IF;
  IF jsonb_typeof(COALESCE(p_payments, '[]'::jsonb)) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Payments must be provided as a list';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_items) AS item(value)
    GROUP BY item.value->>'product_id', COALESCE(item.value->>'variant_id', '')
    HAVING count(*) > 1
  ) THEN
    RAISE EXCEPTION 'A bill cannot contain the same product variant more than once';
  END IF;
  IF v_discount < 0 THEN
    RAISE EXCEPTION 'Discount cannot be negative';
  END IF;
  IF v_discount::text IN ('NaN', 'Infinity', '-Infinity') THEN
    RAISE EXCEPTION 'Discount must be a finite amount';
  END IF;
  IF v_role = 'cashier' AND v_discount > 0 THEN
    RAISE EXCEPTION 'Only the owner or manager can apply a bill discount';
  END IF;

  SELECT COALESCE(ss.gst_enabled, false)
  INTO v_shop_gst
  FROM public.shop_settings AS ss
  WHERE ss.owner_id = p_owner_id;
  IF COALESCE(p_gst_enabled, false) AND NOT COALESCE(v_shop_gst, false) THEN
    RAISE EXCEPTION 'GST has not been enabled in bakery settings';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) AS item(value)
  LOOP
    v_product_id := (v_item->>'product_id')::uuid;
    v_variant_id := NULLIF(v_item->>'variant_id', '')::uuid;
    v_quantity := (v_item->>'quantity')::numeric;
    v_unit_price := (v_item->>'unit_price')::numeric;

    IF v_quantity IS NULL OR v_unit_price IS NULL
      OR v_quantity <= 0 OR v_unit_price < 0
      OR v_quantity::text IN ('NaN', 'Infinity', '-Infinity')
      OR v_unit_price::text IN ('NaN', 'Infinity', '-Infinity') THEN
      RAISE EXCEPTION 'Item quantities must be positive and prices cannot be negative';
    END IF;

    SELECT p.price, p.gst_rate, p.stock_quantity
    INTO v_default_price, v_gst_rate, v_product_stock
    FROM public.products AS p
    WHERE p.id = v_product_id AND p.owner_id = p_owner_id AND p.is_active
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A selected product is no longer available';
    END IF;

    v_multiplier := 1;
    v_variant_stock := v_product_stock;
    IF v_variant_id IS NOT NULL THEN
      SELECT pv.price, pv.gst_rate, pv.base_unit_multiplier, pv.stock_quantity
      INTO v_default_price, v_gst_rate, v_multiplier, v_variant_stock
      FROM public.product_variants AS pv
      WHERE pv.id = v_variant_id
        AND pv.product_id = v_product_id
        AND pv.owner_id = p_owner_id
        AND pv.is_active
      FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'A selected product variant is no longer available';
      END IF;
    END IF;

    IF v_role = 'cashier'
      AND (v_product_stock < v_quantity * v_multiplier
        OR v_variant_stock < v_quantity) THEN
      RAISE EXCEPTION 'Insufficient stock; owner or manager approval is required';
    END IF;

    v_subtotal := v_subtotal + round(v_quantity * v_unit_price, 2);
  END LOOP;

  IF v_role = 'cashier' AND EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_items) AS item(value)
    JOIN public.products AS p
      ON p.id = (item.value->>'product_id')::uuid
      AND p.owner_id = p_owner_id
    LEFT JOIN public.product_variants AS pv
      ON pv.id = NULLIF(item.value->>'variant_id', '')::uuid
      AND pv.product_id = p.id
      AND pv.owner_id = p_owner_id
    GROUP BY p.id, p.stock_quantity
    HAVING sum(
      (item.value->>'quantity')::numeric * COALESCE(pv.base_unit_multiplier, 1)
    ) > p.stock_quantity
  ) THEN
    RAISE EXCEPTION 'Insufficient stock; owner or manager approval is required';
  END IF;

  IF v_discount > v_subtotal THEN
    RAISE EXCEPTION 'Discount cannot exceed the subtotal';
  END IF;

  IF COALESCE(p_gst_enabled, false) THEN
    FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) AS item(value)
    LOOP
      v_product_id := (v_item->>'product_id')::uuid;
      v_variant_id := NULLIF(v_item->>'variant_id', '')::uuid;
      v_quantity := (v_item->>'quantity')::numeric;
      v_unit_price := (v_item->>'unit_price')::numeric;
      v_line_total := round(v_quantity * v_unit_price, 2);
      v_line_discount := CASE
        WHEN v_subtotal = 0 THEN 0
        ELSE v_discount * v_line_total / v_subtotal
      END;

      IF v_variant_id IS NULL THEN
        SELECT p.gst_rate INTO v_gst_rate
        FROM public.products AS p
        WHERE p.id = v_product_id AND p.owner_id = p_owner_id;
      ELSE
        SELECT pv.gst_rate INTO v_gst_rate
        FROM public.product_variants AS pv
        WHERE pv.id = v_variant_id AND pv.owner_id = p_owner_id;
      END IF;
      v_tax := v_tax + round((v_line_total - v_line_discount) * COALESCE(v_gst_rate, 0) / 100, 2);
    END LOOP;
  END IF;

  v_total := round(v_subtotal - v_discount + v_tax, 2);

  FOR v_payment IN SELECT value FROM jsonb_array_elements(COALESCE(p_payments, '[]'::jsonb)) AS payment(value)
  LOOP
    v_method := CASE lower(btrim(v_payment->>'method'))
      WHEN 'cash' THEN 'Cash'
      WHEN 'upi' THEN 'UPI'
      WHEN 'card' THEN 'Card'
      WHEN 'bank transfer' THEN 'Bank Transfer'
      WHEN 'bank_transfer' THEN 'Bank Transfer'
      ELSE NULL
    END;
    IF v_method IS NULL THEN
      RAISE EXCEPTION 'Choose Cash, UPI, Card or Bank Transfer';
    END IF;
    IF v_payment->>'amount' IS NULL OR (v_payment->>'amount')::numeric <= 0
      OR (v_payment->>'amount')::numeric::text IN ('NaN', 'Infinity', '-Infinity') THEN
      RAISE EXCEPTION 'Payment amounts must be positive';
    END IF;
    v_paid := v_paid + (v_payment->>'amount')::numeric;
  END LOOP;
  IF v_paid > v_total THEN
    RAISE EXCEPTION 'Payments cannot exceed the bill total';
  END IF;

  IF COALESCE(v_customer_name, 'Walk-in customer') <> 'Walk-in customer' THEN
    IF v_customer_phone IS NOT NULL THEN
      SELECT c.id INTO v_customer_id
      FROM public.customers AS c
      WHERE c.owner_id = p_owner_id AND c.phone = v_customer_phone
      ORDER BY c.created_at
      LIMIT 1;
    ELSE
      SELECT c.id INTO v_customer_id
      FROM public.customers AS c
      WHERE c.owner_id = p_owner_id AND c.name = v_customer_name
      ORDER BY c.created_at
      LIMIT 1;
    END IF;
    IF v_customer_id IS NULL THEN
      INSERT INTO public.customers (owner_id, name, phone)
      VALUES (p_owner_id, v_customer_name, v_customer_phone)
      RETURNING id INTO v_customer_id;
    END IF;
  END IF;

  INSERT INTO public.invoice_sequences(owner_id, invoice_date, last_number)
  VALUES (p_owner_id, v_invoice_date, 1)
  ON CONFLICT (owner_id, invoice_date)
  DO UPDATE SET last_number = public.invoice_sequences.last_number + 1
  RETURNING last_number INTO v_sequence;

  SELECT COALESCE(NULLIF(ss.invoice_prefix, ''), 'FB')
  INTO v_method
  FROM public.shop_settings AS ss
  WHERE ss.owner_id = p_owner_id;
  IF NOT FOUND THEN
    v_method := 'FB';
  END IF;
  v_invoice_number := COALESCE(v_method, 'FB') || '-' ||
    to_char(v_invoice_date, 'YYYYMMDD') || '-' || lpad(v_sequence::text, 3, '0');

  INSERT INTO public.sales (
    owner_id, customer_id, invoice_number, subtotal, discount, tax_amount,
    total, status, gst_enabled, created_by
  )
  VALUES (
    p_owner_id, v_customer_id, v_invoice_number, v_subtotal, v_discount, v_tax,
    v_total, CASE WHEN v_paid >= v_total THEN 'paid' ELSE 'partially_paid' END,
    COALESCE(p_gst_enabled, false), v_actor
  )
  RETURNING id INTO v_sale_id;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) AS item(value)
  LOOP
    v_product_id := (v_item->>'product_id')::uuid;
    v_variant_id := NULLIF(v_item->>'variant_id', '')::uuid;
    v_quantity := (v_item->>'quantity')::numeric;
    v_unit_price := (v_item->>'unit_price')::numeric;
    v_line_total := round(v_quantity * v_unit_price, 2);
    v_reason := NULLIF(btrim(v_item->>'price_override_reason'), '');

    IF v_variant_id IS NULL THEN
      SELECT p.name, p.price, p.gst_rate INTO v_customer_name, v_default_price, v_gst_rate
      FROM public.products AS p WHERE p.id = v_product_id AND p.owner_id = p_owner_id;
      v_multiplier := 1;
    ELSE
      SELECT p.name || ' — ' || pv.variant_name, pv.price, pv.gst_rate, pv.base_unit_multiplier
      INTO v_customer_name, v_default_price, v_gst_rate, v_multiplier
      FROM public.product_variants AS pv
      JOIN public.products AS p ON p.id = pv.product_id AND p.owner_id = pv.owner_id
      WHERE pv.id = v_variant_id AND pv.owner_id = p_owner_id;
    END IF;

    SELECT p.stock_quantity INTO v_product_stock
    FROM public.products AS p
    WHERE p.id = v_product_id AND p.owner_id = p_owner_id;
    v_variant_stock := v_product_stock;
    IF v_variant_id IS NOT NULL THEN
      SELECT pv.stock_quantity INTO v_variant_stock
      FROM public.product_variants AS pv
      WHERE pv.id = v_variant_id AND pv.owner_id = p_owner_id;
    END IF;
    v_stock_approved := v_product_stock < v_quantity * v_multiplier
      OR v_variant_stock < v_quantity;

    INSERT INTO public.sale_items (
      owner_id, sale_id, product_id, item_name, quantity, unit_price,
      gst_rate, line_total, variant_id, original_unit_price,
      price_override_reason, price_override_by
    )
    VALUES (
      p_owner_id, v_sale_id, v_product_id, v_customer_name, v_quantity,
      v_unit_price, COALESCE(v_gst_rate, 0), v_line_total, v_variant_id,
      v_default_price, v_reason,
      CASE WHEN v_unit_price IS DISTINCT FROM v_default_price THEN v_actor ELSE NULL END
    )
    RETURNING id INTO v_item_id;

    IF v_unit_price IS DISTINCT FROM v_default_price THEN
      INSERT INTO public.price_override_audit (
        owner_id, sale_item_id, changed_by, original_unit_price,
        sale_unit_price, reason
      )
      VALUES (
        p_owner_id, v_item_id, v_actor, v_default_price, v_unit_price, v_reason
      );
    END IF;

    UPDATE public.products
    SET stock_quantity = stock_quantity - (v_quantity * v_multiplier),
        updated_at = now()
    WHERE id = v_product_id AND owner_id = p_owner_id;

    IF v_variant_id IS NOT NULL THEN
      UPDATE public.product_variants
      SET stock_quantity = stock_quantity - v_quantity,
          updated_at = now()
      WHERE id = v_variant_id AND owner_id = p_owner_id;
    END IF;

    INSERT INTO public.inventory_movements (
      owner_id, product_id, variant_id, source_sale_id,
      movement_kind, quantity_delta, reason, staff_id
    )
    VALUES (
      p_owner_id, v_product_id, v_variant_id, v_sale_id,
      'sale', -(v_quantity * v_multiplier),
      CASE WHEN v_stock_approved
        THEN 'Owner/manager approved sale with insufficient stock'
        ELSE 'Sale'
      END,
      v_actor
    );
  END LOOP;

  FOR v_payment IN SELECT value FROM jsonb_array_elements(COALESCE(p_payments, '[]'::jsonb)) AS payment(value)
  LOOP
    v_method := CASE lower(btrim(v_payment->>'method'))
      WHEN 'cash' THEN 'Cash'
      WHEN 'upi' THEN 'UPI'
      WHEN 'card' THEN 'Card'
      WHEN 'bank transfer' THEN 'Bank Transfer'
      WHEN 'bank_transfer' THEN 'Bank Transfer'
    END;
    INSERT INTO public.payments (
      owner_id, sale_id, payment_method, amount, notes
    )
    VALUES (
      p_owner_id, v_sale_id, v_method,
      (v_payment->>'amount')::numeric,
      NULLIF(btrim(v_payment->>'note'), '')
    );
  END LOOP;

  RETURN QUERY SELECT v_sale_id, v_invoice_number;
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_sale_payment(
  p_owner_id uuid,
  p_sale_id uuid,
  p_method text,
  p_amount numeric,
  p_note text DEFAULT NULL
)
RETURNS numeric
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := (SELECT auth.uid());
  v_total numeric;
  v_paid numeric;
  v_method text;
  v_balance numeric;
BEGIN
  IF v_actor IS NULL OR COALESCE(public.shop_role(p_owner_id), '') NOT IN ('owner', 'manager', 'cashier') THEN
    RAISE EXCEPTION 'You do not have access to this bakery';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0
    OR p_amount::text IN ('NaN', 'Infinity', '-Infinity') THEN
    RAISE EXCEPTION 'Payment must be greater than zero';
  END IF;
  v_method := CASE lower(btrim(p_method))
    WHEN 'cash' THEN 'Cash'
    WHEN 'upi' THEN 'UPI'
    WHEN 'card' THEN 'Card'
    WHEN 'bank transfer' THEN 'Bank Transfer'
    WHEN 'bank_transfer' THEN 'Bank Transfer'
    ELSE NULL
  END;
  IF v_method IS NULL THEN
    RAISE EXCEPTION 'Choose Cash, UPI, Card or Bank Transfer';
  END IF;

  SELECT s.total INTO v_total
  FROM public.sales AS s
  WHERE s.id = p_sale_id AND s.owner_id = p_owner_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Bill not found';
  END IF;

  SELECT COALESCE(sum(p.amount), 0) INTO v_paid
  FROM public.payments AS p
  WHERE p.sale_id = p_sale_id AND p.owner_id = p_owner_id;
  v_balance := round(v_total - v_paid, 2);
  IF p_amount > v_balance THEN
    RAISE EXCEPTION 'Payment cannot exceed the outstanding balance of %', v_balance;
  END IF;

  INSERT INTO public.payments(owner_id, sale_id, payment_method, amount, notes)
  VALUES (p_owner_id, p_sale_id, v_method, p_amount, NULLIF(btrim(p_note), ''));
  UPDATE public.sales
  SET status = CASE WHEN v_paid + p_amount >= v_total THEN 'paid' ELSE 'partially_paid' END
  WHERE id = p_sale_id AND owner_id = p_owner_id;

  RETURN round(v_balance - p_amount, 2);
END;
$function$;

CREATE OR REPLACE FUNCTION public.adjust_product_stock(
  p_owner_id uuid,
  p_product_id uuid,
  p_variant_id uuid,
  p_quantity_delta numeric,
  p_reason text
)
RETURNS numeric
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := (SELECT auth.uid());
  v_role text;
  v_multiplier numeric := 1;
  v_stock numeric;
  v_base_delta numeric;
BEGIN
  v_role := public.shop_role(p_owner_id);
  IF v_actor IS NULL OR COALESCE(v_role, '') NOT IN ('owner', 'manager') THEN
    RAISE EXCEPTION 'Only the owner or manager can adjust stock';
  END IF;
  IF p_quantity_delta IS NULL OR p_quantity_delta = 0
    OR p_quantity_delta::text IN ('NaN', 'Infinity', '-Infinity')
    OR NULLIF(btrim(p_reason), '') IS NULL THEN
    RAISE EXCEPTION 'Enter a non-zero stock change and a reason';
  END IF;

  IF p_variant_id IS NOT NULL THEN
    SELECT pv.base_unit_multiplier INTO v_multiplier
    FROM public.product_variants AS pv
    WHERE pv.id = p_variant_id
      AND pv.product_id = p_product_id
      AND pv.owner_id = p_owner_id
      AND pv.is_active
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Product variant not found';
    END IF;

    UPDATE public.product_variants
    SET stock_quantity = stock_quantity + p_quantity_delta,
        updated_at = now()
    WHERE id = p_variant_id
      AND owner_id = p_owner_id
      AND stock_quantity + p_quantity_delta >= 0
    RETURNING stock_quantity INTO v_stock;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Stock cannot be adjusted below zero';
    END IF;
  END IF;

  v_base_delta := p_quantity_delta * v_multiplier;
  UPDATE public.products
  SET stock_quantity = stock_quantity + v_base_delta,
      updated_at = now()
  WHERE id = p_product_id
    AND owner_id = p_owner_id
    AND stock_quantity + v_base_delta >= 0
  RETURNING stock_quantity INTO v_stock;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Stock cannot be adjusted below zero';
  END IF;

  INSERT INTO public.inventory_movements (
    owner_id, product_id, variant_id, movement_kind,
    quantity_delta, reason, staff_id
  )
  VALUES (
    p_owner_id, p_product_id, p_variant_id, 'adjustment',
    v_base_delta, btrim(p_reason), v_actor
  );
  RETURN v_stock;
END;
$function$;

CREATE OR REPLACE FUNCTION public.save_shop_settings(
  p_owner_id uuid,
  p_shop_name text,
  p_address text,
  p_phone text,
  p_email text,
  p_gst_number text,
  p_invoice_prefix text,
  p_gst_enabled boolean,
  p_upi_id text,
  p_invoice_footer text,
  p_invoice_accent text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_role text := public.shop_role(p_owner_id);
BEGIN
  IF (SELECT auth.uid()) IS NULL OR COALESCE(v_role, '') NOT IN ('owner', 'manager') THEN
    RAISE EXCEPTION 'Only the owner or manager can change bakery settings';
  END IF;
  IF NULLIF(btrim(p_invoice_prefix), '') IS NOT NULL
    AND btrim(p_invoice_prefix) !~ '^[A-Za-z0-9-]{1,12}$' THEN
    RAISE EXCEPTION 'Invoice prefix must be 1-12 letters, numbers, or hyphens';
  END IF;
  IF p_invoice_accent !~ '^#[0-9A-Fa-f]{6}$' THEN
    RAISE EXCEPTION 'Invoice accent must be a six-digit hex color';
  END IF;

  INSERT INTO public.shop_settings (
    owner_id, shop_name, address, phone, email, gst_number,
    invoice_prefix, gst_enabled, upi_id, invoice_footer,
    invoice_accent, updated_at
  )
  VALUES (
    p_owner_id, NULLIF(btrim(p_shop_name), ''), NULLIF(btrim(p_address), ''),
    NULLIF(btrim(p_phone), ''), NULLIF(btrim(p_email), ''),
    NULLIF(btrim(p_gst_number), ''), COALESCE(NULLIF(btrim(p_invoice_prefix), ''), 'FB'),
    COALESCE(p_gst_enabled, false), NULLIF(btrim(p_upi_id), ''),
    COALESCE(p_invoice_footer, 'Thank you for shopping with us!'),
    p_invoice_accent, now()
  )
  ON CONFLICT (owner_id) DO UPDATE SET
    shop_name = EXCLUDED.shop_name,
    address = EXCLUDED.address,
    phone = EXCLUDED.phone,
    email = EXCLUDED.email,
    gst_number = EXCLUDED.gst_number,
    invoice_prefix = EXCLUDED.invoice_prefix,
    gst_enabled = EXCLUDED.gst_enabled,
    upi_id = EXCLUDED.upi_id,
    invoice_footer = EXCLUDED.invoice_footer,
    invoice_accent = EXCLUDED.invoice_accent,
    updated_at = now();
END;
$function$;

REVOKE ALL ON FUNCTION public.create_sale(uuid, text, text, jsonb, numeric, boolean, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_sale_payment(uuid, uuid, text, numeric, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.adjust_product_stock(uuid, uuid, uuid, numeric, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.save_shop_settings(uuid, text, text, text, text, text, text, boolean, text, text, text) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.create_sale(uuid, text, text, jsonb, numeric, boolean, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_sale_payment(uuid, uuid, text, numeric, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.adjust_product_stock(uuid, uuid, uuid, numeric, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_shop_settings(uuid, text, text, text, text, text, text, boolean, text, text, text) TO authenticated;

COMMIT;
