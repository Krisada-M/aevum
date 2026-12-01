import type { AgentContext } from '../../_shared/types.ts'
import {
  mcpError,
  invalidProjectError,
  insufficientManagerScopeError,
  validationError,
  internalError,
} from '../../_shared/errors.ts'
import type { WritBaseError } from '../../_shared/errors.ts'
import type { ManageWebhooks } from '../task-rpc.ts'

interface SubscribeParams {
  action: 'create' | 'list' | 'delete'
  project?: string
  url?: string
  event_types?: string[]
  subscription_id?: string
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const VALID_EVENT_TYPES = [
  'task.created',
  'task.updated',
  'task.completed',
  'task.failed',
]

export async function handleSubscribe(params: SubscribeParams, ctx: AgentContext, manageWebhooks: ManageWebhooks) {
  if (ctx.role !== 'manager') {
    return mcpError(insufficientManagerScopeError())
  }

  let targetId: string | null = null
  let fields: Parameters<ManageWebhooks>[2] = {}
  if (params.action === 'create') {
    const invalid = createFields(params, ctx)
    if ('error' in invalid) return mcpError(invalid.error)
    fields = invalid.fields
  } else if (params.action === 'delete') {
    if (!params.subscription_id) {
      return mcpError(validationError({ subscription_id: 'Subscription ID is required for delete.' }))
    }
    targetId = params.subscription_id
  }

  const { data, error } = await manageWebhooks(params.action, targetId, fields)
  if (error?.code === '42501') return mcpError(insufficientManagerScopeError())
  if (error?.code === '22023' || error?.code === '22P02') {
    return mcpError(validationError({ _: 'Check the project, URL, event types, and subscription ID.' }))
  }
  if (error || !data || typeof data !== 'object') return mcpError(internalError('Could not manage the subscription.'))

  if (params.action !== 'create') return { content: [{ type: 'text' as const, text: JSON.stringify(data) }] }
  return {
    content: [{
      type: 'text' as const,
      text: JSON.stringify({
        ...data,
        secret: fields.secret,
        _note: 'Store this secret securely — it is used to verify webhook HMAC-SHA256 signatures and will not be shown again.',
      }),
    }],
  }
}

function createFields(params: SubscribeParams, ctx: AgentContext): { error: WritBaseError } | { fields: Parameters<ManageWebhooks>[2] } {
  if (!params.project) {
    return { error: validationError({ project: 'Project is required for creating a subscription.' }) }
  }
  if (!params.url) {
    return { error: validationError({ url: 'Webhook URL is required.' }) }
  }

  try {
    if (new URL(params.url).protocol !== 'https:') {
      return { error: validationError({ url: 'Webhook URL must use HTTPS.' }) }
    }
  } catch {
    return { error: validationError({ url: 'Invalid URL format.' }) }
  }

  const eventTypes = params.event_types ?? ['task.completed']
  for (const et of eventTypes) {
    if (!VALID_EVENT_TYPES.includes(et)) {
      return {
        error: validationError({ event_types: `Invalid event type "${et}". Valid types: ${VALID_EVENT_TYPES.join(', ')}` }),
      }
    }
  }

  const isUuid = UUID_RE.test(params.project)
  const projectPerm = ctx.permissions.find((p) => isUuid ? p.projectId === params.project : p.projectSlug === params.project)
  if (!projectPerm) return { error: invalidProjectError(params.project) }

  // Generate webhook secret for HMAC verification
  const secretBytes = new Uint8Array(32)
  crypto.getRandomValues(secretBytes)
  const secret = Array.from(secretBytes).map((b) => b.toString(16).padStart(2, '0')).join('')

  return { fields: { project_id: projectPerm.projectId, url: params.url, event_types: eventTypes, secret } }
}
