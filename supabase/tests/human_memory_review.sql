DO $$
DECLARE
  owner uuid := gen_random_uuid();
  outsider uuid := gen_random_uuid();
  ws uuid;
  project uuid := gen_random_uuid();
  author uuid := gen_random_uuid();
  public_record uuid;
  private_record uuid;
  updated jsonb;
  response jsonb;
  request_key uuid := gen_random_uuid();
BEGIN
  IF to_regprocedure('public.aevum_review_memory(uuid,uuid,integer)') IS NULL THEN
    RAISE EXCEPTION 'Human memory review boundary is absent';
  END IF;
  INSERT INTO auth.users(id,email) VALUES (owner,owner || '@example.invalid'), (outsider,outsider || '@example.invalid');
  SELECT id INTO STRICT ws FROM public.workspaces WHERE owner_id = owner;
  INSERT INTO public.projects(id,name,slug,workspace_id) VALUES (project,'Review',project::text,ws);
  INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,workspace_id,created_by,is_active) VALUES
    (author,'Origin author','worker',repeat('c',64),'cccccccc',ws,owner,true);
  INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create) VALUES
    (author,project,ws,true,true);
  public_record := (public.aevum_memory_store(author,jsonb_build_object('scope','project','project_id',project,'kind','decision',
    'content','Original restore decision','source','Scenario A','verification','reported','idempotency_key',gen_random_uuid()))->>'id')::uuid;
  private_record := (public.aevum_memory_store(author,jsonb_build_object('scope','private','project_id',project,'kind','decision',
    'content','Agent-private review data','source','Scenario A','verification','reported','idempotency_key',gen_random_uuid()))->>'id')::uuid;

  PERFORM set_config('request.jwt.claim.sub', outsider::text, true);
  SET LOCAL ROLE authenticated;
  IF public.aevum_review_memory(ws,public_record,1) IS NOT NULL
      OR public.aevum_review_memory_list(ws,NULL,NULL,0) IS NOT NULL THEN
    RAISE EXCEPTION 'Unrelated human reads workspace memory';
  END IF;
  updated := public.aevum_review_memory_write(ws,public_record,1,request_key,'archive',NULL,NULL,NULL);
  IF updated IS NOT NULL THEN RAISE EXCEPTION 'Unrelated human can archive workspace memory'; END IF;

  PERFORM set_config('request.jwt.claim.sub', owner::text, true);
  IF public.aevum_review_memory(ws,private_record,1) IS NOT NULL THEN RAISE EXCEPTION 'Owner reads agent-private memory'; END IF;
  response := public.aevum_review_memory_list(ws,project,'restore',0);
  IF response->'items'->0->>'id' IS DISTINCT FROM public_record::text THEN RAISE EXCEPTION 'Owner list missed scoped result'; END IF;
  updated := public.aevum_review_memory_write(ws,public_record,1,request_key,'correct','Corrected restore procedure','Runbook','verified');
  IF updated->>'version' IS DISTINCT FROM '2' OR updated->>'author_type' IS DISTINCT FROM 'human'
      OR updated->>'authored_by' IS DISTINCT FROM owner::text THEN RAISE EXCEPTION 'Correction missed human provenance'; END IF;
  response := public.aevum_review_memory(ws,public_record,1);
  IF response->'memory'->>'content' IS DISTINCT FROM 'Original restore decision'
      OR response->'history'->0->>'version' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'Correction overwrote history or missed audit'; END IF;
  updated := public.aevum_review_memory_write(ws,public_record,1,request_key,'correct','Corrected restore procedure','Runbook','verified');
  IF updated->>'version' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'Correction replay duplicated the revision'; END IF;
  updated := public.aevum_review_memory_write(ws,public_record,2,gen_random_uuid(),'archive',NULL,NULL,NULL);
  IF updated->>'archived' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Archive did not persist'; END IF;
  updated := public.aevum_review_memory_write(ws,public_record,3,gen_random_uuid(),'forget',NULL,NULL,NULL);
  IF updated->>'forgotten' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Human erasure failed'; END IF;
  response := public.aevum_review_memory_list(ws,project,NULL,0);
  IF jsonb_array_length(response->'items') IS DISTINCT FROM 0 OR response->'audit'->0->>'operation' IS DISTINCT FROM 'forgotten' THEN
    RAISE EXCEPTION 'Erasure did not hide content or retain the audit event';
  END IF;
  RAISE SQLSTATE 'ZA001';
EXCEPTION WHEN SQLSTATE 'ZA001' THEN NULL;
END;
$$;
