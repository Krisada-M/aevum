import type { AgentContext } from '../../_shared/types.ts'
import { mcpError, selfModificationDeniedError, insufficientManagerScopeError, validationError, internalError } from '../../_shared/errors.ts'
import type { ManageGrants } from '../task-rpc.ts'

type ManageAgentPermissionsParams = Parameters<ManageGrants>[0]

export async function handleManageAgentPermissions(
  params: ManageAgentPermissionsParams,
  ctx: AgentContext,
  manageGrants: ManageGrants,
) {
  if (ctx.role !== 'manager') return mcpError(insufficientManagerScopeError())
  if (params.action !== 'list' && params.key_id === ctx.keyId) return mcpError(selfModificationDeniedError())
  if (params.action !== 'list' && !params.permissions?.length) {
    return mcpError(validationError({ permissions: `At least one permission row is required for ${params.action}.` }))
  }

  const { data, error } = await manageGrants(params)
  if (!error) return { content: [{ type: 'text' as const, text: JSON.stringify(data) }] }
  if (error.code === '42501') return mcpError(insufficientManagerScopeError())
  if (error.message === 'self_modification_denied') return mcpError(selfModificationDeniedError())
  if (error.message === 'inactive_target') {
    return mcpError({
      code: 'validation_error',
      message: 'Cannot grant permissions to an inactive key. The key must be activated first.',
      recovery: 'Ask an admin to activate the key via the dashboard, then retry.',
    })
  }
  if (error.code === '22023' || error.code === '22P02') {
    return mcpError(validationError({ permissions: 'Use a valid key UUID and unique project/department scopes.' }))
  }

  return mcpError(internalError('Could not update agent permissions.'))
}
