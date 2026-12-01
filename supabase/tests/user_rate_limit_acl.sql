DO $$
DECLARE
  actor uuid := gen_random_uuid();
BEGIN
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.user_rate_limits'::regclass) THEN
    RAISE EXCEPTION 'Dashboard rate-limit counters do not have RLS';
  END IF;

  IF has_function_privilege('anon', 'public.increment_user_rate_limit(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Anonymous callers can increment dashboard rate limits';
  END IF;

  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub', actor::text, true);
    IF public.increment_user_rate_limit(actor) IS DISTINCT FROM 1
        OR public.increment_user_rate_limit(actor) IS DISTINCT FROM 2 THEN
      RAISE EXCEPTION 'A human user must be able to advance its own counter';
    END IF;

    IF public.increment_user_rate_limit(gen_random_uuid()) IS NOT NULL THEN
      RAISE EXCEPTION 'A human user can advance another user''s counter';
    END IF;

    BEGIN
      PERFORM request_count FROM public.user_rate_limits;
      RAISE EXCEPTION 'Human users can read dashboard counters directly';
    EXCEPTION WHEN insufficient_privilege THEN
      NULL;
    END;

    -- Roll back the accepted counter increments without masking test failures.
    RAISE SQLSTATE 'ZA001';
  EXCEPTION WHEN SQLSTATE 'ZA001' THEN
    NULL;
  END;
END;
$$;
