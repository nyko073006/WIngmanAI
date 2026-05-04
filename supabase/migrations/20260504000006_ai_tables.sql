-- Fix ai_events RLS (user_id is uuid, not text)
DO $$ BEGIN
  ALTER TABLE public.ai_events ENABLE ROW LEVEL SECURITY;
EXCEPTION WHEN OTHERS THEN NULL; END $$;
DROP POLICY IF EXISTS "users_own_events" ON public.ai_events;
CREATE POLICY "users_own_events" ON public.ai_events
  FOR ALL USING (user_id::text = auth.uid()::text);

-- AI memory tables
CREATE TABLE IF NOT EXISTS public.ai_user_memory_facts (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  category    text NOT NULL,
  key         text NOT NULL,
  value_json  jsonb,
  confidence  float DEFAULT 0.5,
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, category, key)
);
ALTER TABLE public.ai_user_memory_facts ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "own_facts" ON public.ai_user_memory_facts;
CREATE POLICY "own_facts" ON public.ai_user_memory_facts FOR ALL USING (user_id = auth.uid());

CREATE TABLE IF NOT EXISTS public.ai_user_memory_notes (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id          uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  note_type        text NOT NULL DEFAULT 'general',
  content          text NOT NULL,
  importance_score float DEFAULT 0.5,
  created_at       timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.ai_user_memory_notes ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "own_notes" ON public.ai_user_memory_notes;
CREATE POLICY "own_notes" ON public.ai_user_memory_notes FOR ALL USING (user_id = auth.uid());

CREATE TABLE IF NOT EXISTS public.ai_global_memory_docs (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  doc_type   text NOT NULL,
  title      text NOT NULL,
  content    text NOT NULL,
  is_active  boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.ai_global_memory_docs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "read_active_docs" ON public.ai_global_memory_docs;
CREATE POLICY "read_active_docs" ON public.ai_global_memory_docs FOR SELECT USING (is_active = true);

CREATE TABLE IF NOT EXISTS public.ai_conversation_state (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id                uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  conversation_id        text NOT NULL,
  rolling_summary        text,
  latest_goal            text,
  latest_emotional_state text,
  last_ai_strategy       text,
  updated_at             timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, conversation_id)
);
ALTER TABLE public.ai_conversation_state ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "own_conv_state" ON public.ai_conversation_state;
CREATE POLICY "own_conv_state" ON public.ai_conversation_state FOR ALL USING (user_id = auth.uid());

-- consume_ai_credit: called by ai-router (passes user.id as uuid)
CREATE OR REPLACE FUNCTION public.consume_ai_credit(p_user_id uuid DEFAULT NULL, p_limit int DEFAULT 20)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_uid  uuid := COALESCE(p_user_id, auth.uid());
  v_used INT; v_bonus INT;
BEGIN
  IF v_uid IS NULL THEN RETURN TRUE; END IF;
  INSERT INTO usage_counters(user_id, date) VALUES (v_uid, current_date) ON CONFLICT DO NOTHING;
  SELECT ai_used, COALESCE(bonus_ai, 0) INTO v_used, v_bonus
    FROM usage_counters WHERE user_id = v_uid AND date = current_date FOR UPDATE;
  IF v_used >= (p_limit + v_bonus) THEN RETURN FALSE; END IF;
  UPDATE usage_counters SET ai_used = ai_used + 1 WHERE user_id = v_uid AND date = current_date;
  RETURN TRUE;
END;
$$;
