import { reactive } from 'vue'
import { apiCall, clearSession, getUsername, hasSession } from '@/api.js'

export const state = reactive({
  authenticated: hasSession(),
  username: getUsername(),
  loading: false,
  loaded: false,
  error: '',
  notice: '',
  status: null,
  radios: [],
  interfaces: [],
  networks: [],
  capabilities: {},
  task: null,
})

let refreshPromise = null

function authFailure(e) {
  if (e?.auth) {
    state.authenticated = false
    state.loaded = false
    clearSession()
    window.dispatchEvent(new Event('wm-auth-expired'))
  }
}

export function setSession(username) {
  state.authenticated = true
  state.username = username
}

export function clearMessages() {
  state.error = ''
  state.notice = ''
}

export function refresh(options = {}) {
  if (refreshPromise) return refreshPromise

  state.loading = true
  if (!options.silent) state.error = ''

  refreshPromise = (async () => {
    try {
      const [status, radios, interfaces, networks] = await Promise.all([
        apiCall('status'),
        apiCall('radios'),
        apiCall('interfaces'),
        apiCall('networks'),
      ])

      state.status = status
      state.radios = radios.radios || []
      state.interfaces = interfaces.interfaces || []
      state.networks = networks.networks || []
      const task = status.task || radios.task || interfaces.task || networks.task || null
      state.task = task ? { ...task, _receivedAt: Date.now() } : null
      state.loaded = true

      const caps = {}
      await Promise.all(
        state.radios.map(async (radio) => {
          try {
            const data = await apiCall('capabilities', { radio: radio.name })
            caps[radio.name] = data
          } catch (e) {
            if (e?.auth) throw e
            caps[radio.name] = { ok: false, error: e.message || String(e) }
          }
        }),
      )
      state.capabilities = caps
    } catch (e) {
      authFailure(e)
      if (!options.silent) state.error = e.message || String(e)
    } finally {
      state.loading = false
      refreshPromise = null
    }
  })()

  return refreshPromise
}

export async function confirmPending() {
  if (!state.task) return
  clearMessages()
  try {
    const result = await apiCall('confirm', { task: state.task.id })
    if (!result.ok) throw new Error(`${result.error}（${result.code}）`)
    state.notice = '配置已确认保留。'
    await refresh({ silent: true })
  } catch (e) {
    authFailure(e)
    state.error = e.message || String(e)
    await refresh({ silent: true })
  }
}

export async function rollbackPending() {
  if (!state.task) return
  clearMessages()
  try {
    const result = await apiCall('rollback', { task: state.task.id })
    if (!result.ok) throw new Error(`${result.error}（${result.code}）`)
    state.notice = '配置已回滚到修改前状态。'
    await refresh({ silent: true })
  } catch (e) {
    authFailure(e)
    state.error = e.message || String(e)
    await refresh({ silent: true })
  }
}

export async function runMutation(method, params, successText) {
  clearMessages()
  try {
    const result = await apiCall(method, params)
    if (!result.ok) {
      const err = new Error(result.error || '操作失败')
      err.code = result.code
      throw err
    }

    if (result.status === 'pending_confirm') {
      // The task banner is the single confirmation surface while pending.
      state.notice = ''
      await refresh({ silent: true })
      return result
    }

    state.notice = successText || '操作成功。'
    await refresh({ silent: true })
    return result
  } catch (e) {
    authFailure(e)
    state.error = e.message || String(e)
    return null
  }
}
