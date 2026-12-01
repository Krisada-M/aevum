CREATE FUNCTION aevum_private.agent_key_matches(p_secret text, p_hash text)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE STRICT SET search_path = '' AS $$
DECLARE
  supplied bytea;
  stored bytea;
  difference integer := 0;
BEGIN
  IF p_secret !~ '^[0-9a-f]{64}$' OR p_hash !~ '^[0-9a-f]{64}$' THEN RETURN false; END IF;
  supplied := sha256(convert_to(p_secret, 'UTF8'));
  stored := decode(p_hash, 'hex');
  -- Compare all digest bytes before branching, even when the first byte differs.
  FOR i IN 0..31 LOOP
    difference := difference | (get_byte(supplied, i) # get_byte(stored, i));
  END LOOP;
  RETURN difference = 0;
END;
$$;
REVOKE ALL ON FUNCTION aevum_private.agent_key_matches(text,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION aevum_private.task_agent(p_agent_id uuid, p_secret text)
RETURNS TABLE(workspace_id uuid, name text) LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT a.workspace_id, a.name FROM public.agent_keys AS a
  WHERE a.id = p_agent_id AND a.is_active AND aevum_private.agent_key_matches(p_secret, a.key_hash);
$$;

CREATE FUNCTION aevum_task_rpc.agent_context(p_agent_id uuid, p_secret text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
  context jsonb;
  permissions jsonb;
BEGIN
  SELECT a.workspace_id, jsonb_build_object('keyId', a.id, 'name', a.name, 'role', a.role,
    'isActive', a.is_active, 'specialPrompt', a.special_prompt, 'workspaceId', a.workspace_id,
    'projectId', a.project_id, 'departmentId', a.department_id)
    INTO target_workspace, context FROM public.agent_keys AS a
    WHERE a.id = p_agent_id AND aevum_private.agent_key_matches(p_secret, a.key_hash);
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF context->>'isActive' = 'false' THEN RETURN '{"isActive":false}'::jsonb; END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object('id', ap.id, 'projectId', p.id, 'projectSlug', p.slug,
    'projectName', p.name, 'departmentId', d.id, 'departmentSlug', d.slug, 'departmentName', d.name,
    'canRead', ap.can_read, 'canCreate', ap.can_create, 'canUpdate', ap.can_update, 'canAssign', ap.can_assign,
    'canComment', ap.can_comment, 'canArchive', ap.can_archive, 'isProjectArchived', p.is_archived,
    'isDepartmentArchived', d.is_archived) ORDER BY ap.id), '[]'::jsonb)
    INTO permissions FROM public.agent_permissions AS ap
    JOIN public.projects AS p ON p.id = ap.project_id AND p.workspace_id = target_workspace
    LEFT JOIN public.departments AS d ON d.id = ap.department_id AND d.workspace_id = target_workspace
    WHERE ap.agent_key_id = p_agent_id AND ap.workspace_id = target_workspace
      AND (ap.department_id IS NULL OR d.id IS NOT NULL);

  UPDATE public.agent_keys AS a SET last_used_at = now() WHERE a.id = p_agent_id AND a.is_active
    AND (a.last_used_at IS NULL OR a.last_used_at < now() - interval '1 minute')
    AND aevum_private.agent_key_matches(p_secret, a.key_hash);
  RETURN context || jsonb_build_object('permissions', permissions);
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.agent_context(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.agent_context(uuid,text) TO aevum_task_reader;
