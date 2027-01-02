BEGIN;

ALTER TABLE public.product_variants ENABLE ROW LEVEL SECURITY;

GRANT SELECT ON public.product_variants TO authenticated;
GRANT INSERT (
  owner_id, product_id, variant_name, sku, price, cost_price,
  stock_quantity, unit, gst_rate, is_active, base_unit_multiplier
) ON public.product_variants TO authenticated;

DROP POLICY IF EXISTS "Bakery members can view product variants"
  ON public.product_variants;
CREATE POLICY "Bakery members can view product variants"
  ON public.product_variants FOR SELECT TO authenticated
  USING (
    public.shop_role(owner_id) IN ('owner', 'manager', 'cashier')
  );

DROP POLICY IF EXISTS "Bakery managers can add product variants"
  ON public.product_variants;
CREATE POLICY "Bakery managers can add product variants"
  ON public.product_variants FOR INSERT TO authenticated
  WITH CHECK (
    public.shop_role(owner_id) IN ('owner', 'manager')
    AND EXISTS (
      SELECT 1
      FROM public.products AS p
      WHERE p.id = product_id
        AND p.owner_id = product_variants.owner_id
        AND p.is_active
    )
  );

DROP POLICY IF EXISTS "Bakery managers can edit product variants"
  ON public.product_variants;
CREATE POLICY "Bakery managers can edit product variants"
  ON public.product_variants FOR UPDATE TO authenticated
  USING (public.shop_role(owner_id) IN ('owner', 'manager'))
  WITH CHECK (
    public.shop_role(owner_id) IN ('owner', 'manager')
    AND EXISTS (
      SELECT 1
      FROM public.products AS p
      WHERE p.id = product_id
        AND p.owner_id = product_variants.owner_id
    )
  );

COMMIT;
