import type { AgentContext } from '../../_shared/types.ts'
import { generateAgentKey } from '../../_shared/auth.ts'
import { internalError, insufficientManagerScopeError, mcpError, selfModificationDeniedError, validationError } from '../../_shared/errors.ts'
import type { ManageAgentKeys } from '../task-rpc.ts'

interface ManageAgentKeysParams {
  action: Parameters<ManageAgentKeys>[0]
  key_id?: string
  name?: string
  role?: string
  special_prompt?: string
  is_active?: boolean
  project_id?: string
  department_id?: string
  limit?: number
  cursor?: string
}

export async function handleManageAgentKeys(params: ManageAgentKeysParams, ctx: AgentContext, manageKeys: ManageAgentKeys) {
  if (ctx.role !== 'manager') return mcpError(insufficientManagerScopeError())

  const { action, key_id, name, special_prompt, is_active, project_id, department_id, limit, cursor } = params
  if (action !== 'list' && action !== 'create') {
    if (!key_id) return mcpError(validationError({ key_id: `key_id is required for ${action}.` }))
    if (key_id === ctx.keyId) return mcpError(selfModificationDeniedError())
  }
  if (action === 'create' && !name?.trim()) return mcpError(validationError({ name: 'Name is required when creating a key.' }))
  if (action === 'create' && params.role === 'manager') {
    return mcpError({ code: 'validation_error', message: 'Managers can only create worker keys.', recovery: 'Set role to "worker" or omit it.' })
  }
  if (action === 'update' && [name, special_prompt, is_active, project_id, department_id].every(value => value === undefined)) {
    return mcpError(validationError({ _: 'No fields to update.' }))
  }

  const minted = action === 'create' || action === 'rotate' ? await generateAgentKey() : undefined
  let fields: Parameters<ManageAgentKeys>[2] = {}
  if (action === 'list') fields = { limit, cursor }
  if (action === 'create' || action === 'update') fields = { name, special_prompt, project_id, department_id }
  if (action === 'update' && is_active !== undefined) fields.is_active = is_active
  if (minted) {
    fields.key_hash = minted.keyHash
    fields.key_prefix = minted.keyPrefix
  }

  const { data, error } = await manageKeys(action, action === 'create' ? minted?.keyId ?? null : key_id ?? null, fields)
  if (error?.code === '42501') return mcpError(insufficientManagerScopeError())
  if (error?.message === 'self_modification_denied') return mcpError(selfModificationDeniedError())
  if (error?.message === 'human_approval_required') {
    return mcpError(validationError({ is_active: 'Ask a human admin to activate this key via the dashboard.' }))
  }
  if (error?.message === 'key_quota_reached') {
    return mcpError(validationError({ name: 'Agent key quota reached. Ask a workspace admin to remove unused keys.' }))
  }
  if (error?.code === '22023' || error?.code === '22P02' || error?.code === '22007') {
    return mcpError(validationError({ _: 'Check key UUID, cursor, and key fields.' }))
  }
  if (error || !data || typeof data !== 'object') return mcpError(internalError('Could not manage the agent key.'))
  if (!minted) return { content: [{ type: 'text' as const, text: JSON.stringify(data) }] }
  if (!('key_id' in data) || typeof data.key_id !== 'string') return mcpError(internalError('Could not issue the agent key.'))

  return {
    content: [{ type: 'text' as const, text: JSON.stringify({
      ...data,
      full_key: `wb_${data.key_id}_${minted.secret}`,
      warning: 'Store this key securely. It will NOT be shown again.',
      ...('pending_approval' in data && data.pending_approval === true && {
        guidance: 'This key requires human approval before it can be used. An admin must activate it via the dashboard.',
      }),
    }) }],
  }
}
