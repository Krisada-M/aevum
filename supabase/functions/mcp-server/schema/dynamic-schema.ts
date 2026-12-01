// Modified by AEVUM to check tool schemas and handlers with Deno.
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import type { AgentContext } from '../../_shared/types.ts'
import { z } from 'zod'
import { handleInfo } from '../tools/info.ts'
import { handleGetTasks } from '../tools/get-tasks.ts'
import { handleAddTask } from '../tools/add-task.ts'
import { handleUpdateTask } from '../tools/update-task.ts'
import { handleAssignTask } from '../tools/assign-task.ts'
import { handleManageAgentKeys } from '../tools/manage-agent-keys.ts'
import { handleManageAgentPermissions } from '../tools/manage-agent-permissions.ts'
import { handleGetProvenance } from '../tools/get-provenance.ts'
import { handleManageCatalog } from '../tools/manage-catalog.ts'
import { handleSubscribe } from '../tools/subscribe.ts'
import { handleDiscoverAgents } from '../tools/discover-agents.ts'
import { handleGetTopTasks } from '../tools/get-top-tasks.ts'
import { registerMemoryTools } from '../tools/memory.ts'
import type { AgentTaskRpc } from '../task-rpc.ts'

/**
 * Build a per-request McpServer whose tool set is scoped to the
 * authenticated agent's role and permissions.
 */
export function createMcpServerForAgent(
  ctx: AgentContext,
  taskRpc: AgentTaskRpc
): McpServer {
  const server = new McpServer({ name: 'writbase', version: '1.0.0' })

  const departmentRequired = ctx.departmentRequired

  // ── Derive allowed projects & departments from permissions ──────────
  const activePerms = ctx.permissions.filter((p) => !p.isProjectArchived)
  const projectSlugs = [...new Set(activePerms.map((p) => p.projectSlug))].filter(Boolean)

  // Map project slug -> active department slugs
  const deptsByProject: Record<string, string[]> = {}
  for (const p of activePerms) {
    if (p.departmentSlug && !p.isDepartmentArchived) {
      const key = p.projectSlug
      if (!deptsByProject[key]) deptsByProject[key] = []
      if (!deptsByProject[key].includes(p.departmentSlug)) {
        deptsByProject[key].push(p.departmentSlug)
      }
    }
  }

  // Build dynamic description snippets
  const projectHint = projectSlugs.length > 0
    ? `Valid projects: ${projectSlugs.join(', ')}`
    : 'No projects assigned'
  const deptHint = Object.entries(deptsByProject)
    .map(([slug, depts]) => `Departments for ${slug}: ${depts.join(', ')}`)
    .join('; ')

  // Agent's home project: stored value overrides computed (single-project fallback)
  const defaultProject = ctx.projectId
    ? projectSlugs.find(s => activePerms.find(p => p.projectSlug === s)?.projectId === ctx.projectId)
    : (projectSlugs.length === 1 ? projectSlugs[0] : undefined)

  // Agent's home department: stored value overrides computed (single-dept fallback)
  const defaultDept = ctx.departmentId
    ? (() => {
        const dp = activePerms.find(p => p.departmentId === ctx.departmentId && p.projectId === ctx.projectId && !p.isDepartmentArchived)
        return dp?.departmentSlug ?? undefined
      })()
    : (defaultProject && deptsByProject[defaultProject]?.length === 1
        ? deptsByProject[defaultProject][0] : undefined)

  // ── Helper: build project param as a Zod enum ──────────────────────
  const hasProjects = projectSlugs.length > 0
  const projectEnum: z.ZodType<string> = hasProjects ? z.enum(projectSlugs) : z.never()

  // ── Helper: build optional department enum ─────────────────────────
  const allDepts = [...new Set(Object.values(deptsByProject).flat())]
  const deptEnum: z.ZodType<string> = allDepts.length > 0 ? z.enum(allDepts) : z.never()

  const noProjectsNote = !hasProjects
    ? ' NOTE: This agent has no permitted projects. Contact an admin to grant project access before using task tools.'
    : ''

  const canMutateTasks = ctx.role === 'manager' || activePerms.some((p) =>
    !p.isDepartmentArchived && (p.canCreate || p.canAssign || p.canUpdate || p.canComment)
  )

  // ── WORKER TOOLS (available to all roles) ──────────────────────────

  // 1. info
  server.tool(
    'info',
    `Returns agent identity, role, permissions, and system info. ${projectHint}. ${deptHint}`,
    {},
    { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    () => handleInfo(ctx)
  )

  // 2. get_tasks
  server.tool(
    'get_tasks',
    `List tasks in a project.${noProjectsNote}`,
    {
      project: defaultProject
        ? projectEnum.default(defaultProject).describe('Project slug')
        : projectEnum.describe('Project slug'),
      department: defaultDept
        ? deptEnum.default(defaultDept).optional().describe('Filter by department slug')
        : deptEnum.optional().describe('Filter by department slug'),
      status: z.enum(['todo', 'in_progress', 'blocked', 'done', 'cancelled', 'failed']).optional().describe('Filter by status'),
      priority: z.enum(['low', 'medium', 'high', 'critical']).optional().describe('Filter by priority'),
      limit: z.number().max(50).optional().describe('Max results (default 20, max 50)'),
      cursor: z.string().optional().describe('Pagination cursor from previous response'),
      updated_after: z.string().optional().describe('ISO 8601 timestamp to filter tasks updated after'),
      search: z.string().optional().describe('Full-text search query (supports AND/OR/NOT operators)'),
      include_archived: z.boolean().optional().describe('Include archived tasks (default false)'),
      verbose: z.boolean().optional().describe('Return all fields (default: compact 9-field summary)'),
    },
    { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    (params: Parameters<typeof handleGetTasks>[0]) => handleGetTasks(params, ctx, taskRpc.lookupDepartment, taskRpc.read)
  )

  // 3. add_task
  if (canMutateTasks) server.tool(
    'add_task',
    `Create a new task. ${departmentRequired ? 'Department is required.' : 'Department is optional.'}${noProjectsNote}`,
    {
      project: defaultProject
        ? projectEnum.default(defaultProject).describe('Project slug')
        : projectEnum.describe('Project slug'),
      department: departmentRequired
        ? (defaultDept ? deptEnum.default(defaultDept).describe('Department slug (required)') : deptEnum.describe('Department slug (required)'))
        : (defaultDept ? deptEnum.default(defaultDept).optional().describe('Department slug') : deptEnum.optional().describe('Department slug')),
      priority: z.enum(['low', 'medium', 'high', 'critical']).optional().describe('Task priority'),
      description: z.string().min(3).describe('Task description (min 3 chars)'),
      notes: z.string().optional().describe('Additional notes'),
      due_date: z.string().optional().describe('Due date as ISO 8601 string'),
      status: z.enum(['todo', 'in_progress', 'blocked', 'done', 'cancelled', 'failed']).optional().describe('Initial status'),
      session_id: z.string().optional().describe('Claude session ID (for session-to-task linking)'),
      blocked_by: z.array(z.string()).optional().describe('Task UUIDs that block this new task'),
    },
    { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
    (params: Parameters<typeof handleAddTask>[0]) => handleAddTask(params, ctx, taskRpc.lookupDepartment, taskRpc.write)
  )

  // 3b. assign_task
  if (canMutateTasks) server.tool(
    'assign_task',
    `Create a task in a department where you have assign permission. Use this to create work in another team's queue.${noProjectsNote}`,
    {
      project: defaultProject
        ? projectEnum.default(defaultProject).describe('Project slug')
        : projectEnum.describe('Project slug'),
      department: defaultDept
        ? deptEnum.default(defaultDept).describe('Department slug (required)')
        : deptEnum.describe('Department slug (required)'),
      priority: z.enum(['low', 'medium', 'high', 'critical']).optional().describe('Task priority'),
      description: z.string().min(3).describe('Task description (min 3 chars)'),
      notes: z.string().optional().describe('Additional notes'),
      due_date: z.string().optional().describe('Due date as ISO 8601 string'),
      status: z.enum(['todo', 'in_progress', 'blocked', 'done', 'cancelled', 'failed']).optional().describe('Initial status'),
    },
    { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
    (params: Parameters<typeof handleAssignTask>[0]) => handleAssignTask(params, ctx, taskRpc.lookupDepartment, taskRpc.write)
  )

  // 4. update_task
  if (canMutateTasks) server.tool(
    'update_task',
    `Update an existing task. Pass the version from get_tasks to detect conflicts.${noProjectsNote}`,
    {
      task_id: z.string().describe('Task UUID'),
      version: z.number().describe('Current version number (from get_tasks) for conflict detection'),
      priority: z.enum(['low', 'medium', 'high', 'critical']).optional().describe('New priority'),
      description: z.string().min(3).optional().describe('New description'),
      notes: z.string().optional().describe('New notes'),
      department: deptEnum.optional().describe('New department slug'),
      due_date: z.string().optional().describe('New due date as ISO 8601'),
      status: z.enum(['todo', 'in_progress', 'blocked', 'done', 'cancelled', 'failed']).optional().describe('New status'),
      is_archived: z.boolean().optional().describe('Archive or unarchive this task (requires can_archive permission)'),
      session_id: z.string().optional().describe('Claude session ID (for session-to-task linking)'),
      add_blocked_by: z.array(z.string()).optional().describe('Task UUIDs to add as blockers'),
      remove_blocked_by: z.array(z.string()).optional().describe('Task UUIDs to remove from blockers'),
    },
    { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    (params: Parameters<typeof handleUpdateTask>[0]) => handleUpdateTask(params, ctx, taskRpc)
  )

  // 4b. get_top_tasks
  server.tool(
    'get_top_tasks',
    `Get top actionable tasks by priority (excludes done/cancelled/failed/blocked unless status filter is set).${noProjectsNote}`,
    {
      project: defaultProject
        ? projectEnum.default(defaultProject).describe('Project slug')
        : projectEnum.describe('Project slug'),
      department: defaultDept
        ? deptEnum.default(defaultDept).optional().describe('Filter by department slug')
        : deptEnum.optional().describe('Filter by department slug'),
      status: z.enum(['todo', 'in_progress', 'blocked', 'done', 'cancelled', 'failed']).optional().describe('Filter by status'),
      limit: z.number().max(25).optional().describe('Max results (default 10, max 25)'),
      verbose: z.boolean().optional().describe('Return all fields (default: compact 9-field summary)'),
    },
    { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
    (params: Parameters<typeof handleGetTopTasks>[0]) => handleGetTopTasks(params, ctx, taskRpc.lookupDepartment, taskRpc.top)
  )

  // ── MANAGER TOOLS (manager role only) ──────────────────────────────
  if (ctx.role === 'manager') {
    // 5. manage_agent_keys
    server.tool(
      'manage_agent_keys',
      'List, create, update, deactivate, or rotate agent keys. Manager only.',
      {
        action: z.enum(['list', 'create', 'update', 'deactivate', 'rotate']).describe('Action to perform'),
        key_id: z.string().uuid().optional().describe('Target agent key ID (required for update/deactivate/rotate)'),
        name: z.string().optional().describe('Agent key name (for create/update)'),
        role: z.enum(['worker', 'manager']).optional().describe('Agent role (for create; manager is not allowed)'),
        special_prompt: z.string().optional().describe('Special system prompt (for create/update)'),
        is_active: z.boolean().optional().describe('Active status (for update)'),
        project_id: z.string().optional().describe('Project UUID (for create/update)'),
        department_id: z.string().optional().describe('Department UUID (for create/update, requires project_id)'),
        limit: z.number().int().min(1).max(50).optional().describe('Max results for list action (default 20, max 50)'),
        cursor: z.string().optional().describe('Pagination cursor for list action'),
      },
      { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
      (params: Parameters<typeof handleManageAgentKeys>[0]) => handleManageAgentKeys(params, ctx, taskRpc.manageKeys)
    )

    // 6. manage_agent_permissions
    server.tool(
      'manage_agent_permissions',
      'Grant, revoke, or list permissions for an agent key. Manager only.',
      {
        action: z.enum(['grant', 'revoke', 'list']).describe('Action to perform'),
        key_id: z.string().uuid().describe('Target agent key ID'),
        permissions: z.array(z.object({
          project_id: z.string().uuid(),
          department_id: z.string().uuid().optional(),
          can_read: z.boolean().optional(),
          can_create: z.boolean().optional(),
          can_update: z.boolean().optional(),
          can_assign: z.boolean().optional(),
          can_comment: z.boolean().optional(),
          can_archive: z.boolean().optional(),
        })).max(250).optional().describe('Permissions to grant or revoke'),
      },
      { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
      (params: Parameters<typeof handleManageAgentPermissions>[0]) => handleManageAgentPermissions(params, ctx, taskRpc.manageGrants)
    )

    // 7. get_provenance
    server.tool(
      'get_provenance',
      'View event log / audit trail for a project.',
      {
        project: projectEnum.describe('Project slug'),
        target_type: z.enum(['task', 'agent_key', 'project', 'department']).optional().describe('Filter by target type'),
        event_category: z.enum(['task', 'admin', 'system']).optional().describe('Filter by event category'),
        limit: z.number().max(50).optional().describe('Max results (default 20, max 50)'),
        cursor: z.string().optional().describe('Pagination cursor'),
      },
      { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
      (params: Parameters<typeof handleGetProvenance>[0]) => handleGetProvenance(params, ctx, taskRpc.provenance)
    )

    // 8. manage_projects
    server.tool(
      'manage_projects',
      'Create, rename, or archive projects. Manager only.',
      {
        action: z.enum(['create', 'rename', 'archive']).describe('Action to perform'),
        project_id: z.string().optional().describe('Target project ID (for rename/archive)'),
        name: z.string().optional().describe('Project name (for create/rename)'),
      },
      { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
      ({ action, project_id, name }: { action: 'create' | 'rename' | 'archive'; project_id?: string; name?: string }) =>
        handleManageCatalog('project', { action, id: project_id, name }, ctx, taskRpc.manageCatalog)
    )

    // 9. manage_departments
    server.tool(
      'manage_departments',
      'Create, rename, or archive departments. Manager only.',
      {
        action: z.enum(['create', 'rename', 'archive']).describe('Action to perform'),
        department_id: z.string().optional().describe('Target department ID (for rename/archive)'),
        name: z.string().optional().describe('Department name (for create/rename)'),
      },
      { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false },
      ({ action, department_id, name }: { action: 'create' | 'rename' | 'archive'; department_id?: string; name?: string }) =>
        handleManageCatalog('department', { action, id: department_id, name }, ctx, taskRpc.manageCatalog)
    )

    // 10. subscribe — register webhook for task notifications
    server.tool(
      'subscribe',
      'Register or manage webhook subscriptions for task event notifications.',
      {
        action: z.enum(['create', 'list', 'delete']).describe('Action to perform'),
        project: projectEnum.optional().describe('Project slug (required for create)'),
        url: z.string().optional().describe('Webhook HTTPS URL (required for create)'),
        event_types: z.array(z.string()).optional().describe('Event types to subscribe to (default: ["task.completed"])'),
        subscription_id: z.string().optional().describe('Subscription ID (required for delete)'),
      },
      { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true },
      (params: Parameters<typeof handleSubscribe>[0]) => handleSubscribe(params, ctx, taskRpc.manageWebhooks)
    )

    // 11. discover_agents — list agents with capabilities in a project
    server.tool(
      'discover_agents',
      'List agents and their capabilities in a project. Manager only.',
      {
        project: projectEnum.describe('Project slug'),
        skill: z.string().optional().describe('Filter by skill (e.g. "design", "coding")'),
      },
      { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
      (params: Parameters<typeof handleDiscoverAgents>[0]) => handleDiscoverAgents(params, ctx, taskRpc.discoverAgents)
    )
  }

  registerMemoryTools(server, ctx, taskRpc.memory)

  return server
}
