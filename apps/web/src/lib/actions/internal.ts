

import { logger, parseSupabaseError } from '@/lib/logger'
import { reportError } from '@/lib/error-report'
import type { ActionResult } from '@/lib/types/actions'

export async function withAction<T = void>(
  actionName: string,
  userId: string | undefined,
  fn: () => Promise<ActionResult<T>>,
): Promise<ActionResult<T>> {
  // 데모 배포본 — withAction을 거치는 액션은 전부 스태프 쓰기(생성/수정/삭제) 계열이라,
  // 한 곳만 막으면 방문자가 데모 데이터를 바꾸거나 지울 수 없다.
  if (process.env.DEMO_MODE === 'true') {
    logger.warn(`${actionName}:demo-blocked`, { action: actionName, userId })
    return { success: false, error: '데모 환경에서는 데이터 변경이 제한되어 있습니다.' }
  }

  const start = Date.now()
  const requestId = crypto.randomUUID().slice(0, 8)

  logger.info(`${actionName}:start`, { action: actionName, userId, requestId })

  try {
    const result = await fn()
    const duration = Date.now() - start

    if (result.success) {
      logger.info(`${actionName}:done`, { action: actionName, userId, duration, requestId })
    } else {
      logger.warn(`${actionName}:fail`, {
        action: actionName, userId, duration, error: result.error, requestId,
      })
    }

    return result
  } catch (e) {
    const duration = Date.now() - start
    const parsed = parseSupabaseError(e)

    logger.error(`${actionName}:error`, {
      action:      actionName,
      userId,
      duration,
      error:       e,
      supabaseCode: parsed.code,
      requestId,
    })

    // 개발자 유입: DB 저장 + Slack 알림 (실패해도 무시)
    void reportError({
      source:  'server',
      message: `${actionName}: ${parsed.message}`,
      userId,
      context: { supabaseCode: parsed.code, requestId, duration },
    })

    return { success: false, error: parsed.message }
  }
}
