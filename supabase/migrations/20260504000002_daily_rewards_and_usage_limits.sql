-- Add usage limits and daily rewards to Supabase

ALTER TABLE public.usage_counters
ADD COLUMN IF NOT EXISTS swipes_used INT NOT NULL DEFAULT 0,
ADD COLUMN IF NOT EXISTS rewinds_used INT NOT NULL DEFAULT 0,
ADD COLUMN IF NOT EXISTS superlikes_used INT NOT NULL DEFAULT 0,
ADD COLUMN IF NOT EXISTS bonus_swipes INT NOT NULL DEFAULT 0,
ADD COLUMN IF NOT EXISTS bonus_ai INT NOT NULL DEFAULT 0,
ADD COLUMN IF NOT EXISTS elite_superlike_last_used TIMESTAMPTZ;

ALTER TABLE public.profiles
ADD COLUMN IF NOT EXISTS daily_reward_streak INT NOT NULL DEFAULT 0,
ADD COLUMN IF NOT EXISTS daily_reward_last_claim DATE;

-- RPC to claim daily reward
CREATE OR REPLACE FUNCTION public.claim_daily_reward(
  p_ai_bonus INT,
  p_swipes_bonus INT,
  p_new_streak INT
) RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_user UUID := auth.uid();
  v_last_claim DATE;
BEGIN
  IF v_user IS NULL THEN RETURN FALSE; END IF;

  SELECT daily_reward_last_claim INTO v_last_claim FROM public.profiles WHERE user_id = v_user;
  
  -- Prevent double claim on the same day
  IF v_last_claim = current_date THEN RETURN FALSE; END IF;

  UPDATE public.profiles
  SET daily_reward_streak = p_new_streak,
      daily_reward_last_claim = current_date
  WHERE user_id = v_user;

  -- Add bonuses to today's usage_counters
  INSERT INTO public.usage_counters (user_id, date, bonus_ai, bonus_swipes)
  VALUES (v_user, current_date, p_ai_bonus, p_swipes_bonus)
  ON CONFLICT (user_id, date) DO UPDATE SET
    bonus_ai = usage_counters.bonus_ai + p_ai_bonus,
    bonus_swipes = usage_counters.bonus_swipes + p_swipes_bonus;

  RETURN TRUE;
END;
$$;

-- Function to get current limits
CREATE OR REPLACE FUNCTION public.get_usage_status()
RETURNS TABLE (
  ai_used INT, swipes_used INT, rewinds_used INT, superlikes_used INT,
  bonus_ai INT, bonus_swipes INT, elite_superlike_last_used TIMESTAMPTZ,
  daily_reward_streak INT, daily_reward_last_claim DATE
)
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT 
    COALESCE(uc.ai_used, 0),
    COALESCE(uc.swipes_used, 0),
    COALESCE(uc.rewinds_used, 0),
    COALESCE(uc.superlikes_used, 0),
    COALESCE(uc.bonus_ai, 0),
    COALESCE(uc.bonus_swipes, 0),
    uc.elite_superlike_last_used,
    p.daily_reward_streak,
    p.daily_reward_last_claim
  FROM public.profiles p
  LEFT JOIN public.usage_counters uc ON uc.user_id = p.user_id AND uc.date = current_date
  WHERE p.user_id = auth.uid();
$$;

-- RPCs for consuming limits
CREATE OR REPLACE FUNCTION public.consume_swipe(p_limit INT) RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_user UUID := auth.uid();
  v_used INT;
  v_bonus INT;
BEGIN
  IF v_user IS NULL THEN RETURN FALSE; END IF;
  
  INSERT INTO usage_counters(user_id, date) VALUES (v_user, current_date) ON CONFLICT DO NOTHING;
  
  SELECT swipes_used, bonus_swipes INTO v_used, v_bonus FROM usage_counters WHERE user_id = v_user AND date = current_date FOR UPDATE;
  
  IF v_used >= (p_limit + v_bonus) THEN RETURN FALSE; END IF;
  
  UPDATE usage_counters SET swipes_used = swipes_used + 1 WHERE user_id = v_user AND date = current_date;
  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.consume_rewind(p_limit INT) RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_user UUID := auth.uid();
  v_used INT;
BEGIN
  IF v_user IS NULL THEN RETURN FALSE; END IF;
  INSERT INTO usage_counters(user_id, date) VALUES (v_user, current_date) ON CONFLICT DO NOTHING;
  SELECT rewinds_used INTO v_used FROM usage_counters WHERE user_id = v_user AND date = current_date FOR UPDATE;
  IF v_used >= p_limit THEN RETURN FALSE; END IF;
  UPDATE usage_counters SET rewinds_used = rewinds_used + 1 WHERE user_id = v_user AND date = current_date;
  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.consume_superlike(p_limit INT, p_is_elite BOOLEAN) RETURNS BOOLEAN
LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE
  v_user UUID := auth.uid();
  v_used INT;
  v_last_elite TIMESTAMPTZ;
BEGIN
  IF v_user IS NULL THEN RETURN FALSE; END IF;
  INSERT INTO usage_counters(user_id, date) VALUES (v_user, current_date) ON CONFLICT DO NOTHING;
  
  IF p_is_elite THEN
    SELECT elite_superlike_last_used INTO v_last_elite FROM usage_counters WHERE user_id = v_user AND date = current_date FOR UPDATE;
    IF v_last_elite IS NOT NULL AND EXTRACT(EPOCH FROM (now() - v_last_elite)) < (12 * 3600) THEN
      RETURN FALSE;
    END IF;
    UPDATE usage_counters SET elite_superlike_last_used = now() WHERE user_id = v_user AND date = current_date;
    RETURN TRUE;
  ELSE
    SELECT superlikes_used INTO v_used FROM usage_counters WHERE user_id = v_user AND date = current_date FOR UPDATE;
    IF v_used >= p_limit THEN RETURN FALSE; END IF;
    UPDATE usage_counters SET superlikes_used = superlikes_used + 1 WHERE user_id = v_user AND date = current_date;
    RETURN TRUE;
  END IF;
END;
$$;
