import type { AgentContext } from '../../_shared/types.ts'
import {
  mcpError,
  invalidProjectError,
  insufficientManagerScopeError,
  internalError,
} from '../../_shared/errors.ts'
import type { DiscoverAgents } from '../task-rpc.ts'

interface DiscoverAgentsParams {
  project: string
  skill?: string
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

export async function handleDiscoverAgents(params: DiscoverAgentsParams, ctx: AgentContext, discoverAgents: DiscoverAgents) {
  if (ctx.role !== 'manager') {
    return mcpError(insufficientManagerScopeError())
  }

  const isUuid = UUID_RE.test(params.project)
  const projectPerm = ctx.permissions.find((p) =>
    isUuid ? p.projectId === params.project : p.projectSlug === params.project
  )
  if (!projectPerm) {
    return mcpError(invalidProjectError(params.project))
  }

  const { data, error } = await discoverAgents(projectPerm.projectId)
  if (error?.code === '42501') return mcpError(insufficientManagerScopeError())
  if (error || !Array.isArray(data)) return mcpError(internalError('Could not discover agents.'))

  // Filter by skill if requested
  const skill = params.skill
  const agents = skill
    ? data.filter((agent) => {
      const skills = agent?.capabilities?.skills
      return Array.isArray(skills) && skills.includes(skill)
    })
    : data

  return {
    content: [{ type: 'text' as const, text: JSON.stringify({ agents }) }],
  }
}
