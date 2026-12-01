import type { Context, Next } from 'hono'
import { countAgentRequest } from '../task-rpc.ts'
import { logger } from '../../_shared/logger.ts'
import type { AgentContext } from '../../_shared/types.ts'

const REQUESTS_PER_MINUTE = 30

type AppEnv = {
  Variables: {
    requestId: string
    agentContext: AgentContext
  }
}

/**
 * Hono middleware that enforces per-agent rate limits.
 *
 * Must run after auth middleware so that `agentContext` is available.
 * Count each authenticated HTTP request against its agent key.
 */
export async function rateLimitMiddleware(c: Context<AppEnv>, next: Next) {
  const agentContext = c.get('agentContext')

  if (!agentContext) {
    // Should never happen if auth middleware runs first
    return c.json(
      { error: { code: 'unauthorized_agent_key', message: 'Missing agent context.' } },
      401
    )
  }

  let count = 0
  try {
    count = await countAgentRequest(c.req.header('Authorization') ?? '')
  } catch {
    logger.warn('Rate limit check failed, allowing request', { agent_key_id: agentContext.keyId })
  }

  if (count > REQUESTS_PER_MINUTE) {
    const retryAfter = 60 - (Math.floor(Date.now() / 1000) % 60) + Math.floor(Math.random() * 5)
    return c.json(
      {
        error: {
          code: 'rate_limited',
          message: 'Rate limit exceeded.',
          recovery: 'Wait and retry after the indicated time.',
          retry_after: retryAfter,
        },
      },
      429
    )
  }

  await next()
}
