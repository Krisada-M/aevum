CREATE FUNCTION aevum_task_rpc.manage_catalog(p_actor uuid, p_secret text, p_kind text, p_action text, p_target uuid, p_fields jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  tenant uuid;
  actor_name text;
  tbl text;
  new_name text;
  base_slug text;
  candidate text;
  suffix integer := 1;
  taken boolean;
  old_row jsonb;
  result jsonb;
BEGIN
  SELECT a.workspace_id, a.name INTO tenant, actor_name FROM aevum_private.task_agent(p_actor,p_secret) AS a
    JOIN public.agent_keys AS k ON k.id=p_actor AND k.role='manager';
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;

  tbl := CASE p_kind WHEN 'project' THEN 'public.projects' WHEN 'department' THEN 'public.departments' END;
  IF tbl IS NULL OR p_action IS NULL OR p_action NOT IN ('create','rename','archive')
    OR jsonb_typeof(p_fields) IS DISTINCT FROM 'object'
    OR (p_action='create') <> (p_target IS NULL) THEN
    RAISE SQLSTATE '22023';
  END IF;

  IF p_action='archive' THEN
    IF p_fields <> '{}'::jsonb THEN RAISE SQLSTATE '22023'; END IF;
    EXECUTE format('UPDATE %s AS t SET is_archived=true WHERE t.id=$1 AND t.workspace_id=$2 RETURNING to_jsonb(t)', tbl)
      INTO result USING p_target, tenant;
    IF result IS NULL THEN RAISE SQLSTATE 'P0001' USING MESSAGE='catalog_not_found'; END IF;
    INSERT INTO public.event_log(event_category,target_type,target_id,event_type,actor_type,actor_id,actor_label,source,workspace_id)
    VALUES ('admin',p_kind::public.target_type,p_target,p_kind || '_archived','agent',p_actor::text,actor_name,'mcp',tenant);
    RETURN result;
  END IF;

  IF (jsonb_typeof(p_fields->'name') = 'string') IS DISTINCT FROM true
    OR (jsonb_typeof(p_fields->'slug') = 'string') IS DISTINCT FROM true
    OR p_fields - ARRAY['name','slug'] <> '{}'::jsonb THEN
    RAISE SQLSTATE '22023';
  END IF;
  new_name := btrim(p_fields->>'name');
  base_slug := p_fields->>'slug';
  IF new_name = '' OR base_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' THEN RAISE SQLSTATE '22023'; END IF;

  -- Names and slugs are unique per workspace and kind; serialize allocation so suffixes cannot race.
  PERFORM pg_advisory_xact_lock(hashtextextended(tenant::text || p_kind, 0));

  IF p_action='rename' THEN
    EXECUTE format('SELECT to_jsonb(t) FROM %s AS t WHERE t.id=$1 AND t.workspace_id=$2 FOR UPDATE', tbl)
      INTO old_row USING p_target, tenant;
    IF old_row IS NULL THEN RAISE SQLSTATE 'P0001' USING MESSAGE='catalog_not_found'; END IF;
  END IF;

  EXECUTE format('SELECT EXISTS (SELECT FROM %s AS t WHERE t.workspace_id=$1 AND t.name=$2 AND t.id IS DISTINCT FROM $3)', tbl)
    INTO taken USING tenant, new_name, p_target;
  IF taken THEN RAISE SQLSTATE 'P0001' USING MESSAGE='catalog_name_exists'; END IF;

  candidate := base_slug;
  LOOP
    EXECUTE format('SELECT EXISTS (SELECT FROM %s AS t WHERE t.workspace_id=$1 AND t.slug=$2 AND t.id IS DISTINCT FROM $3)', tbl)
      INTO taken USING tenant, candidate, p_target;
    EXIT WHEN NOT taken;
    suffix := suffix + 1;
    candidate := base_slug || '-' || suffix;
  END LOOP;

  IF p_action='create' THEN
    EXECUTE format('INSERT INTO %s AS t(name,slug,workspace_id) VALUES ($1,$2,$3) RETURNING to_jsonb(t)', tbl)
      INTO result USING new_name, candidate, tenant;
    INSERT INTO public.event_log(event_category,target_type,target_id,event_type,new_value,actor_type,actor_id,actor_label,source,workspace_id)
    VALUES ('admin',p_kind::public.target_type,(result->>'id')::uuid,p_kind || '_created',
      jsonb_build_object('name',new_name,'slug',candidate),'agent',p_actor::text,actor_name,'mcp',tenant);
    RETURN result;
  END IF;

  EXECUTE format('UPDATE %s AS t SET name=$1, slug=$2 WHERE t.id=$3 AND t.workspace_id=$4 RETURNING to_jsonb(t)', tbl)
    INTO result USING new_name, candidate, p_target, tenant;
  INSERT INTO public.event_log(event_category,target_type,target_id,event_type,old_value,new_value,actor_type,actor_id,actor_label,source,workspace_id)
  VALUES ('admin',p_kind::public.target_type,p_target,p_kind || '_renamed',
    jsonb_build_object('name',old_row->>'name','slug',old_row->>'slug'),
    jsonb_build_object('name',new_name,'slug',candidate),'agent',p_actor::text,actor_name,'mcp',tenant);
  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION aevum_task_rpc.manage_catalog(uuid,text,text,text,uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION aevum_task_rpc.manage_catalog(uuid,text,text,text,uuid,jsonb) TO aevum_task_reader;

NOTIFY pgrst, 'reload schema';
