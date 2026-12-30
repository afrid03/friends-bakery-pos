BEGIN;

REVOKE ALL ON FUNCTION public.create_sale(uuid, text, text, jsonb, numeric, boolean, jsonb)
  FROM PUBLIC, anon, authenticated;

COMMIT;
