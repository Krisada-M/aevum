CREATE FUNCTION aevum_task_rpc.manage_keys(p_actor uuid, p_secret text, p_action text, p_target uuid, p_fields jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  tenant uuid;
  actor_name text;
  target public.agent_keys;
  require_approval boolean;
  key_limit integer;
  page_limit integer;
  before_time timestamptz;
  page jsonb;
  next_active boolean;
  next_project uuid;
  next_department uuid;
BEGIN
  SELECT a.workspace_id INTO tenant FROM aevum_private.task_agent(p_actor,p_secret) AS a
    JOIN public.agent_keys AS k ON k.id=p_actor AND k.role='manager';
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF p_action IS NULL OR p_action NOT IN ('list','create','update','deactivate','rotate')
    OR jsonb_typeof(p_fields) IS DISTINCT FROM 'object' THEN RAISE SQLSTATE '22023'; END IF;

  IF p_action='list' THEN
    page_limit := least(greatest(coalesce((p_fields->>'limit')::integer,20),1),50);
    before_time := (p_fields->>'cursor')::timestamptz;
    SELECT coalesce(jsonb_agg(to_jsonb(k) ORDER BY k.created_at DESC,k.id DESC),'[]'::jsonb) INTO page
    FROM (SELECT id,name,role,key_prefix,is_active,special_prompt,created_at,last_used_at,created_by,project_id,department_id
      FROM public.agent_keys WHERE workspace_id=tenant AND (before_time IS NULL OR created_at<before_time)
      ORDER BY created_at DESC,id DESC LIMIT page_limit) AS k;
    IF jsonb_array_length(page)=page_limit THEN
      RETURN jsonb_build_object('keys',page,'next_cursor',page->-1->>'created_at');
    END IF;
    RETURN jsonb_build_object('keys',page);
  END IF;

  IF p_target IS NULL THEN RAISE SQLSTATE '22023'; END IF;
  -- Serialize issuance for each manager and use the same key lock order as grant changes.
  PERFORM FROM public.agent_keys AS k WHERE k.workspace_id=tenant AND k.id IN (p_actor,p_target)
    ORDER BY k.id FOR NO KEY UPDATE;
  SELECT a.name INTO actor_name FROM aevum_private.task_agent(p_actor,p_secret) AS a
    JOIN public.agent_keys AS k ON k.id=p_actor AND k.role='manager' AND a.workspace_id=tenant;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF p_actor=p_target THEN RAISE SQLSTATE 'P0001' USING MESSAGE='self_modification_denied'; END IF;
  IF p_action<>'create' THEN
    SELECT k.* INTO target FROM public.agent_keys AS k WHERE k.id=p_target AND k.workspace_id=tenant;
    IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  END IF;

  IF p_action IN ('create','rotate') AND (
    (p_fields->>'key_hash' ~ '^[0-9a-f]{64}$') IS DISTINCT FROM true
    OR (p_fields->>'key_prefix' ~ '^[0-9a-f]{8}$') IS DISTINCT FROM true) THEN RAISE SQLSTATE '22023'; END IF;

  IF p_action='rotate' THEN
    IF target.role<>'worker' THEN RAISE insufficient_privilege; END IF;
    PERFORM FROM public.agent_permissions AS g WHERE g.workspace_id=tenant AND g.agent_key_id IN (p_actor,p_target)
      ORDER BY g.id FOR SHARE;
    IF EXISTS (SELECT FROM public.agent_permissions AS g WHERE g.agent_key_id=p_target AND g.workspace_id=tenant
      AND NOT EXISTS (SELECT FROM public.agent_permissions AS m WHERE m.agent_key_id=p_actor AND m.workspace_id=tenant
        AND m.project_id=g.project_id AND (m.department_id IS NULL OR m.department_id=g.department_id)
        AND (m.can_read OR NOT g.can_read) AND (m.can_create OR NOT g.can_create) AND (m.can_update OR NOT g.can_update)
        AND (m.can_assign OR NOT g.can_assign) AND (m.can_comment OR NOT g.can_comment) AND (m.can_archive OR NOT g.can_archive))) THEN
      RAISE insufficient_privilege;
    END IF;
    UPDATE public.agent_keys SET key_hash=p_fields->>'key_hash',key_prefix=p_fields->>'key_prefix' WHERE id=p_target;
    INSERT INTO public.event_log(event_category,target_type,target_id,event_type,actor_type,actor_id,actor_label,source,workspace_id)
    VALUES ('admin','agent_key',p_target,'agent_key_rotated','agent',p_actor::text,actor_name,'mcp',tenant);
    RETURN jsonb_build_object('key_id',p_target);
  END IF;

  IF p_action='deactivate' THEN
    UPDATE public.agent_keys SET is_active=false WHERE id=p_target;
    INSERT INTO public.event_log(event_category,target_type,target_id,event_type,actor_type,actor_id,actor_label,source,workspace_id)
    VALUES ('admin','agent_key',p_target,'agent_key_deactivated','agent',p_actor::text,actor_name,'mcp',tenant);
    RETURN jsonb_build_object('id',p_target,'name',target.name,'role',target.role,'is_active',false);
  END IF;

  IF p_action='create' AND ((jsonb_typeof(p_fields->'name')='string') IS DISTINCT FROM true
      OR p_fields - ARRAY['name','special_prompt','project_id','department_id','key_hash','key_prefix'] <> '{}'::jsonb)
    OR p_action='update' AND (p_fields='{}'::jsonb
      OR p_fields - ARRAY['name','special_prompt','is_active','project_id','department_id'] <> '{}'::jsonb)
    OR p_fields ? 'name' AND (jsonb_typeof(p_fields->'name') <> 'string' OR btrim(p_fields->>'name') = '')
    OR p_fields ? 'special_prompt' AND jsonb_typeof(p_fields->'special_prompt') NOT IN ('string','null')
    OR p_fields ? 'is_active' AND jsonb_typeof(p_fields->'is_active') <> 'boolean' THEN
    RAISE SQLSTATE '22023';
  END IF;
  next_project := CASE WHEN p_fields ? 'project_id' THEN nullif(p_fields->>'project_id','')::uuid ELSE target.project_id END;
  next_department := CASE WHEN p_fields ? 'department_id' THEN nullif(p_fields->>'department_id','')::uuid
    WHEN p_fields ? 'project_id' AND next_project IS NULL THEN NULL ELSE target.department_id END;
  IF next_department IS NOT NULL AND next_project IS NULL THEN RAISE SQLSTATE '22023'; END IF;
  IF next_project IS NOT NULL AND NOT EXISTS (SELECT FROM public.projects WHERE id=next_project AND workspace_id=tenant)
    OR next_department IS NOT NULL AND NOT EXISTS (SELECT FROM public.departments WHERE id=next_department AND workspace_id=tenant) THEN
    RAISE insufficient_privilege;
  END IF;

  next_active := coalesce((p_fields->>'is_active')::boolean,target.is_active);
  IF p_action='create' OR (next_active AND NOT target.is_active) THEN
    SELECT s.require_human_approval_for_agent_keys,s.max_agent_keys_per_manager INTO require_approval,key_limit
    FROM public.app_settings AS s WHERE s.workspace_id=tenant FOR SHARE;
  END IF;
  IF p_action='create' THEN
    -- Preserve the MCP default when the setting is not configured.
    IF (SELECT count(*) FROM public.agent_keys AS k WHERE k.workspace_id=tenant AND k.created_by=p_actor::text)
      >= coalesce(key_limit,20) THEN RAISE SQLSTATE 'P0001' USING MESSAGE='key_quota_reached'; END IF;
    require_approval := coalesce(require_approval,false);
    INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,is_active,special_prompt,created_by,workspace_id,project_id,department_id)
      VALUES (p_target,btrim(p_fields->>'name'),'worker',p_fields->>'key_hash',p_fields->>'key_prefix',NOT require_approval,
        p_fields->>'special_prompt',p_actor::text,tenant,next_project,next_department) RETURNING * INTO target;
    INSERT INTO public.event_log(event_category,target_type,target_id,event_type,new_value,actor_type,actor_id,actor_label,source,workspace_id)
      VALUES ('admin','agent_key',p_target,CASE WHEN require_approval THEN 'agent_key.pending_approval' ELSE 'agent_key_created' END,
        jsonb_build_object('name',target.name,'role',target.role,'is_active',target.is_active),'agent',p_actor::text,actor_name,'mcp',tenant);
    RETURN jsonb_build_object('key_id',p_target,'name',target.name,'role',target.role,
      'is_active',target.is_active,'pending_approval',require_approval);
  END IF;
  IF require_approval THEN RAISE SQLSTATE 'P0001' USING MESSAGE='human_approval_required'; END IF;

  UPDATE public.agent_keys SET name=coalesce(btrim(p_fields->>'name'),target.name), is_active=next_active,
    special_prompt=CASE WHEN p_fields ? 'special_prompt' THEN p_fields->>'special_prompt' ELSE target.special_prompt END,
    project_id=next_project,department_id=next_department WHERE id=p_target RETURNING * INTO target;
  INSERT INTO public.event_log(event_category,target_type,target_id,event_type,new_value,actor_type,actor_id,actor_label,source,workspace_id)
    VALUES ('admin','agent_key',p_target,'agent_key_updated',p_fields,'agent',p_actor::text,actor_name,'mcp',tenant);
  RETURN jsonb_build_object('id',p_target,'name',target.name,'role',target.role,'key_prefix',target.key_prefix,
    'is_active',target.is_active,'special_prompt',target.special_prompt,'created_at',target.created_at,'last_used_at',target.last_used_at,
    'project_id',target.project_id,'department_id',target.department_id);
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.manage_keys(uuid,text,text,uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.manage_keys(uuid,text,text,uuid,jsonb) TO aevum_task_reader;
