CREATE FUNCTION aevum_task_rpc.memory(p_agent_id uuid, p_secret text, p_action text, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT EXISTS (SELECT FROM aevum_private.task_agent(p_agent_id, p_secret)) THEN RAISE insufficient_privilege; END IF;
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' THEN RAISE SQLSTATE '22023'; END IF;
  CASE p_action
    WHEN 'get' THEN RETURN public.aevum_memory_get(p_agent_id, (p_input->>'id')::uuid, (p_input->>'version')::integer);
    WHEN 'list' THEN RETURN public.aevum_memory_list(p_agent_id, (p_input->>'project_id')::uuid,
      (p_input->>'cursor')::uuid, coalesce((p_input->>'limit')::integer, 10));
    WHEN 'context' THEN RETURN public.aevum_context_load(p_agent_id, (p_input->>'project_id')::uuid);
    WHEN 'search' THEN RETURN public.aevum_memory_search(p_agent_id, p_input);
    WHEN 'store' THEN RETURN public.aevum_memory_store(p_agent_id, p_input);
    WHEN 'update' THEN RETURN public.aevum_memory_update(p_agent_id, p_input);
    WHEN 'forget' THEN RETURN public.aevum_memory_forget(p_agent_id, p_input);
    WHEN 'index' THEN RETURN public.aevum_memory_index(p_agent_id, p_input);
    ELSE RAISE SQLSTATE '22023';
  END CASE;
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.memory(uuid,text,text,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.memory(uuid,text,text,jsonb) TO aevum_task_reader;
REVOKE EXECUTE ON FUNCTION public.aevum_memory_store(uuid,jsonb), public.aevum_memory_get(uuid,uuid,integer),
  public.aevum_memory_list(uuid,uuid,uuid,integer), public.aevum_memory_update(uuid,jsonb),
  public.aevum_memory_forget(uuid,jsonb), public.aevum_memory_search(uuid,jsonb),
  public.aevum_memory_index(uuid,jsonb), public.aevum_context_load(uuid,uuid) FROM service_role;
NOTIFY pgrst, 'reload schema';
