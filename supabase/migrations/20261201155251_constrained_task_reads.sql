ALTER FUNCTION public.get_top_tasks(uuid,uuid,uuid,text,integer) SET search_path = pg_catalog, public, pg_temp;
REVOKE EXECUTE ON FUNCTION public.get_top_tasks(uuid,uuid,uuid,text,integer) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_top_tasks(uuid,uuid,uuid,text,integer) TO authenticated;

CREATE FUNCTION aevum_task_rpc.top_tasks(p_agent_id uuid, p_secret text, p_filters jsonb)
RETURNS SETOF jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
  target_project uuid := (p_filters->>'project_id')::uuid;
  target_department uuid := (p_filters->>'department_id')::uuid;
BEGIN
  SELECT a.workspace_id INTO target_workspace FROM aevum_private.task_agent(p_agent_id, p_secret) AS a;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF jsonb_typeof(p_filters) IS DISTINCT FROM 'object' THEN RAISE SQLSTATE '22023'; END IF;
  IF NOT aevum_private.can_use_task_scope(p_agent_id, target_workspace, target_project, target_department, 'read') THEN RETURN; END IF;
  RETURN QUERY SELECT to_jsonb(t) FROM public.get_top_tasks(target_workspace, target_project, target_department,
    p_filters->>'status', least(greatest(coalesce((p_filters->>'limit')::integer, 10), 1), 25)) AS t;
END;
$$;

CREATE FUNCTION aevum_task_rpc.task_for_update(p_agent_id uuid, p_secret text, p_task_id uuid)
RETURNS TABLE(project_id uuid, department_id uuid, version integer) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
BEGIN
  SELECT a.workspace_id INTO target_workspace FROM aevum_private.task_agent(p_agent_id, p_secret) AS a;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  RETURN QUERY SELECT t.project_id, t.department_id, t.version FROM public.tasks AS t
    WHERE t.id = p_task_id AND t.workspace_id = target_workspace
      AND (aevum_private.can_use_task_scope(p_agent_id, t.workspace_id, t.project_id, t.department_id, 'read')
        OR aevum_private.can_use_task_scope(p_agent_id, t.workspace_id, t.project_id, t.department_id, 'update')
        OR aevum_private.can_use_task_scope(p_agent_id, t.workspace_id, t.project_id, t.department_id, 'comment'));
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.top_tasks(uuid,text,jsonb), aevum_task_rpc.task_for_update(uuid,text,uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.top_tasks(uuid,text,jsonb), aevum_task_rpc.task_for_update(uuid,text,uuid)
  TO aevum_task_reader;
NOTIFY pgrst, 'reload schema';
