REVOKE EXECUTE ON FUNCTION public.create_task_with_event(jsonb), public.update_task_with_events(jsonb) FROM service_role;

CREATE FUNCTION aevum_task_rpc.write_task(p_agent_id uuid, p_secret text, p_action text, p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
  actor_name text;
  target_task uuid;
  task public.tasks;
  target_project uuid;
  target_department uuid;
  fields jsonb;
  additions jsonb;
  removals jsonb;
  edit_dependencies boolean;
  may_update boolean;
BEGIN
  SELECT a.workspace_id, a.name INTO target_workspace, actor_name
    FROM aevum_private.task_agent(p_agent_id, p_secret) AS a;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object' OR p_action IS NULL
    OR p_action NOT IN ('create', 'assign', 'update') THEN RAISE SQLSTATE '22023'; END IF;
  p_input := p_input || jsonb_build_object('workspace_id', target_workspace, 'actor_type', 'agent',
    'actor_id', p_agent_id, 'actor_label', actor_name, 'source', 'mcp');

  IF p_action IN ('create', 'assign') THEN
    target_project := (p_input->>'project_id')::uuid;
    target_department := (p_input->>'department_id')::uuid;
    IF NOT aevum_private.can_use_task_scope(p_agent_id, target_workspace, target_project, target_department, p_action)
      OR (target_department IS NULL AND (p_action = 'assign' OR EXISTS (
        SELECT FROM public.app_settings AS s WHERE s.workspace_id = target_workspace AND s.department_required)))
    THEN RAISE insufficient_privilege; END IF;
    PERFORM aevum_private.check_task_blockers(p_agent_id, target_workspace, target_project, p_input->'blocked_by');
    RETURN to_jsonb(aevum_private.create_task_with_event(p_input ||
      jsonb_build_object('created_by_type','agent','created_by_id',p_agent_id)));
  END IF;

  target_task := (p_input->>'task_id')::uuid;
  fields := p_input->'fields';
  IF jsonb_typeof(fields) IS DISTINCT FROM 'object' OR (p_input->>'version') IS NULL THEN RAISE SQLSTATE '22023'; END IF;
  target_department := (fields->>'department_id')::uuid;
  additions := coalesce(p_input->'add_blocked_by', '[]'::jsonb);
  removals := coalesce(p_input->'remove_blocked_by', '[]'::jsonb);
  edit_dependencies := jsonb_array_length(additions) + jsonb_array_length(removals) > 0;
  IF edit_dependencies THEN
    -- Check and change the workspace graph in one serialized transaction.
    PERFORM pg_advisory_xact_lock(hashtextextended('aevum.task_dependencies:' || target_workspace::text, 0));
  END IF;
  SELECT t.* INTO task FROM public.tasks AS t WHERE t.id = target_task AND t.workspace_id = target_workspace FOR UPDATE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  may_update := aevum_private.can_use_task_scope(p_agent_id, target_workspace, task.project_id, task.department_id, 'update');
  IF (NOT may_update AND (edit_dependencies OR (fields - ARRAY['notes','status','session_id']) <> '{}'::jsonb
      OR NOT aevum_private.can_use_task_scope(p_agent_id, target_workspace, task.project_id, task.department_id, 'comment')))
    OR (fields ? 'department_id' AND NOT aevum_private.can_use_task_scope(p_agent_id, target_workspace, task.project_id, target_department, 'update'))
    OR (fields ? 'is_archived' AND NOT aevum_private.can_use_task_scope(p_agent_id, target_workspace, task.project_id, task.department_id, 'archive'))
  THEN RAISE insufficient_privilege; END IF;

  IF edit_dependencies THEN
    PERFORM aevum_private.check_task_blockers(p_agent_id, target_workspace, task.project_id, additions || removals);
    IF additions ? target_task::text THEN RAISE EXCEPTION 'dependency_cycle:Task cannot block itself'; END IF;
  END IF;
  task := aevum_private.update_task_with_events(p_input);
  IF edit_dependencies THEN
    PERFORM aevum_private.set_task_dependencies(p_input || jsonb_build_object('version', task.version));
    SELECT t.* INTO STRICT task FROM public.tasks AS t WHERE t.id = target_task;
  END IF;
  RETURN to_jsonb(task);
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.write_task(uuid,text,text,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.write_task(uuid,text,text,jsonb) TO aevum_task_reader;
NOTIFY pgrst, 'reload schema';
