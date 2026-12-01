import type { AgentContext } from '../../_shared/types.ts'
import {
  insufficientManagerScopeError, internalError, invalidDepartmentError, invalidProjectError, mcpError, validationError,
} from '../../_shared/errors.ts'
import { generateSlug } from '../../_shared/slug.ts'
import type { CatalogKind, ManageCatalog } from '../task-rpc.ts'

interface ManageCatalogParams {
  action: Parameters<ManageCatalog>[1]
  id?: string
  name?: string
}

const LABEL: Record<CatalogKind, string> = { project: 'Project', department: 'Department' }

export async function handleManageCatalog(
  kind: CatalogKind, params: ManageCatalogParams, ctx: AgentContext, manageCatalog: ManageCatalog,
) {
  if (ctx.role !== 'manager') return mcpError(insufficientManagerScopeError())

  const { action, id } = params
  const idField = `${kind}_id`
  if (action !== 'create' && !id) {
    return mcpError(validationError({ [idField]: `${idField} is required for ${action}.` }))
  }

  let fields: Parameters<ManageCatalog>[3] = {}
  if (action !== 'archive') {
    const name = params.name?.trim()
    if (!name) return mcpError(validationError({ name: `${LABEL[kind]} name is required.` }))
    try {
      fields = { name, slug: generateSlug(name) }
    } catch (err) {
      return mcpError(validationError({ name: (err as Error).message }))
    }
  }

  const { data, error } = await manageCatalog(kind, action, action === 'create' ? null : id ?? null, fields)
  if (error?.code === '42501') return mcpError(insufficientManagerScopeError())
  if (error?.message === 'catalog_not_found') {
    return mcpError(kind === 'project' ? invalidProjectError(id ?? '') : invalidDepartmentError(id ?? ''))
  }
  if (error?.message === 'catalog_name_exists') {
    return mcpError(validationError({ name: `A ${kind} with this name already exists.` }))
  }
  if (error?.code === '22023' || error?.code === '22P02') {
    return mcpError(validationError({ [idField]: `Check the ${idField} and name.` }))
  }
  if (error || !data || typeof data !== 'object') return mcpError(internalError(`Could not manage the ${kind}.`))

  return { content: [{ type: 'text' as const, text: JSON.stringify(data) }] }
}
