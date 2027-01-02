BEGIN;

GRANT UPDATE (name, phone, address, loyalty_points)
  ON TABLE public.customers
  TO authenticated;

COMMIT;
