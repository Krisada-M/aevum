CREATE ROLE aevum_task_reader NOLOGIN NOINHERIT NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE NOREPLICATION;
GRANT aevum_task_reader TO CURRENT_USER WITH SET TRUE, INHERIT FALSE;
ALTER ROLE aevum_task_reader SET statement_timeout = '5s';
CREATE SCHEMA aevum_task_rpc;
REVOKE ALL ON SCHEMA aevum_task_rpc FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA aevum_task_rpc TO aevum_task_reader;

-- Some inherited privileged functions have public EXECUTE. Deny schema access to the task role.
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role, authenticator, supabase_auth_admin, supabase_storage_admin;
REVOKE ALL ON SCHEMA public FROM PUBLIC;

CREATE FUNCTION aevum_private.task_agent(p_agent_id uuid, p_secret text)
RETURNS TABLE(workspace_id uuid, name text) LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT a.workspace_id, a.name FROM public.agent_keys AS a
  WHERE a.id = p_agent_id AND a.is_active AND p_secret ~ '^[0-9a-f]{64}$'
    AND a.key_hash = encode(sha256(convert_to(p_secret, 'UTF8')), 'hex');
$$;
REVOKE ALL ON FUNCTION aevum_private.task_agent(uuid,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION aevum_task_rpc.list_tasks(p_agent_id uuid, p_secret text, p_filters jsonb)
RETURNS SETOF jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
BEGIN
  SELECT a.workspace_id INTO target_workspace FROM aevum_private.task_agent(p_agent_id, p_secret) AS a;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF jsonb_typeof(p_filters) IS DISTINCT FROM 'object' THEN RAISE SQLSTATE '22023'; END IF;

  RETURN QUERY SELECT value FROM aevum_private.agent_tasks_page(
    p_agent_id, (p_filters->>'project_id')::uuid, target_workspace, (p_filters->>'department_id')::uuid,
    (p_filters->>'status')::public.status, (p_filters->>'priority')::public.priority,
    (p_filters->>'updated_after')::timestamptz, (p_filters->>'cursor_created_at')::timestamptz,
    (p_filters->>'cursor_id')::uuid, least(greatest(coalesce((p_filters->>'limit')::integer, 20), 1), 50),
    p_filters->>'search', coalesce((p_filters->>'include_archived')::boolean, false)
  ) AS result(value);
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.list_tasks(uuid,text,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.list_tasks(uuid,text,jsonb) TO aevum_task_reader;
