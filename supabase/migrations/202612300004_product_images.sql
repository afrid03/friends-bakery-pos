BEGIN;

ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS image_path text;

GRANT UPDATE (image_path) ON public.products TO authenticated;

INSERT INTO storage.buckets (
  id, name, public, file_size_limit, allowed_mime_types
)
VALUES (
  'bakery-product-images',
  'bakery-product-images',
  true,
  5242880,
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "Bakery managers can upload product images" ON storage.objects;
CREATE POLICY "Bakery managers can upload product images"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'bakery-product-images'
    AND public.shop_role((storage.foldername(name))[1]::uuid) IN ('owner', 'manager')
  );

DROP POLICY IF EXISTS "Bakery managers can replace product images" ON storage.objects;
CREATE POLICY "Bakery managers can replace product images"
  ON storage.objects FOR UPDATE TO authenticated
  USING (
    bucket_id = 'bakery-product-images'
    AND public.shop_role((storage.foldername(name))[1]::uuid) IN ('owner', 'manager')
  )
  WITH CHECK (
    bucket_id = 'bakery-product-images'
    AND public.shop_role((storage.foldername(name))[1]::uuid) IN ('owner', 'manager')
  );

DROP POLICY IF EXISTS "Bakery managers can remove product images" ON storage.objects;
CREATE POLICY "Bakery managers can remove product images"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'bakery-product-images'
    AND public.shop_role((storage.foldername(name))[1]::uuid) IN ('owner', 'manager')
  );

COMMIT;
