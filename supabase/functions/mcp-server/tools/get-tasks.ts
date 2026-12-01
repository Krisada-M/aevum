import type { LookupDepartment, ReadTaskPage } from '../task-rpc.ts'
import type { AgentContext } from '../../_shared/types.ts'
import {
  mcpError,
  invalidProjectError,
  internalError,
} from '../../_shared/errors.ts'
import { encodeCursor, decodeCursor } from '../../_shared/pagination.ts'
import { resolveReadDepartment } from '../../_shared/department-resolver.ts'
import { compactTasks, buildSlugMaps } from '../../_shared/task-shape.ts'

interface GetTasksParams {
  project: string
  department?: string
  status?: string
  priority?: string
  limit?: number
  cursor?: string
  updated_after?: string
  search?: string
  include_archived?: boolean
  verbose?: boolean
}

// UUID v4 pattern
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

export async function handleGetTasks(
  params: GetTasksParams,
  ctx: AgentContext,
  lookupDepartment: LookupDepartment,
  readTaskPage: ReadTaskPage
) {
  const activePerms = ctx.permissions.filter((p) => !p.isProjectArchived && (ctx.projectId === null || p.projectId === ctx.projectId))

  // 1. Resolve project: accept slug OR UUID
  const isUuid = UUID_RE.test(params.project)
  const projectPerm = activePerms.find((p) =>
    isUuid ? p.projectId === params.project : p.projectSlug === params.project
  )

  if (!projectPerm) {
    return mcpError(invalidProjectError(params.project))
  }

  const projectId = projectPerm.projectId

  const projectPerms = activePerms.filter((p) => p.projectId === projectId)
  const department = await resolveReadDepartment(params.department, projectPerms, lookupDepartment, ctx, params.project)
  if ('error' in department) return mcpError(department.error)

  // 4. Decode cursor if provided
  let cursorCreatedAt: string | null = null
  let cursorId: string | null = null
  if (params.cursor) {
    const decoded = decodeCursor(params.cursor)
    if (decoded) {
      cursorCreatedAt = decoded.createdAt
      cursorId = decoded.id
    }
  }

  // Recheck the page scope and blocker visibility against live grants.
  const limit = Math.max(1, Math.min(params.limit || 20, 50))
  let tasks: Awaited<ReturnType<ReadTaskPage>>
  try {
    tasks = await readTaskPage({
      project_id: projectId,
      department_id: department.departmentId,
      status: params.status || null,
      priority: params.priority || null,
      updated_after: params.updated_after || null,
      cursor_created_at: cursorCreatedAt,
      cursor_id: cursorId,
      limit,
      search: params.search || null,
      include_archived: params.include_archived ?? false,
    })
  } catch {
    return mcpError(internalError('Task database request failed.'))
  }

  // 6. Build next_cursor if results.length == limit
  let nextCursor: string | undefined
  if (tasks.length === limit) {
    const lastRow = tasks[tasks.length - 1]
    nextCursor = encodeCursor(lastRow.created_at, lastRow.id)
  }

  // 7. Return result
  const result: { tasks: unknown[]; next_cursor?: string } = {
    tasks: params.verbose ? tasks : compactTasks(tasks, buildSlugMaps(ctx.permissions)),
  }
  if (nextCursor) {
    result.next_cursor = nextCursor
  }

  return {
    content: [{ type: 'text' as const, text: JSON.stringify(result) }],
  }
}
