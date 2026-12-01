ALTER FUNCTION public.increment_rate_limit(uuid) SET SCHEMA aevum_private;
ALTER FUNCTION public.increment_auth_rate_limit(text) SET SCHEMA aevum_private;
ALTER FUNCTION public.check_auth_rate_limit(text) SET SCHEMA aevum_private;
ALTER FUNCTION aevum_private.increment_rate_limit(uuid) SET search_path = pg_catalog, public, pg_temp;
ALTER FUNCTION aevum_private.increment_auth_rate_limit(text) SET search_path = pg_catalog, public, pg_temp;
ALTER FUNCTION aevum_private.check_auth_rate_limit(text) SET search_path = pg_catalog, public, pg_temp;
REVOKE ALL ON FUNCTION aevum_private.increment_rate_limit(uuid), aevum_private.increment_auth_rate_limit(text),
  aevum_private.check_auth_rate_limit(text) FROM PUBLIC, anon, authenticated, service_role, aevum_task_reader;

CREATE FUNCTION aevum_task_rpc.count_agent_request(p_agent_id uuid, p_secret text)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT EXISTS (SELECT FROM aevum_private.task_agent(p_agent_id, p_secret)) THEN RAISE insufficient_privilege; END IF;
  RETURN aevum_private.increment_rate_limit(p_agent_id);
END;
$$;

CREATE FUNCTION aevum_task_rpc.auth_failures(p_ip text, p_record boolean)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF p_ip IS NULL OR octet_length(p_ip) NOT BETWEEN 1 AND 64 OR p_record IS NULL THEN RAISE SQLSTATE '22023'; END IF;
  IF p_record THEN RETURN aevum_private.increment_auth_rate_limit(p_ip); END IF;
  RETURN aevum_private.check_auth_rate_limit(p_ip);
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.count_agent_request(uuid,text), aevum_task_rpc.auth_failures(text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.count_agent_request(uuid,text), aevum_task_rpc.auth_failures(text,boolean)
  TO aevum_task_reader;
NOTIFY pgrst, 'reload schema';
