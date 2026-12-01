ALTER FUNCTION public.set_task_dependencies(jsonb) SET SCHEMA aevum_private;
REVOKE ALL ON FUNCTION aevum_private.set_task_dependencies(jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION aevum_private.can_use_task_scope(p_actor uuid, p_workspace uuid, p_project uuid, p_department uuid, p_action text)
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT FROM public.agent_keys AS a
    JOIN public.agent_permissions AS ap ON ap.agent_key_id = a.id AND ap.workspace_id = a.workspace_id
    JOIN public.projects AS p ON p.id = ap.project_id AND p.workspace_id = a.workspace_id AND NOT p.is_archived
    WHERE a.id = p_actor AND a.is_active AND a.workspace_id = p_workspace AND p.id = p_project
      AND (a.project_id IS NULL OR a.project_id = p.id)
      AND (a.department_id IS NULL OR a.department_id = p_department)
      AND (ap.department_id IS NULL OR ap.department_id = p_department)
      AND (p_department IS NULL OR EXISTS (SELECT FROM public.departments AS d
        WHERE d.id = p_department AND d.workspace_id = p_workspace AND NOT d.is_archived))
      AND CASE p_action WHEN 'read' THEN ap.can_read WHEN 'create' THEN ap.can_create
        WHEN 'update' THEN ap.can_update WHEN 'archive' THEN ap.can_archive WHEN 'assign' THEN ap.can_assign
        WHEN 'comment' THEN ap.can_comment ELSE false END
  );
$$;

CREATE FUNCTION aevum_private.check_task_blockers(p_actor uuid, p_workspace uuid, p_project uuid, p_ids jsonb)
RETURNS void LANGUAGE plpgsql STABLE SET search_path = '' AS $$
BEGIN
  IF EXISTS (
    SELECT FROM jsonb_array_elements_text(p_ids) AS requested(id)
    WHERE NOT EXISTS (SELECT FROM public.tasks AS t
      WHERE t.id = requested.id::uuid AND t.workspace_id = p_workspace AND t.project_id = p_project
        AND (p_actor IS NULL OR aevum_private.can_use_task_scope(p_actor, p_workspace, p_project, t.department_id, 'read')))
  ) THEN
    RAISE EXCEPTION 'dependency_not_found:Blocker is not accessible';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_task_with_event(p_payload jsonb)
RETURNS public.tasks LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid := (p_payload->>'workspace_id')::uuid;
  target_project uuid := (p_payload->>'project_id')::uuid;
  blockers jsonb := p_payload->'blocked_by';
BEGIN
  IF aevum_private.can_write_human_task(target_workspace, p_payload) IS DISTINCT FROM true
    OR p_payload->>'created_by_type' IS DISTINCT FROM 'human'
    OR p_payload->>'created_by_id' IS DISTINCT FROM auth.uid()::text THEN RAISE insufficient_privilege; END IF;
  IF jsonb_array_length(blockers) > 0 THEN
    PERFORM aevum_private.check_task_blockers(NULL, target_workspace, target_project, blockers);
  END IF;
  p_payload := p_payload || jsonb_build_object('actor_label', auth.uid()::text);
  RETURN aevum_private.create_task_with_event(p_payload);
END;
$$;

CREATE OR REPLACE FUNCTION public.update_task_with_events(p_payload jsonb)
RETURNS public.tasks LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
  target_department uuid := (p_payload#>>'{fields,department_id}')::uuid;
BEGIN
  SELECT t.workspace_id INTO target_workspace FROM public.tasks AS t
    WHERE t.id = (p_payload->>'task_id')::uuid FOR UPDATE;
  IF NOT FOUND OR aevum_private.can_write_human_task(target_workspace, p_payload) IS DISTINCT FROM true
    OR (target_department IS NOT NULL AND NOT EXISTS (SELECT FROM public.departments AS d
      WHERE d.id = target_department AND d.workspace_id = target_workspace AND NOT d.is_archived))
    OR coalesce(jsonb_array_length(p_payload->'add_blocked_by'), 0) + coalesce(jsonb_array_length(p_payload->'remove_blocked_by'), 0) > 0
  THEN RAISE insufficient_privilege; END IF;
  RETURN aevum_private.update_task_with_events(p_payload || jsonb_build_object('actor_label', auth.uid()::text));
END;
$$;

REVOKE ALL ON FUNCTION aevum_private.can_use_task_scope(uuid,uuid,uuid,uuid,text),
  aevum_private.check_task_blockers(uuid,uuid,uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
NOTIFY pgrst, 'reload schema';
