BEGIN;

REVOKE INSERT, UPDATE, DELETE ON public.sales FROM authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.sale_items FROM authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.payments FROM authenticated;
REVOKE UPDATE, DELETE ON public.products FROM authenticated;
REVOKE UPDATE, DELETE ON public.product_variants FROM authenticated;
REVOKE DELETE ON public.customers FROM authenticated;

GRANT SELECT ON public.shop_settings TO authenticated;

GRANT UPDATE (
  name, category, sku, price, cost_price, unit, gst_rate,
  is_active, low_stock_threshold, updated_at
) ON public.products TO authenticated;
GRANT UPDATE (
  variant_name, sku, price, cost_price, unit, gst_rate,
  is_active, base_unit_multiplier, updated_at
) ON public.product_variants TO authenticated;

COMMIT;
