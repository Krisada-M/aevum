ALTER FUNCTION public.check_workspace_consistency() SET search_path = pg_catalog, public, pg_temp;

CREATE FUNCTION public.aevum_can_administer_workspace(p_workspace uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT FROM public.workspaces AS w WHERE w.id = p_workspace AND w.owner_id = auth.uid())
      OR EXISTS (SELECT FROM public.workspace_members AS m
                 WHERE m.workspace_id = p_workspace AND m.user_id = auth.uid() AND m.role = 'admin');
$$;
REVOKE ALL ON FUNCTION public.aevum_can_administer_workspace(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aevum_can_administer_workspace(uuid) TO authenticated;

ALTER POLICY ws_select_agent_keys ON public.agent_keys USING (public.aevum_can_administer_workspace(workspace_id));
ALTER POLICY ws_insert_agent_keys ON public.agent_keys WITH CHECK (
  public.aevum_can_administer_workspace(workspace_id) AND created_by = auth.uid()::text
  AND (project_id IS NULL OR EXISTS (SELECT FROM public.projects AS p WHERE p.id = agent_keys.project_id AND p.workspace_id = agent_keys.workspace_id))
  AND (department_id IS NULL OR EXISTS (SELECT FROM public.departments AS d WHERE d.id = agent_keys.department_id AND d.workspace_id = agent_keys.workspace_id))
);
ALTER POLICY ws_update_agent_keys ON public.agent_keys USING (public.aevum_can_administer_workspace(workspace_id)) WITH CHECK (
  public.aevum_can_administer_workspace(workspace_id)
  AND (project_id IS NULL OR EXISTS (SELECT FROM public.projects AS p WHERE p.id = agent_keys.project_id AND p.workspace_id = agent_keys.workspace_id))
  AND (department_id IS NULL OR EXISTS (SELECT FROM public.departments AS d WHERE d.id = agent_keys.department_id AND d.workspace_id = agent_keys.workspace_id))
);
ALTER POLICY ws_delete_agent_keys ON public.agent_keys USING (public.aevum_can_administer_workspace(workspace_id));

ALTER POLICY ws_insert_agent_permissions ON public.agent_permissions WITH CHECK (
  public.aevum_can_administer_workspace(workspace_id)
  AND EXISTS (SELECT FROM public.agent_keys AS a WHERE a.id = agent_permissions.agent_key_id AND a.workspace_id = agent_permissions.workspace_id)
  AND EXISTS (SELECT FROM public.projects AS p WHERE p.id = agent_permissions.project_id AND p.workspace_id = agent_permissions.workspace_id)
  AND (department_id IS NULL OR EXISTS (SELECT FROM public.departments AS d WHERE d.id = agent_permissions.department_id AND d.workspace_id = agent_permissions.workspace_id))
);
ALTER POLICY ws_update_agent_permissions ON public.agent_permissions USING (public.aevum_can_administer_workspace(workspace_id)) WITH CHECK (
  public.aevum_can_administer_workspace(workspace_id)
  AND EXISTS (SELECT FROM public.agent_keys AS a WHERE a.id = agent_permissions.agent_key_id AND a.workspace_id = agent_permissions.workspace_id)
  AND EXISTS (SELECT FROM public.projects AS p WHERE p.id = agent_permissions.project_id AND p.workspace_id = agent_permissions.workspace_id)
  AND (department_id IS NULL OR EXISTS (SELECT FROM public.departments AS d WHERE d.id = agent_permissions.department_id AND d.workspace_id = agent_permissions.workspace_id))
);
ALTER POLICY ws_delete_agent_permissions ON public.agent_permissions USING (public.aevum_can_administer_workspace(workspace_id));

ALTER POLICY ws_insert_agent_capabilities ON public.agent_capabilities WITH CHECK (
  public.aevum_can_administer_workspace(workspace_id)
  AND EXISTS (SELECT FROM public.agent_keys AS a WHERE a.id = agent_capabilities.agent_key_id AND a.workspace_id = agent_capabilities.workspace_id)
);
ALTER POLICY ws_update_agent_capabilities ON public.agent_capabilities USING (public.aevum_can_administer_workspace(workspace_id)) WITH CHECK (
  public.aevum_can_administer_workspace(workspace_id)
  AND EXISTS (SELECT FROM public.agent_keys AS a WHERE a.id = agent_capabilities.agent_key_id AND a.workspace_id = agent_capabilities.workspace_id)
);
ALTER POLICY ws_delete_agent_capabilities ON public.agent_capabilities USING (public.aevum_can_administer_workspace(workspace_id));

CREATE OR REPLACE FUNCTION public.update_agent_permissions(p_key_id uuid, p_rows jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  target_workspace uuid;
BEGIN
  SELECT a.workspace_id INTO target_workspace FROM public.agent_keys AS a WHERE a.id = p_key_id
    AND public.aevum_can_administer_workspace(a.workspace_id) FOR UPDATE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
  IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) > 250 THEN RAISE SQLSTATE '22023'; END IF;
  IF EXISTS (
    SELECT FROM jsonb_to_recordset(p_rows) AS grant_row(project_id uuid, department_id uuid)
    LEFT JOIN public.projects AS p ON p.id = grant_row.project_id AND p.workspace_id = target_workspace
    LEFT JOIN public.departments AS d ON d.id = grant_row.department_id AND d.workspace_id = target_workspace
    WHERE p.id IS NULL OR (grant_row.department_id IS NOT NULL AND d.id IS NULL)
  ) THEN RAISE insufficient_privilege; END IF;

  DELETE FROM public.agent_permissions WHERE agent_key_id = p_key_id AND workspace_id = target_workspace;
  INSERT INTO public.agent_permissions(agent_key_id,project_id,department_id,can_read,can_create,can_update,can_assign,can_comment,can_archive,workspace_id)
  SELECT p_key_id,g.project_id,g.department_id,coalesce(g.can_read,false),coalesce(g.can_create,false),
    coalesce(g.can_update,false),coalesce(g.can_assign,false),coalesce(g.can_comment,false),coalesce(g.can_archive,false),target_workspace
  FROM jsonb_to_recordset(p_rows) AS g(project_id uuid, department_id uuid, can_read boolean, can_create boolean,
    can_update boolean, can_assign boolean, can_comment boolean, can_archive boolean);
END;
$$;
REVOKE ALL ON FUNCTION public.update_agent_permissions(uuid, jsonb) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.update_agent_permissions(uuid, jsonb) TO authenticated;

NOTIFY pgrst, 'reload schema';
