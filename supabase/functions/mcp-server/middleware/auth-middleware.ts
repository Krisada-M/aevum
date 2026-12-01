import type { Context, Next } from 'hono'
import { authenticateAgent, countAuthFailures } from '../task-rpc.ts'
import { inactiveKeyError, unauthorizedError } from '../../_shared/errors.ts'
import type { AgentContext } from '../../_shared/types.ts'
import { logger } from '../../_shared/logger.ts'
import { getClientIp } from './pre-auth-rate-limit-middleware.ts'

type AppEnv = {
  Variables: {
    requestId: string
    agentContext: AgentContext
  }
}

/**
 * Hono middleware that authenticates every request using agent keys.
 *
 * Extracts the `Authorization: Bearer wb_...` header, verifies the key
 * in PostgreSQL, and attaches the authorized AgentContext.
 */
export async function authMiddleware(c: Context<AppEnv>, next: Next) {
  const authHeader = c.req.header('Authorization')

  if (!authHeader) {
    return c.json(
      {
        error: {
          code: 'unauthorized_agent_key',
          message: 'Invalid or missing agent key.',
          recovery:
            'Provide a valid agent key in the Authorization header as "Bearer wb_<key_id>_<secret>".',
        },
      },
      401
    )
  }

  try {
    const agentContext = await authenticateAgent(authHeader)
    c.set('agentContext', agentContext)
    logger.info('Agent authenticated', { request_id: c.get('requestId'), agent_key_id: agentContext.keyId, role: agentContext.role })
  } catch (err) {
    // Record auth failure for pre-auth rate limiting (fire-and-forget)
    const ip = getClientIp(c)
    countAuthFailures(ip, true).catch(() => {
      logger.warn('Failed to record auth failure', { request_id: c.get('requestId') })
    })

    if (typeof err === 'object' && err !== null && 'code' in err) {
      if (err.code === 'inactive_agent_key') return c.json({ error: inactiveKeyError() }, 403)
      if (err.code === 'unauthorized_agent_key') return c.json({ error: unauthorizedError() }, 401)
    }
    // Unexpected error
    logger.error('Auth middleware error', { request_id: c.get('requestId'), error: String(err) })
    return c.json(
      {
        error: {
          code: 'unauthorized_agent_key',
          message: 'Authentication failed.',
          recovery:
            'Provide a valid agent key in the Authorization header as "Bearer wb_<key_id>_<secret>".',
        },
      },
      401
    )
  }

  await next()
}
