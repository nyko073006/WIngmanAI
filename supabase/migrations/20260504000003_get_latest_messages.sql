-- Optimized RPC to get the single latest message for a set of matches
CREATE OR REPLACE FUNCTION public.get_latest_messages(p_match_ids UUID[])
RETURNS TABLE (
  match_id UUID,
  text TEXT,
  created_at TIMESTAMPTZ,
  sender_id UUID
)
LANGUAGE sql STABLE SECURITY DEFINER AS $$
  SELECT DISTINCT ON (m.match_id)
    m.match_id,
    m.text,
    m.created_at,
    m.sender_id
  FROM public.messages m
  WHERE m.match_id = ANY(p_match_ids)
  ORDER BY m.match_id, m.created_at DESC;
$$;
