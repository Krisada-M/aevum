ALTER FUNCTION public.create_task_with_event(jsonb) SET SCHEMA aevum_private;
ALTER FUNCTION public.update_task_with_events(jsonb) SET SCHEMA aevum_private;
REVOKE ALL ON FUNCTION aevum_private.create_task_with_event(jsonb), aevum_private.update_task_with_events(jsonb)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION aevum_private.can_write_human_task(p_workspace uuid, p_input jsonb)
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT auth.uid() IS NOT NULL
    AND p_input->>'actor_id' = auth.uid()::text AND p_input->>'actor_type' = 'human'
    AND p_input->>'source' IN ('ui', 'api')
    AND EXISTS (SELECT FROM public.workspace_members AS m WHERE m.workspace_id = p_workspace AND m.user_id = auth.uid());
$$;

CREATE FUNCTION public.create_task_with_event(p_payload jsonb)
RETURNS public.tasks LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF auth.role() = 'service_role' THEN
    RETURN aevum_private.create_task_with_event(p_payload);
  END IF;
  IF aevum_private.can_write_human_task((p_payload->>'workspace_id')::uuid, p_payload) IS DISTINCT FROM true
      OR p_payload->>'created_by_type' IS DISTINCT FROM 'human'
      OR p_payload->>'created_by_id' IS DISTINCT FROM auth.uid()::text THEN RAISE insufficient_privilege; END IF;
  RETURN aevum_private.create_task_with_event(p_payload || jsonb_build_object('actor_label', auth.uid()::text));
END;
$$;

CREATE FUNCTION public.update_task_with_events(p_payload jsonb)
RETURNS public.tasks LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
  target_department uuid;
BEGIN
  IF auth.role() = 'service_role' THEN
    RETURN aevum_private.update_task_with_events(p_payload);
  END IF;
  SELECT t.workspace_id INTO target_workspace FROM public.tasks AS t WHERE t.id = (p_payload->>'task_id')::uuid FOR UPDATE;
  IF NOT FOUND OR aevum_private.can_write_human_task(target_workspace, p_payload) IS DISTINCT FROM true THEN
    RAISE insufficient_privilege;
  END IF;
  target_department := (p_payload#>>'{fields,department_id}')::uuid;
  IF target_department IS NOT NULL AND NOT EXISTS (SELECT FROM public.departments AS d WHERE d.id = target_department
    AND d.workspace_id = target_workspace AND NOT d.is_archived) THEN RAISE insufficient_privilege; END IF;
  RETURN aevum_private.update_task_with_events(p_payload || jsonb_build_object('actor_label', auth.uid()::text));
END;
$$;

REVOKE ALL ON FUNCTION public.create_task_with_event(jsonb), public.update_task_with_events(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_task_with_event(jsonb), public.update_task_with_events(jsonb) TO authenticated, service_role;
NOTIFY pgrst, 'reload schema';
