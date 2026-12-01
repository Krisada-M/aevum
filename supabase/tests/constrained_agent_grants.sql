DO $$
DECLARE
  tenant_owner uuid := gen_random_uuid();
  ws uuid;
  actor uuid := gen_random_uuid();
  outsider uuid := gen_random_uuid();
  other_owner uuid := gen_random_uuid();
  target uuid := gen_random_uuid();
  project uuid := gen_random_uuid();
  hidden_project uuid := gen_random_uuid();
  secret text := repeat('a',64);
  department uuid := gen_random_uuid();
  worker_secret text := repeat('b',64);
  hidden_audit uuid := gen_random_uuid();
  legacy_audit uuid := gen_random_uuid();
  invalid_audit uuid := gen_random_uuid();
  issued_key uuid := gen_random_uuid();
  peer_key uuid := gen_random_uuid();
  next_hash text := encode(sha256(convert_to(repeat('d',64),'UTF8')),'hex');
  next_material jsonb := jsonb_build_object('key_hash',next_hash,'key_prefix','dddddddd');
  result jsonb;
BEGIN
  INSERT INTO auth.users(id,email) VALUES (tenant_owner,tenant_owner || '@example.invalid'),
    (other_owner,other_owner || '@example.invalid');
  SELECT w.id INTO STRICT ws FROM public.workspaces AS w WHERE w.owner_id=tenant_owner;
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES
    (project,'Allowed grants',project::text,ws),(hidden_project,'Hidden grants',hidden_project::text,ws);
  INSERT INTO public.departments(id,name,slug,workspace_id) VALUES (department,'Scoped department',department::text,ws);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by)
  VALUES (actor,'Manager','manager',encode(sha256(convert_to(secret,'UTF8')),'hex'),'aaaaaaaa',ws,tenant_owner),
    (target,'Worker','worker',encode(sha256(convert_to(worker_secret,'UTF8')),'hex'),'bbbbbbbb',ws,tenant_owner),
    (outsider,'Other workspace','worker',repeat('c',64),'cccccccc',
      (SELECT w.id FROM public.workspaces AS w WHERE w.owner_id=other_owner),other_owner);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read)
  VALUES (actor,project,ws,true),(target,hidden_project,ws,true);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,department_id,workspace_id,can_create)
  VALUES (actor,project,department,ws,true);

  SET LOCAL ROLE aevum_task_reader;
  result := aevum_task_rpc.manage_grants(actor,secret,'list',target,NULL);
  IF result->'permissions' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'List disclosed a hidden project grant'; END IF;
  BEGIN
    PERFORM aevum_task_rpc.manage_grants(target,worker_secret,'list',actor,NULL);
    RAISE EXCEPTION 'Worker called grant management with a valid credential';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_grants(actor,secret,'list',outsider,NULL);
    RAISE EXCEPTION 'Manager listed a foreign workspace key';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_grants(actor,secret,'grant',target,jsonb_build_array(
      jsonb_build_object('project_id',project,'department_id',department,'can_read',true,'can_create',true)));
    RAISE EXCEPTION 'Manager combined flags across two rows';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_grants(actor,secret,'revoke',target,jsonb_build_array(jsonb_build_object('project_id',hidden_project)));
    RAISE EXCEPTION 'Manager revoked a grant outside their scope';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_grants(actor,secret,'grant',target,jsonb_build_array(
      jsonb_build_object('project_id',project,'can_read',true),jsonb_build_object('project_id',hidden_project,'can_read',true)));
    RAISE EXCEPTION 'Manager granted an unauthorized batch';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  result := aevum_task_rpc.manage_grants(actor,secret,'list',target,NULL);
  IF result->'permissions' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'Part of a denied batch committed'; END IF;
  result := aevum_task_rpc.manage_grants(actor,secret,'grant',target,jsonb_build_array(
    jsonb_build_object('project_id',project,'department_id',department,'can_read',true)));
  IF result->'granted'->0->>'can_read' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Authorized grant was not applied'; END IF;
  result := aevum_task_rpc.manage_grants(actor,secret,'revoke',target,jsonb_build_array(
    jsonb_build_object('project_id',project,'department_id',department)));
  IF result->'revoked'->0->>'project_id' IS DISTINCT FROM project::text THEN RAISE EXCEPTION 'Authorized grant was not revoked'; END IF;

  RESET ROLE;
  IF NOT EXISTS (SELECT FROM public.agent_permissions WHERE agent_key_id=target AND project_id=hidden_project)
    OR (SELECT count(*) FROM public.event_log WHERE target_id=target AND actor_id=actor::text
      AND event_type IN ('permission_granted','permission_revoked')) <> 2 THEN
    RAISE EXCEPTION 'Scoped grant history or existing unrelated scope did not persist';
  END IF;

  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read) VALUES (target,project,ws,true);
  INSERT INTO public.event_log(id,event_category,target_type,target_id,event_type,new_value,actor_type,actor_id,actor_label,source,workspace_id)
  VALUES (hidden_audit,'admin','agent_key',target,'permission_granted',jsonb_build_object('project_id',hidden_project),
      'human',tenant_owner::text,'Fixture admin','ui',ws),
    (legacy_audit,'admin','agent_key',target,'permission_granted',to_jsonb(jsonb_build_object('project_id',project)::text),
      'human',tenant_owner::text,'Fixture admin','ui',ws),
    (invalid_audit,'admin','agent_key',target,'permission_granted',to_jsonb('not a JSON object'::text),
      'human',tenant_owner::text,'Fixture admin','ui',ws);
  SET LOCAL ROLE aevum_task_reader;
  SELECT jsonb_agg(value->>'id') INTO result FROM aevum_task_rpc.provenance(actor,secret,
    jsonb_build_object('project_id',project,'target_type','agent_key')) AS events(value);
  IF result ? hidden_audit::text OR result ? invalid_audit::text THEN
    RAISE EXCEPTION 'Key membership disclosed permission audit outside the requested project';
  END IF;
  IF (result ? legacy_audit::text) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Project lost its legacy permission audit';
  END IF;
  RESET ROLE;
  DELETE FROM public.agent_permissions WHERE agent_key_id=target AND project_id=project;
  SET LOCAL ROLE aevum_task_reader;
  IF NOT EXISTS (SELECT FROM aevum_task_rpc.provenance(actor,secret,
    jsonb_build_object('project_id',project,'target_type','agent_key')) AS events(value)
    WHERE value->>'event_type'='permission_revoked' AND value->>'target_id'=target::text) THEN
    RAISE EXCEPTION 'Revoking the last grant hid the project audit';
  END IF;
  RESET ROLE;
  UPDATE public.app_settings SET require_human_approval_for_agent_keys=true WHERE workspace_id=ws;
  SET LOCAL ROLE aevum_task_reader;
  BEGIN
    PERFORM aevum_task_rpc.manage_keys(actor,secret,'deactivate',outsider,'{}'::jsonb);
    RAISE EXCEPTION 'Manager could deactivate a foreign workspace key';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_keys(target,worker_secret,'update',actor,'{"is_active":false}'::jsonb);
    RAISE EXCEPTION 'Worker changed another key through the update action';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  result := aevum_task_rpc.manage_keys(actor,secret,'update',target,jsonb_build_object('name','Renamed worker','project_id',project));
  IF result->>'name' IS DISTINCT FROM 'Renamed worker' OR result->>'project_id' IS DISTINCT FROM project::text
    OR result ? 'key_hash' THEN RAISE EXCEPTION 'Authorized key update returned incorrect public fields'; END IF;
  result := aevum_task_rpc.manage_keys(actor,secret,'deactivate',target,'{}'::jsonb);
  IF result->>'is_active' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'Key was not deactivated'; END IF;
  BEGIN
    PERFORM aevum_task_rpc.manage_keys(actor,secret,'update',target,'{"is_active":true}'::jsonb);
    RAISE EXCEPTION 'Manager bypassed required human approval';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'human_approval_required' THEN RAISE; END IF;
  END;
  RESET ROLE;
  IF (SELECT is_active FROM public.agent_keys WHERE id=target) IS DISTINCT FROM false
    OR (SELECT count(*) FROM public.event_log WHERE target_id=target AND actor_id=actor::text
      AND event_type='agent_key_deactivated') <> 1 THEN
    RAISE EXCEPTION 'Key deactivation and its audit did not persist together';
  END IF;
  UPDATE public.agent_keys SET is_active=true WHERE id=target;
  ALTER TABLE public.event_log ADD CONSTRAINT fixture_reject_deactivation_audit CHECK (event_type<>'agent_key_deactivated') NOT VALID;
  SET LOCAL ROLE aevum_task_reader;
  BEGIN
    PERFORM aevum_task_rpc.manage_keys(actor,secret,'deactivate',target,'{}'::jsonb);
    RAISE EXCEPTION 'Key deactivated despite an audit insert failure';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  RESET ROLE;
  IF (SELECT is_active FROM public.agent_keys WHERE id=target) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Audit failure left the key deactivated';
  END IF;
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by)
  VALUES (peer_key,'Peer manager','manager',repeat('e',64),'eeeeeeee',ws,tenant_owner);
  UPDATE public.app_settings SET max_agent_keys_per_manager=1 WHERE workspace_id=ws;
  SET LOCAL ROLE aevum_task_reader;
  result := aevum_task_rpc.manage_keys(actor,secret,'list',NULL,'{}'::jsonb);
  IF NOT EXISTS (SELECT FROM jsonb_array_elements(result->'keys') AS k(value) WHERE value->>'id'=target::text)
    OR EXISTS (SELECT FROM jsonb_array_elements(result->'keys') AS k(value)
      WHERE value->>'id'=outsider::text OR value ? 'key_hash') THEN
    RAISE EXCEPTION 'Key list omitted a workspace key or disclosed restricted data';
  END IF;
  BEGIN
    PERFORM aevum_task_rpc.manage_keys(actor,secret,'rotate',peer_key,next_material);
    RAISE EXCEPTION 'A manager rotated another manager''s key';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM aevum_task_rpc.manage_keys(actor,secret,'rotate',target,next_material);
    RAISE EXCEPTION 'A manager rotated a worker with grants outside the manager''s scope';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  result := aevum_task_rpc.manage_keys(actor,secret,'create',issued_key,
    next_material || jsonb_build_object('name','Pending key'));
  IF result->>'role' IS DISTINCT FROM 'worker' OR result->>'is_active' IS DISTINCT FROM 'false'
    OR result ? 'key_hash' THEN RAISE EXCEPTION 'Pending worker key was not safely created'; END IF;
  BEGIN
    PERFORM aevum_task_rpc.manage_keys(actor,secret,'create',gen_random_uuid(),next_material || '{"name":"Over quota"}'::jsonb);
    RAISE EXCEPTION 'Inactive issuance did not consume the creation quota';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'key_quota_reached' THEN RAISE; END IF;
  END;
  RESET ROLE;
  IF NOT EXISTS (SELECT FROM public.event_log WHERE target_id=issued_key AND actor_id=actor::text
    AND event_type='agent_key.pending_approval' AND NOT (new_value ? 'key_hash')) THEN
    RAISE EXCEPTION 'Pending issuance was not audited without key material';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
