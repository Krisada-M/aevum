-- Expose the workspace department setting with the verified context so no tool needs a separate settings read.
CREATE OR REPLACE FUNCTION aevum_task_rpc.agent_context(p_agent_id uuid, p_secret text)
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
  RETURN context || jsonb_build_object('permissions', permissions, 'departmentRequired',
    coalesce((SELECT s.department_required FROM public.app_settings AS s WHERE s.workspace_id = target_workspace), false));
END;
$$;

CREATE FUNCTION aevum_task_rpc.lookup_department(p_actor uuid, p_secret text, p_input text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  tenant uuid;
  result jsonb;
BEGIN
  SELECT a.workspace_id INTO tenant FROM aevum_private.task_agent(p_actor,p_secret) AS a;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  SELECT jsonb_build_object('id',d.id,'is_archived',d.is_archived) INTO result FROM public.departments AS d
    WHERE d.workspace_id=tenant AND CASE WHEN p_input ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      THEN d.id=p_input::uuid ELSE d.slug=p_input END;
  RETURN result;
END;
$$;

CREATE FUNCTION aevum_task_rpc.manage_webhooks(p_actor uuid, p_secret text, p_action text, p_target uuid, p_fields jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  tenant uuid;
  project uuid;
  result jsonb;
BEGIN
  SELECT a.workspace_id INTO tenant FROM aevum_private.task_agent(p_actor,p_secret) AS a
    JOIN public.agent_keys AS k ON k.id=p_actor AND k.role='manager';
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF p_action IS NULL OR p_action NOT IN ('list','create','delete') OR jsonb_typeof(p_fields) IS DISTINCT FROM 'object'
    OR (p_action='delete') <> (p_target IS NOT NULL) THEN
    RAISE SQLSTATE '22023';
  END IF;

  IF p_action='list' THEN
    SELECT jsonb_build_object('subscriptions',coalesce(jsonb_agg(jsonb_build_object('id',s.id,'project_id',s.project_id,
      'event_types',s.event_types,'url',s.url,'is_active',s.is_active,'created_at',s.created_at,'updated_at',s.updated_at)
      ORDER BY s.created_at DESC,s.id DESC),'[]'::jsonb)) INTO result
    FROM public.webhook_subscriptions AS s WHERE s.agent_key_id=p_actor AND s.workspace_id=tenant;
    RETURN result;
  END IF;

  IF p_action='delete' THEN
    DELETE FROM public.webhook_subscriptions AS s WHERE s.id=p_target AND s.agent_key_id=p_actor AND s.workspace_id=tenant;
    RETURN jsonb_build_object('deleted',p_target);
  END IF;

  IF p_fields - ARRAY['project_id','url','event_types','secret'] <> '{}'::jsonb
    OR (jsonb_typeof(p_fields->'project_id') = 'string') IS DISTINCT FROM true
    OR (jsonb_typeof(p_fields->'url') = 'string') IS DISTINCT FROM true
    OR (jsonb_typeof(p_fields->'secret') = 'string') IS DISTINCT FROM true
    OR (jsonb_typeof(p_fields->'event_types') = 'array') IS DISTINCT FROM true
    OR p_fields->>'url' !~ '^https://[^[:space:]]+$' OR length(p_fields->>'url') > 2048
    OR p_fields->>'secret' !~ '^[0-9a-f]{64}$'
    OR jsonb_array_length(p_fields->'event_types') NOT BETWEEN 1 AND 4
    OR EXISTS (SELECT FROM jsonb_array_elements(p_fields->'event_types') AS e(value)
      WHERE jsonb_typeof(e.value) <> 'string'
        OR e.value #>> '{}' NOT IN ('task.created','task.updated','task.completed','task.failed')) THEN
    RAISE SQLSTATE '22023';
  END IF;
  project := (p_fields->>'project_id')::uuid;
  IF NOT EXISTS (SELECT FROM public.agent_permissions AS g JOIN public.projects AS p ON p.id=g.project_id AND p.workspace_id=tenant
    WHERE g.agent_key_id=p_actor AND g.project_id=project AND g.workspace_id=tenant) THEN
    RAISE insufficient_privilege;
  END IF;

  INSERT INTO public.webhook_subscriptions AS s(agent_key_id,project_id,event_types,url,secret,is_active,workspace_id)
  VALUES (p_actor,project,ARRAY(SELECT DISTINCT e.value FROM jsonb_array_elements_text(p_fields->'event_types') AS e(value)),
    p_fields->>'url',p_fields->>'secret',true,tenant)
  RETURNING jsonb_build_object('id',s.id,'project_id',s.project_id,'event_types',s.event_types,'url',s.url,
    'is_active',s.is_active,'created_at',s.created_at) INTO result;
  RETURN result;
END;
$$;

CREATE FUNCTION aevum_task_rpc.discover_agents(p_actor uuid, p_secret text, p_project uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  tenant uuid;
BEGIN
  SELECT a.workspace_id INTO tenant FROM aevum_private.task_agent(p_actor,p_secret) AS a
    JOIN public.agent_keys AS k ON k.id=p_actor AND k.role='manager';
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF p_project IS NULL OR NOT EXISTS (SELECT FROM public.agent_permissions AS g
    JOIN public.projects AS p ON p.id=g.project_id AND p.workspace_id=tenant
    WHERE g.agent_key_id=p_actor AND g.project_id=p_project AND g.workspace_id=tenant) THEN
    RAISE insufficient_privilege;
  END IF;
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('id',k.id,'name',k.name,'role',k.role,'last_used_at',k.last_used_at,
    'capabilities',(SELECT jsonb_build_object('skills',c.skills,'description',c.description,'accepts_tasks',c.accepts_tasks)
      FROM public.agent_capabilities AS c WHERE c.agent_key_id=k.id AND c.workspace_id=tenant)) ORDER BY k.name,k.id),'[]'::jsonb)
    FROM public.agent_keys AS k WHERE k.workspace_id=tenant AND k.is_active
      AND EXISTS (SELECT FROM public.agent_permissions AS g WHERE g.agent_key_id=k.id AND g.project_id=p_project AND g.workspace_id=tenant));
END;
$$;

CREATE FUNCTION aevum_task_rpc.record_request(p_actor uuid, p_secret text, p_tool text, p_latency integer, p_status text, p_error text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  tenant uuid;
BEGIN
  SELECT a.workspace_id INTO tenant FROM aevum_private.task_agent(p_actor,p_secret) AS a;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF p_tool IS NULL OR length(p_tool) NOT BETWEEN 1 AND 200 OR p_status IS NULL OR p_status NOT IN ('ok','error')
    OR p_latency < 0 THEN
    RAISE SQLSTATE '22023';
  END IF;
  INSERT INTO public.request_log(agent_key_id,tool_name,latency_ms,status,error_code,workspace_id)
  VALUES (p_actor,p_tool,p_latency,p_status,left(p_error,500),tenant);
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.lookup_department(uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION aevum_task_rpc.manage_webhooks(uuid,text,text,uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION aevum_task_rpc.discover_agents(uuid,text,uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION aevum_task_rpc.record_request(uuid,text,text,integer,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.lookup_department(uuid,text,text) TO aevum_task_reader;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.manage_webhooks(uuid,text,text,uuid,jsonb) TO aevum_task_reader;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.discover_agents(uuid,text,uuid) TO aevum_task_reader;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.record_request(uuid,text,text,integer,text,text) TO aevum_task_reader;

NOTIFY pgrst, 'reload schema';
