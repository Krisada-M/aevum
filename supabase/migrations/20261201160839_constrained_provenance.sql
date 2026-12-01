CREATE FUNCTION aevum_task_rpc.provenance(p_agent_id uuid, p_secret text, p_filters jsonb)
RETURNS SETOF jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
  target_project uuid := (p_filters->>'project_id')::uuid;
  target_kind public.target_type := (p_filters->>'target_type')::public.target_type;
  target_category public.event_category := (p_filters->>'event_category')::public.event_category;
  before_time timestamptz := (p_filters->>'before_time')::timestamptz;
  before_id uuid := (p_filters->>'before_id')::uuid;
BEGIN
  SELECT a.workspace_id INTO target_workspace FROM aevum_private.task_agent(p_agent_id, p_secret) AS a
    JOIN public.agent_keys AS k ON k.id = p_agent_id AND k.role = 'manager';
  IF NOT FOUND OR NOT aevum_private.can_use_task_scope(p_agent_id, target_workspace, target_project, NULL, 'read') THEN
    RAISE insufficient_privilege;
  END IF;
  IF jsonb_typeof(p_filters) IS DISTINCT FROM 'object' OR (before_time IS NULL) <> (before_id IS NULL) THEN
    RAISE SQLSTATE '22023';
  END IF;
  RETURN QUERY
    WITH page AS MATERIALIZED (
      SELECT e.* FROM public.event_log AS e
      CROSS JOIN LATERAL (SELECT CASE e.event_type
        WHEN 'permission_granted' THEN e.new_value
        WHEN 'permission_revoked' THEN e.old_value
      END AS payload) AS grant_event
      WHERE e.workspace_id = target_workspace
        AND (target_category IS NULL OR e.event_category = target_category)
        AND (before_time IS NULL OR (e.created_at, e.id) < (before_time, before_id))
        AND (target_kind IS NULL AND e.target_type IN ('task','project') OR e.target_type = target_kind)
        AND CASE e.target_type
          WHEN 'task' THEN EXISTS (SELECT FROM public.tasks AS t WHERE t.id = e.target_id
            AND t.project_id = target_project AND t.workspace_id = target_workspace)
          WHEN 'project' THEN e.target_id = target_project
          WHEN 'department' THEN EXISTS (SELECT FROM public.agent_permissions AS ap
            WHERE ap.agent_key_id = p_agent_id AND ap.project_id = target_project
              AND ap.workspace_id = target_workspace AND ap.department_id = e.target_id)
          WHEN 'agent_key' THEN CASE
            -- Use the saved project, not the key's current memberships.
            WHEN e.event_type IN ('permission_granted','permission_revoked') THEN
              CASE
                WHEN jsonb_typeof(grant_event.payload) = 'object' THEN grant_event.payload
                WHEN jsonb_typeof(grant_event.payload) = 'string' AND pg_input_is_valid(grant_event.payload #>> '{}','jsonb')
                  THEN (grant_event.payload #>> '{}')::jsonb
              END ->> 'project_id' = target_project::text
            ELSE EXISTS (SELECT FROM public.agent_permissions AS ap
              WHERE ap.agent_key_id = e.target_id AND ap.project_id = target_project AND ap.workspace_id = target_workspace)
          END
          ELSE false END
      ORDER BY e.created_at DESC, e.id DESC
      LIMIT least(greatest(coalesce((p_filters->>'limit')::integer,20),1),50) + 1
    )
    SELECT to_jsonb(e) || CASE WHEN e.target_type = 'task' AND e.field_name = 'blocked_by' THEN jsonb_build_object(
      'old_value', (SELECT t.id FROM public.tasks AS t WHERE t.workspace_id = target_workspace AND t.project_id = target_project
        AND t.id = CASE WHEN pg_input_is_valid(e.old_value #>> '{}','uuid') THEN (e.old_value #>> '{}')::uuid END),
      'new_value', (SELECT t.id FROM public.tasks AS t WHERE t.workspace_id = target_workspace AND t.project_id = target_project
        AND t.id = CASE WHEN pg_input_is_valid(e.new_value #>> '{}','uuid') THEN (e.new_value #>> '{}')::uuid END))
      ELSE '{}'::jsonb END
    FROM page AS e ORDER BY e.created_at DESC, e.id DESC;
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.provenance(uuid,text,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.provenance(uuid,text,jsonb) TO aevum_task_reader;
