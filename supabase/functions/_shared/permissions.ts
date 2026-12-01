import type { AgentPermission } from './types.ts'

/**
 * A permission grant row — the subset of fields needed for dominance checks.
 */
export type PermissionGrant = {
  project_id?: string
  department_id?: string
  can_read?: boolean
  can_create?: boolean
  can_update?: boolean
  can_assign?: boolean
  can_comment?: boolean
  can_archive?: boolean
}

/**
 * Check if an agent has a specific action for a given project.
 * Used by tool handlers to verify scope access.
 */
export function checkToolScope(
  permissions: AgentPermission[],
  projectId: string,
  action: 'read' | 'create' | 'update' | 'assign' | 'comment' | 'archive',
  departmentId?: string | null,
): boolean {
  const projectPerms = permissions.filter((p) => p.projectId === projectId && !p.isProjectArchived)

  if (projectPerms.length === 0) return false

  return projectPerms.some((p) => {
    // Check department scope
    if (departmentId) {
      if (p.departmentId !== null && p.departmentId !== departmentId) return false
    }

    // Check action
    switch (action) {
      case 'read': return p.canRead
      case 'create': return p.canCreate
      case 'update': return p.canUpdate
      case 'assign': return p.canAssign
      case 'comment': return p.canComment
      case 'archive': return p.canArchive
    }
  })
}
