const SESSION_KEY = 'wifi_manager_rpc_session'
const USER_KEY = 'wifi_manager_rpc_user'
const LOGIN_SID = '00000000000000000000000000000000'

let nextId = 1

export class ApiError extends Error {
  constructor(message, code, auth = false) {
    super(message)
    this.name = 'ApiError'
    this.code = code
    this.auth = auth
  }
}

export function getSession() {
  return sessionStorage.getItem(SESSION_KEY) || ''
}

export function getUsername() {
  return sessionStorage.getItem(USER_KEY) || ''
}

export function clearSession() {
  sessionStorage.removeItem(SESSION_KEY)
  sessionStorage.removeItem(USER_KEY)
}

export function hasSession() {
  return !!getSession()
}

async function rpcCall(session, object, method, params = {}) {
  const body = {
    jsonrpc: '2.0',
    id: nextId++,
    method: 'call',
    params: [session, object, method, params],
  }

  let response
  try {
    response = await fetch('/ubus', {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
    })
  } catch (e) {
    throw new ApiError(`无法连接到路由器：${e.message}`, 'network')
  }

  if (!response.ok) {
    throw new ApiError(`HTTP ${response.status}`, 'http')
  }

  const payload = await response.json()
  if (payload.error) {
    const auth = /access denied|permission/i.test(payload.error.message || '')
    throw new ApiError(payload.error.message || 'RPC 错误', payload.error.code, auth)
  }

  return payload.result || []
}

export async function login(username, password) {
  const result = await rpcCall(LOGIN_SID, 'session', 'login', { username, password })
  if (!result || result[0] !== 0 || !result[1]?.ubus_rpc_session) {
    throw new ApiError('用户名或密码不正确', result?.[0] ?? 'login')
  }

  sessionStorage.setItem(SESSION_KEY, result[1].ubus_rpc_session)
  sessionStorage.setItem(USER_KEY, username)
  return result[1]
}

export async function logout() {
  const sid = getSession()
  clearSession()
  if (!sid) return

  try {
    await rpcCall(sid, 'session', 'destroy', {})
  } catch (e) {
    // 会话可能已经失效；本地清理已完成。
  }
}

export async function apiCall(method, params = {}) {
  const sid = getSession()
  if (!sid) throw new ApiError('请先登录', 'auth', true)

  let result
  try {
    result = await rpcCall(sid, 'wifi.manager', method, params)
  } catch (e) {
    if (e.auth || e.code === 6) {
      clearSession()
      e.auth = true
    }
    throw e
  }

  const [code, data] = result
  if (code === 6) {
    clearSession()
    throw new ApiError('会话已失效，请重新登录', 'auth', true)
  }
  if (code !== 0) {
    throw new ApiError(`ubus 调用失败（${code}）`, code)
  }

  return data
}
