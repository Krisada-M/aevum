import type { LookupDepartment, ReadTopTasks } from '../task-rpc.ts'
import type { AgentContext } from '../../_shared/types.ts'
import {
  mcpError,
  invalidProjectError,
  internalError,
} from '../../_shared/errors.ts'
import { resolveReadDepartment } from '../../_shared/department-resolver.ts'
import { compactTasks, buildSlugMaps } from '../../_shared/task-shape.ts'

interface GetTopTasksParams {
  project: string
  department?: string
  status?: string
  limit?: number
  verbose?: boolean
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

export async function handleGetTopTasks(
  params: GetTopTasksParams,
  ctx: AgentContext,
  lookupDepartment: LookupDepartment,
  readTopTasks: ReadTopTasks
) {
  const activePerms = ctx.permissions.filter((p) => !p.isProjectArchived && (ctx.projectId === null || p.projectId === ctx.projectId))

  // 1. Resolve project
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

  const limit = Math.max(1, Math.min(params.limit || 10, 25))
  let tasks: Awaited<ReturnType<ReadTopTasks>>
  try {
    tasks = await readTopTasks({
      project_id: projectId,
      department_id: department.departmentId,
      status: params.status || null,
      limit,
    })
  } catch {
    return mcpError(internalError('Task database request failed.'))
  }

  return {
    content: [{ type: 'text' as const, text: JSON.stringify({ tasks: params.verbose ? tasks : compactTasks(tasks, buildSlugMaps(ctx.permissions)) }) }],
  }
}
