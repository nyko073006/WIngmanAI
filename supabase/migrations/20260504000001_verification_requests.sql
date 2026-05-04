-- Verification requests table
CREATE TABLE IF NOT EXISTS public.verification_requests (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  selfie_url    text NOT NULL,
  status        text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
  reviewer_note text,
  created_at    timestamptz NOT NULL DEFAULT now(),
  reviewed_at   timestamptz,
  UNIQUE(user_id)  -- one request per user at a time
);

-- RLS
ALTER TABLE public.verification_requests ENABLE ROW LEVEL SECURITY;

-- Users can see and insert their own request
CREATE POLICY "own_request" ON public.verification_requests
  FOR ALL USING (auth.uid() = user_id);

-- When approved, auto-set is_verified on profiles
CREATE OR REPLACE FUNCTION public.handle_verification_approval()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF NEW.status = 'approved' AND OLD.status != 'approved' THEN
    UPDATE public.profiles SET is_verified = true WHERE user_id = NEW.user_id;
  END IF;
  IF NEW.status = 'rejected' AND OLD.status != 'rejected' THEN
    UPDATE public.profiles SET is_verified = false WHERE user_id = NEW.user_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER on_verification_status_change
  AFTER UPDATE ON public.verification_requests
  FOR EACH ROW EXECUTE FUNCTION public.handle_verification_approval();
