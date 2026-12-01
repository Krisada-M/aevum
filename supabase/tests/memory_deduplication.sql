DO $$
DECLARE
  workspace_owner uuid := gen_random_uuid();
  ws uuid;
  project uuid := gen_random_uuid();
  author uuid := gen_random_uuid();
  other_author uuid := gen_random_uuid();
  first_intent uuid := gen_random_uuid();
  alias_intent uuid := gen_random_uuid();
  supersede_intent uuid := gen_random_uuid();
  old_record jsonb;
  new_record jsonb;
  replay jsonb;
  payload jsonb;
  supersession jsonb;
BEGIN
  IF to_regclass('aevum_private.memory_store_requests') IS NULL THEN
    RAISE EXCEPTION 'Canonical memory request ledger is absent';
  END IF;
  INSERT INTO auth.users(id,email) VALUES (workspace_owner,workspace_owner || '@example.invalid');
  SELECT id INTO STRICT ws FROM public.workspaces WHERE owner_id = workspace_owner;
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (project,'Dedup scope',project::text,ws);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by,is_active) VALUES
    (author,'Author','worker',repeat('a',64),'aaaaaaaa',ws,workspace_owner,true),
    (other_author,'Other author','worker',repeat('b',64),'bbbbbbbb',ws,workspace_owner,true);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create) VALUES
    (author,project,ws,true,true), (other_author,project,ws,true,true);
  payload := jsonb_build_object('scope','project','project_id',project,'kind','decision','content','Old restore instructions',
    'source','Original runbook','verification','verified','tags','["restore"]'::jsonb,'sensitivity','internal',
    'metadata','{"evidence":"synthetic-123"}'::jsonb);
  old_record := public.aevum_memory_store(author,payload || jsonb_build_object('idempotency_key',first_intent));
  replay := public.aevum_memory_store(author,payload || jsonb_build_object('idempotency_key',alias_intent));
  IF old_record->>'id' IS NULL OR old_record->>'id' IS DISTINCT FROM replay->>'id'
      OR replay->'metadata'->>'evidence' IS DISTINCT FROM 'synthetic-123' THEN
    RAISE EXCEPTION 'Exact duplicate was not coalesced or provenance was lost';
  END IF;
  replay := public.aevum_memory_store(other_author,payload || jsonb_build_object('idempotency_key',first_intent));
  IF old_record->>'id' IS NOT DISTINCT FROM replay->>'id' THEN RAISE EXCEPTION 'Duplicate crossed author boundary'; END IF;

  supersession := payload || jsonb_build_object('idempotency_key',supersede_intent,'content','New restore instructions',
    'supersedes_id',old_record->>'id','supersedes_version',2);
  BEGIN
    PERFORM public.aevum_memory_store(author,supersession);
    RAISE EXCEPTION 'Stale supersession was accepted';
  EXCEPTION WHEN SQLSTATE 'AE002' THEN NULL;
  END;
  supersession := supersession || '{"supersedes_version":1}';
  new_record := public.aevum_memory_store(author,supersession);
  IF new_record->>'supersedes_id' IS DISTINCT FROM old_record->>'id'
      OR public.aevum_memory_get(author,(old_record->>'id')::uuid)->>'archived' IS DISTINCT FROM 'true'
      OR public.aevum_memory_get(author,(old_record->>'id')::uuid,1)->>'content' IS DISTINCT FROM 'Old restore instructions' THEN
    RAISE EXCEPTION 'Supersession lost predecessor or did not archive it';
  END IF;
  replay := public.aevum_memory_store(author,supersession);
  IF new_record IS DISTINCT FROM replay THEN RAISE EXCEPTION 'Supersession replay changed outcome'; END IF;

  PERFORM public.aevum_memory_forget(author,jsonb_build_object('id',old_record->>'id','expected_version',2,'idempotency_key',gen_random_uuid()));
  BEGIN
    PERFORM public.aevum_memory_store(author,payload || jsonb_build_object('idempotency_key',alias_intent));
    RAISE EXCEPTION 'Duplicate alias resurrected forgotten memory';
  EXCEPTION WHEN SQLSTATE 'AE001' THEN NULL;
  END;
  IF public.aevum_memory_get(author,(new_record->>'id')::uuid)->>'supersedes_id' IS NOT NULL THEN
    RAISE EXCEPTION 'Erasure retained predecessor link';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
