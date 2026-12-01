ALTER TABLE public.user_rate_limits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.user_rate_limits FROM PUBLIC, anon, authenticated;

-- The dashboard supplies the same user ID from its verified Supabase session.
CREATE OR REPLACE FUNCTION public.increment_user_rate_limit(p_user_id uuid)
RETURNS integer
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.user_rate_limits AS counter (user_id, window_start, request_count)
  SELECT p_user_id, date_trunc('minute', now()), 1
  WHERE p_user_id = (SELECT auth.uid())
  ON CONFLICT (user_id, window_start)
  DO UPDATE SET request_count = counter.request_count + 1
  RETURNING request_count;
$$;

REVOKE EXECUTE ON FUNCTION public.increment_user_rate_limit(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.increment_user_rate_limit(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';
