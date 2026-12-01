import type { ReadProvenance } from '../task-rpc.ts'
import type { AgentContext } from '../../_shared/types.ts'
import { internalError, mcpError, insufficientManagerScopeError, invalidProjectError, scopeNotAllowedError, validationError } from '../../_shared/errors.ts'
import { encodeCursor, decodeCursor } from '../../_shared/pagination.ts'

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

interface GetProvenanceParams {
  project: string
  target_type?: string
  event_category?: string
  limit?: number
  cursor?: string
}

export async function handleGetProvenance(
  params: GetProvenanceParams,
  ctx: AgentContext,
  readProvenance: ReadProvenance
) {
  if (ctx.role !== 'manager') return mcpError(insufficientManagerScopeError())

  // 1. Resolve project
  const isUuid = UUID_RE.test(params.project)
  const projectPerms = ctx.permissions.filter((p) =>
    !p.isProjectArchived && (ctx.projectId === null || p.projectId === ctx.projectId) &&
    (isUuid ? p.projectId === params.project : p.projectSlug === params.project)
  )

  if (projectPerms.length === 0) {
    return mcpError(invalidProjectError(params.project))
  }

  const projectId = projectPerms[0].projectId

  if (ctx.departmentId !== null || !projectPerms.some((p) => p.departmentId === null && p.canRead)) {
    return mcpError(scopeNotAllowedError(params.project, 'read'))
  }

  const limit = Math.max(1, Math.min(Math.trunc(params.limit ?? 20), 50))
  const cursor = params.cursor ? decodeCursor(params.cursor) : null
  if (params.cursor && !cursor) return mcpError(validationError({ cursor: 'Invalid cursor.' }))

  let events: Awaited<ReturnType<ReadProvenance>>
  try {
    events = await readProvenance({
      project_id: projectId,
      target_type: params.target_type ?? null,
      event_category: params.event_category ?? null,
      before_time: cursor?.createdAt ?? null,
      before_id: cursor?.id ?? null,
      limit,
    })
  } catch {
    return mcpError(internalError('The provenance query failed.'))
  }
  let nextCursor: string | null = null
  if (events.length > limit) {
    const lastEvent = events[limit - 1]
    nextCursor = encodeCursor(lastEvent.created_at, lastEvent.id)
    events.length = limit
  }

  return {
    content: [{
      type: 'text' as const,
      text: JSON.stringify({ events, next_cursor: nextCursor }),
    }],
  }
}
