-- Verification-selfies storage bucket (idempotent)
INSERT INTO storage.buckets (id, name, public)
VALUES ('verification-selfies', 'verification-selfies', false)
ON CONFLICT (id) DO NOTHING;

-- Drop-then-create storage policies (idempotent approach)
DROP POLICY IF EXISTS "upload_own_selfie" ON storage.objects;
CREATE POLICY "upload_own_selfie" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'verification-selfies' AND (storage.foldername(name))[1] = auth.uid()::text);

DROP POLICY IF EXISTS "read_own_selfie" ON storage.objects;
CREATE POLICY "read_own_selfie" ON storage.objects
  FOR SELECT TO authenticated
  USING (bucket_id = 'verification-selfies' AND (storage.foldername(name))[1] = auth.uid()::text);

DROP POLICY IF EXISTS "admin_read_selfies" ON storage.objects;
CREATE POLICY "admin_read_selfies" ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id = 'verification-selfies' AND
    EXISTS (SELECT 1 FROM public.profiles WHERE user_id = auth.uid() AND is_admin = TRUE)
  );
