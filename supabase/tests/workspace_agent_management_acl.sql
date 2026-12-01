DO $$
DECLARE
  tenant_owner uuid := gen_random_uuid();
  member_id uuid := gen_random_uuid();
  admin_id uuid := gen_random_uuid();
  other_owner uuid := gen_random_uuid();
  workspace uuid;
  other_workspace uuid;
  project uuid := gen_random_uuid();
  other_project uuid := gen_random_uuid();
  key_id uuid := gen_random_uuid();
  updated integer;
BEGIN
  IF to_regprocedure('public.aevum_can_administer_workspace(uuid)') IS NULL THEN
    RAISE EXCEPTION 'Workspace agent management guard is absent';
  END IF;
  INSERT INTO auth.users(id,email) VALUES (tenant_owner,tenant_owner || '@example.invalid'), (member_id,member_id || '@example.invalid'),
    (admin_id,admin_id || '@example.invalid'), (other_owner,other_owner || '@example.invalid');
  SELECT id INTO STRICT workspace FROM public.workspaces AS w WHERE w.owner_id = tenant_owner;
  SELECT id INTO STRICT other_workspace FROM public.workspaces AS w WHERE w.owner_id = other_owner;
  INSERT INTO public.workspace_members(workspace_id,user_id,role) VALUES (workspace,member_id,'member'), (workspace,admin_id,'admin');
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (project,'Allowed',project::text,workspace),
    (other_project,'Foreign',other_project::text,other_workspace);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by,is_active)
  VALUES (key_id,'Synthetic key','worker',repeat('1',64),'11111111',workspace,tenant_owner,true);

  PERFORM set_config('request.jwt.claim.sub', member_id::text, true);
  SET LOCAL ROLE authenticated;
  IF EXISTS(SELECT FROM public.agent_keys WHERE id = key_id) THEN RAISE EXCEPTION 'Workspace member can read credentials'; END IF;
  UPDATE public.agent_keys SET is_active = false WHERE id = key_id;
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated <> 0 THEN RAISE EXCEPTION 'Workspace member can revoke a key'; END IF;
  BEGIN
    PERFORM public.update_agent_permissions(key_id,'[]');
    RAISE EXCEPTION 'Workspace member can replace grants';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  PERFORM set_config('request.jwt.claim.sub', admin_id::text, true);
  PERFORM public.update_agent_permissions(key_id,jsonb_build_array(jsonb_build_object('project_id',project,'can_read',true)));
  BEGIN
    PERFORM public.update_agent_permissions(key_id,jsonb_build_array(jsonb_build_object('project_id',other_project,'can_read',true)));
    RAISE EXCEPTION 'Workspace admin can assign a foreign project';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF NOT EXISTS(SELECT FROM public.agent_permissions WHERE agent_key_id = key_id AND project_id = project AND can_read) THEN
    RAISE EXCEPTION 'Denied replacement removed a valid grant';
  END IF;
  UPDATE public.agent_keys SET is_active = false WHERE id = key_id;
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated <> 1 THEN RAISE EXCEPTION 'Workspace admin could not revoke an owned key'; END IF;
  IF has_function_privilege('anon','public.update_agent_permissions(uuid,jsonb)','execute') THEN
    RAISE EXCEPTION 'Anonymous role can execute grant replacement';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
