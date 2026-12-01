import type { AgentContext, AgentPermission } from './types.ts'
import type { WritBaseError } from './errors.ts'
import { internalError, invalidDepartmentError, scopeNotAllowedError, validationError } from './errors.ts'

export type DepartmentLookup = (input: string) => Promise<{ data: unknown; error: unknown }>

function parseDepartment(data: unknown): { id: string; isArchived: boolean } | null {
  if (typeof data !== 'object' || data === null || !('id' in data) || typeof data.id !== 'string') return null
  return { id: data.id, isArchived: 'is_archived' in data && data.is_archived === true }
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

type RequiredAction = 'read' | 'create' | 'update' | 'comment' | 'assign'

function hasAction(perm: AgentPermission, action: RequiredAction): boolean {
  switch (action) {
    case 'read': return perm.canRead
    case 'create': return perm.canCreate
    case 'update': return perm.canUpdate
    case 'comment': return perm.canComment
    case 'assign': return perm.canAssign
  }
}

export async function resolveDepartment(
  departmentInput: string,
  projectPerms: AgentPermission[],
  lookupDepartment: DepartmentLookup,
  requiredAction: RequiredAction,
  projectLabel: string,
): Promise<{ departmentId: string } | { error: WritBaseError }> {
  const isDeptUuid = UUID_RE.test(departmentInput)

  const hasProjectWide = projectPerms.some((p) => p.departmentId === null && hasAction(p, requiredAction))
  const deptPerm = projectPerms.find((p) =>
    isDeptUuid
      ? p.departmentId === departmentInput
      : p.departmentSlug === departmentInput
  )

  if (!hasProjectWide && !deptPerm) {
    // Provide helpful error with valid departments for this project
    const validDepts = projectPerms
      .filter((p) => p.departmentSlug && !p.isDepartmentArchived && hasAction(p, requiredAction))
      .map((p) => p.departmentSlug!)
    const validList = [...new Set(validDepts)]
    if (validList.length > 0) {
      return {
        error: {
          code: 'invalid_department',
          message: `Department "${departmentInput}" is not valid for project "${projectLabel}". Valid departments: ${validList.join(', ')}.`,
          recovery: `Use one of the valid departments: ${validList.join(', ')}.`,
        },
      }
    }
    return { error: scopeNotAllowedError(projectLabel, requiredAction === 'update' ? 'update' : requiredAction) }
  }

  if (deptPerm) {
    if (deptPerm.isDepartmentArchived) {
      return { error: invalidDepartmentError(departmentInput) }
    }
    if (!hasAction(deptPerm, requiredAction)) {
      return { error: scopeNotAllowedError(projectLabel, requiredAction) }
    }
    return { departmentId: deptPerm.departmentId! }
  }

  const { data, error } = await lookupDepartment(departmentInput)
  if (error) return { error: internalError('Department lookup failed.') }
  const dept = parseDepartment(data)
  if (!dept || dept.isArchived) {
    return { error: invalidDepartmentError(departmentInput) }
  }
  return { departmentId: dept.id }
}

export async function resolveReadDepartment(
  departmentInput: string | undefined,
  projectPerms: AgentPermission[],
  lookupDepartment: DepartmentLookup,
  ctx: AgentContext,
  projectLabel: string,
): Promise<{ departmentId: string | null } | { error: WritBaseError }> {
  const grants = projectPerms.filter((p) =>
    p.canRead && !p.isDepartmentArchived && (ctx.departmentId === null || p.departmentId === ctx.departmentId)
  )
  if (grants.length === 0) return { error: scopeNotAllowedError(projectLabel, 'read') }
  const selected = departmentInput ?? ctx.departmentId
  if (selected !== null) return await resolveDepartment(selected, grants, lookupDepartment, 'read', projectLabel)
  if (grants.some((p) => p.departmentId === null)) return { departmentId: null }
  if (grants.length === 1) return { departmentId: grants[0].departmentId }
  return { error: validationError({ department: 'Choose a permitted department for this project.' }) }
}
