import { unauthorizedError } from './errors.ts'

const KEY_PREFIX_RE = /^Bearer wb_([0-9a-f-]{36})_([0-9a-f]{64})$/

/**
 * Parse an agent key from the Authorization header.
 * Expected format: `Bearer wb_<uuid>_<64-hex-chars>`
 */
export function parseAgentKey(authHeader: string): { keyId: string; secret: string } {
  const match = authHeader.match(KEY_PREFIX_RE)
  if (!match) {
    throw unauthorizedError()
  }
  return { keyId: match[1], secret: match[2] }
}

/**
 * SHA-256 hash a secret string, returning the hex digest.
 */
export async function hashSecret(secret: string): Promise<string> {
  const data = new TextEncoder().encode(secret)
  const hashBuffer = await crypto.subtle.digest('SHA-256', data)
  const hashArray = new Uint8Array(hashBuffer)
  return Array.from(hashArray)
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
}

/**
 * Generate a new agent key with all derived fields.
 */
export async function generateAgentKey(): Promise<{
  fullKey: string
  keyId: string
  secret: string
  keyHash: string
  keyPrefix: string
}> {
  const randomBytes = new Uint8Array(32)
  crypto.getRandomValues(randomBytes)
  const secret = Array.from(randomBytes)
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')

  const keyId = crypto.randomUUID()
  const keyHash = await hashSecret(secret)
  const keyPrefix = secret.slice(0, 8)

  return {
    fullKey: `wb_${keyId}_${secret}`,
    keyId,
    secret,
    keyHash,
    keyPrefix,
  }
}
