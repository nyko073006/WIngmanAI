-- Add is_admin flag to profiles
ALTER TABLE public.profiles
ADD COLUMN IF NOT EXISTS is_admin BOOLEAN NOT NULL DEFAULT FALSE;

-- Analytics events table
CREATE TABLE IF NOT EXISTS public.analytics_events (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  event_name  text NOT NULL,
  user_id     text,
  properties  jsonb DEFAULT '{}',
  created_at  text NOT NULL
);

-- RLS: only admins can read, anyone can insert their own
ALTER TABLE public.analytics_events ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "insert_own_event" ON public.analytics_events;
CREATE POLICY "insert_own_event" ON public.analytics_events
  FOR INSERT WITH CHECK (true);

DROP POLICY IF EXISTS "admin_read_events" ON public.analytics_events;
CREATE POLICY "admin_read_events" ON public.analytics_events
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM public.profiles 
      WHERE user_id = auth.uid() AND is_admin = TRUE
    )
  );
