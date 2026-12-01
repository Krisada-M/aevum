-- The inherited page query uses unqualified relation names.
ALTER FUNCTION public.get_tasks_page(uuid,uuid,uuid,public.status,public.priority,timestamptz,timestamptz,uuid,integer,text,boolean)
  SET search_path = pg_catalog, public, pg_temp;

CREATE FUNCTION aevum_private.agent_tasks_page(
  p_agent_id uuid,
  p_project_id uuid,
  p_workspace_id uuid,
  p_department_id uuid,
  p_status public.status,
  p_priority public.priority,
  p_updated_after timestamptz,
  p_cursor_created_at timestamptz,
  p_cursor_id uuid,
  p_limit integer,
  p_search text,
  p_include_archived boolean
) RETURNS SETOF jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH allowed AS MATERIALIZED (
    SELECT 1 WHERE aevum_private.can_use_task_scope(p_agent_id, p_workspace_id, p_project_id, p_department_id, 'read')
  )
  SELECT to_jsonb(page) || jsonb_build_object('blocked_by', ARRAY(
    SELECT blocker.id FROM unnest(page.blocked_by) AS candidate(id)
    JOIN public.tasks AS blocker ON blocker.id = candidate.id
    WHERE blocker.workspace_id = p_workspace_id AND blocker.project_id = p_project_id
      AND aevum_private.can_use_task_scope(p_agent_id, p_workspace_id, p_project_id, blocker.department_id, 'read')
    ORDER BY blocker.id
  ))
  FROM allowed CROSS JOIN public.get_tasks_page(
    p_project_id, p_workspace_id, p_department_id, p_status, p_priority, p_updated_after,
    p_cursor_created_at, p_cursor_id, p_limit, p_search, p_include_archived
  ) AS page
  ORDER BY page.created_at, page.id;
$$;

REVOKE ALL ON FUNCTION aevum_private.agent_tasks_page(uuid,uuid,uuid,uuid,public.status,public.priority,timestamptz,timestamptz,uuid,integer,text,boolean)
  FROM PUBLIC, anon, authenticated, service_role;
