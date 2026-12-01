CREATE FUNCTION aevum_task_rpc.manage_grants(p_actor uuid, p_secret text, p_action text, p_target uuid, p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  tenant uuid;
  actor_name text;
  target_active boolean;
  requested record;
  existing public.agent_permissions;
  applied public.agent_permissions;
  result jsonb := '[]'::jsonb;
  warnings jsonb;
  scope jsonb;
BEGIN
  SELECT a.workspace_id INTO tenant FROM aevum_private.task_agent(p_actor,p_secret) AS a;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF p_action IS NULL OR p_action NOT IN ('list','grant','revoke') OR p_target IS NULL THEN RAISE SQLSTATE '22023'; END IF;

  -- Lock in key order so concurrent delegation and key revocation cannot split authorization from writes.
  PERFORM FROM public.agent_keys AS k WHERE k.workspace_id=tenant AND k.id IN (p_actor,p_target)
    ORDER BY k.id FOR NO KEY UPDATE;
  SELECT a.name INTO actor_name FROM aevum_private.task_agent(p_actor,p_secret) AS a
    JOIN public.agent_keys AS k ON k.id=p_actor AND k.role='manager' AND a.workspace_id=tenant;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  SELECT k.is_active INTO target_active FROM public.agent_keys AS k WHERE k.id=p_target AND k.workspace_id=tenant;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;

  IF p_action='list' THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',g.id,'project_id',g.project_id,
      'project_slug',p.slug,'project_name',p.name,'department_id',g.department_id,
      'department_slug',d.slug,'department_name',d.name,'can_read',g.can_read,'can_create',g.can_create,
      'can_update',g.can_update,'can_assign',g.can_assign,'can_comment',g.can_comment,'can_archive',g.can_archive)
      ORDER BY g.id),'[]'::jsonb) INTO result
    FROM public.agent_permissions AS g JOIN public.projects AS p ON p.id=g.project_id AND p.workspace_id=tenant
    LEFT JOIN public.departments AS d ON d.id=g.department_id AND d.workspace_id=tenant
    WHERE g.agent_key_id=p_target AND g.workspace_id=tenant
      AND (g.department_id IS NULL OR d.id IS NOT NULL)
      AND EXISTS (SELECT FROM public.agent_permissions AS m WHERE m.agent_key_id=p_actor AND m.workspace_id=tenant
        AND m.project_id=g.project_id AND (m.department_id IS NULL OR m.department_id=g.department_id));
    RETURN jsonb_build_object('key_id',p_target,'permissions',result);
  END IF;

  IF p_actor=p_target THEN RAISE SQLSTATE 'P0001' USING MESSAGE='self_modification_denied'; END IF;
  IF p_action='grant' AND NOT target_active THEN RAISE SQLSTATE 'P0001' USING MESSAGE='inactive_target'; END IF;
  IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' THEN RAISE SQLSTATE '22023'; END IF;
  IF jsonb_array_length(p_rows) NOT BETWEEN 1 AND 250 THEN RAISE SQLSTATE '22023'; END IF;
  IF EXISTS (SELECT FROM jsonb_to_recordset(p_rows) AS g(project_id uuid, department_id uuid)
    GROUP BY g.project_id,g.department_id HAVING count(*) > 1) THEN RAISE SQLSTATE '22023'; END IF;

  PERFORM FROM public.agent_permissions AS g WHERE g.workspace_id=tenant AND g.agent_key_id IN (p_actor,p_target)
    ORDER BY g.id FOR UPDATE;
  FOR requested IN SELECT * FROM jsonb_to_recordset(p_rows) AS g(project_id uuid, department_id uuid,
    can_read boolean,can_create boolean,can_update boolean,can_assign boolean,can_comment boolean,can_archive boolean) LOOP
    IF requested.project_id IS NULL THEN RAISE SQLSTATE '22023'; END IF;
    IF NOT EXISTS (SELECT FROM public.projects AS p WHERE p.id=requested.project_id AND p.workspace_id=tenant)
      OR (requested.department_id IS NOT NULL AND NOT EXISTS (SELECT FROM public.departments AS d
        WHERE d.id=requested.department_id AND d.workspace_id=tenant)) THEN RAISE insufficient_privilege; END IF;
    SELECT g.* INTO existing FROM public.agent_permissions AS g WHERE g.agent_key_id=p_target AND g.workspace_id=tenant
      AND g.project_id=requested.project_id AND g.department_id IS NOT DISTINCT FROM requested.department_id;
    IF NOT EXISTS (SELECT FROM public.agent_permissions AS m WHERE m.agent_key_id=p_actor AND m.workspace_id=tenant
      AND m.project_id=requested.project_id AND (m.department_id IS NULL OR m.department_id=requested.department_id)
      AND (m.can_read OR NOT (coalesce(existing.can_read,false) OR (p_action='grant' AND coalesce(requested.can_read,false))))
      AND (m.can_create OR NOT (coalesce(existing.can_create,false) OR (p_action='grant' AND coalesce(requested.can_create,false))))
      AND (m.can_update OR NOT (coalesce(existing.can_update,false) OR (p_action='grant' AND coalesce(requested.can_update,false))))
      AND (m.can_assign OR NOT (coalesce(existing.can_assign,false) OR (p_action='grant' AND coalesce(requested.can_assign,false))))
      AND (m.can_comment OR NOT (coalesce(existing.can_comment,false) OR (p_action='grant' AND coalesce(requested.can_comment,false))))
      AND (m.can_archive OR NOT (coalesce(existing.can_archive,false) OR (p_action='grant' AND coalesce(requested.can_archive,false))))) THEN
      RAISE insufficient_privilege;
    END IF;
    scope := jsonb_build_object('project_id',requested.project_id,'department_id',requested.department_id);
    IF p_action='revoke' THEN
      IF existing.id IS NULL THEN CONTINUE; END IF;
      DELETE FROM public.agent_permissions WHERE id=existing.id;
      INSERT INTO public.event_log(event_category,target_type,target_id,event_type,old_value,actor_type,actor_id,actor_label,source,workspace_id)
        VALUES ('admin','agent_key',p_target,'permission_revoked',scope,'agent',p_actor::text,actor_name,'mcp',tenant);
      result := result || jsonb_build_object('id',existing.id,'project_id',existing.project_id,'department_id',existing.department_id,
        'can_read',existing.can_read,'can_create',existing.can_create,'can_update',existing.can_update,
        'can_assign',existing.can_assign,'can_comment',existing.can_comment);
      CONTINUE;
    END IF;
    INSERT INTO public.agent_permissions(agent_key_id,project_id,department_id,workspace_id,can_read,can_create,can_update,can_assign,can_comment,can_archive)
    VALUES (p_target,requested.project_id,requested.department_id,tenant,coalesce(requested.can_read,false),
      coalesce(requested.can_create,false),coalesce(requested.can_update,false),coalesce(requested.can_assign,false),
      coalesce(requested.can_comment,false),coalesce(requested.can_archive,false))
    ON CONFLICT (agent_key_id,project_id,department_id) DO UPDATE SET can_read=excluded.can_read,can_create=excluded.can_create,
      can_update=excluded.can_update,can_assign=excluded.can_assign,can_comment=excluded.can_comment,can_archive=excluded.can_archive
    RETURNING * INTO applied;
    INSERT INTO public.event_log(event_category,target_type,target_id,event_type,new_value,actor_type,actor_id,actor_label,source,workspace_id)
    VALUES ('admin','agent_key',p_target,'permission_granted',scope || jsonb_build_object('can_read',applied.can_read,
      'can_create',applied.can_create,'can_update',applied.can_update,'can_assign',applied.can_assign,
      'can_comment',applied.can_comment,'can_archive',applied.can_archive),'agent',p_actor::text,actor_name,'mcp',tenant);
    result := result || to_jsonb(applied);
  END LOOP;

  IF p_action='revoke' THEN RETURN jsonb_build_object('revoked',result); END IF;
  WITH grants AS (SELECT * FROM jsonb_to_recordset(result) AS g(project_id uuid,department_id uuid))
  SELECT jsonb_agg(message ORDER BY message) INTO warnings FROM (
    SELECT format('Project "%s" is archived. Granted permissions will be inert until the project is unarchived.',p.name) AS message
    FROM grants AS g JOIN public.projects AS p ON p.id=g.project_id AND p.workspace_id=tenant AND p.is_archived
    UNION
    SELECT format('Department "%s" is archived. Tasks cannot be created in this department until it is unarchived.',d.name)
    FROM grants AS g JOIN public.departments AS d ON d.id=g.department_id AND d.workspace_id=tenant AND d.is_archived
  ) AS archived;
  RETURN jsonb_strip_nulls(jsonb_build_object('warnings',warnings)) || jsonb_build_object('granted',result);
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.manage_grants(uuid,text,text,uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.manage_grants(uuid,text,text,uuid,jsonb) TO aevum_task_reader;
