import type {
  AdminCreateUserRequest,
  AdminSharesListResponse,
  AdminUpdateUserRequest,
  AdminUsersListResponse,
  AlertEventInfo,
  AlertEventsListResponse,
  AlertRulesConfig,
  AuthRequest,
  AuthResponse,
  ChangePasswordRequest,
  ChangePasswordResponse,
  CreateShareRequest,
  DashboardStats,
  NodeInfo,
  NodeSelfPolicy,
  NodesListResponse,
  OkResponse,
  PasskeyChallengeResponse,
  PasskeyInfo,
  PasskeysListResponse,
  RedeemShareRequest,
  ServerSettings,
  ShareCodeInfo,
  ShareGrantInfo,
  SharesListResponse,
  TOTPEnableResponse,
  TOTPSetupResponse,
  UserInfo,
  WatchCatalog,
  WatchTokenResponse,
} from '@/types/api'

export class ApiError extends Error {
  status: number
  totpRequired: boolean

  constructor(message: string, status: number, totpRequired = false) {
    super(message)
    this.name = 'ApiError'
    this.status = status
    this.totpRequired = totpRequired
  }
}

export interface StoredAuthSession {
  accessToken: string
  refreshToken: string
  expiresAt: number
  serverPublicKey: string
  user: UserInfo
}

export const AUTH_STORAGE_KEY = 'sshmon.mesh.auth'

// Optional build-time API origin (e.g. https://api.sshmon.com). Defaults to '' (same-origin Nginx proxy).
export const API_ORIGIN = (import.meta.env.VITE_API_BASE_URL ?? '').trim().replace(/\/+$/, '')

function apiURL(path: string): string {
  return `${API_ORIGIN}/api/v1${path}`
}

type SessionListener = (session: StoredAuthSession | null) => void

let sessionListener: SessionListener | null = null
let refreshInFlight: Promise<StoredAuthSession | null> | null = null

export function onSessionChanged(listener: SessionListener) {
  sessionListener = listener
}

export function loadStoredSession(): StoredAuthSession | null {
  try {
    const raw = localStorage.getItem(AUTH_STORAGE_KEY)
    if (!raw) return null
    const parsed = JSON.parse(raw) as StoredAuthSession
    if (!parsed?.accessToken || !parsed?.user) return null
    return parsed
  } catch {
    return null
  }
}

export function saveStoredSession(session: StoredAuthSession | null) {
  try {
    if (!session) {
      localStorage.removeItem(AUTH_STORAGE_KEY)
    } else {
      localStorage.setItem(AUTH_STORAGE_KEY, JSON.stringify(session))
    }
  } catch {
    // ignore storage failures
  }
  sessionListener?.(session)
}

async function performRefresh(): Promise<StoredAuthSession | null> {
  const current = loadStoredSession()
  if (!current?.refreshToken) {
    if (current) saveStoredSession(null)
    return null
  }
  const attemptedToken = current.refreshToken

  try {
    const res = await fetch(apiURL('/auth/refresh'), {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ refreshToken: attemptedToken }),
    })

    if (!res.ok) {
      if (loadStoredSession()?.refreshToken === attemptedToken) {
        saveStoredSession(null)
      }
      return null
    }

    const data = (await res.json()) as AuthResponse
    // Do not resurrect a logged-out session or clobber a newer login.
    if (loadStoredSession()?.refreshToken !== attemptedToken) {
      return null
    }
    const next: StoredAuthSession = {
      accessToken: data.accessToken,
      refreshToken: data.refreshToken,
      expiresAt: data.expiresAt,
      serverPublicKey: data.serverPublicKey,
      user: data.user,
    }
    saveStoredSession(next)
    return next
  } catch {
    if (loadStoredSession()?.refreshToken === attemptedToken) {
      saveStoredSession(null)
    }
    return null
  }
}

export async function refreshSessionOnce(): Promise<StoredAuthSession | null> {
  if (!refreshInFlight) {
    refreshInFlight = performRefresh().finally(() => {
      refreshInFlight = null
    })
  }
  return refreshInFlight
}

interface RequestOptions {
  method?: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE'
  body?: unknown
  skipAuth?: boolean
  retried?: boolean
}

export async function apiRequest<T>(path: string, options: RequestOptions = {}): Promise<T> {
  const { method = 'GET', body, skipAuth = false, retried = false } = options
  const headers: Record<string, string> = {
    Accept: 'application/json',
  }

  if (body !== undefined) {
    headers['Content-Type'] = 'application/json'
  }

  if (!skipAuth) {
    const session = loadStoredSession()
    if (session?.accessToken) {
      headers.Authorization = `Bearer ${session.accessToken}`
    }
  }

  const res = await fetch(apiURL(path), {
    method,
    headers,
    body: body !== undefined ? JSON.stringify(body) : undefined,
  })

  if (res.status === 401 && !skipAuth && !retried) {
    const refreshed = await refreshSessionOnce()
    if (refreshed?.accessToken) {
      return apiRequest<T>(path, { ...options, retried: true })
    }
    throw new ApiError('登录会话已过期，请重新登录', 401)
  }

  const text = await res.text()
  let parsed: unknown = null
  if (text) {
    try {
      parsed = JSON.parse(text)
    } catch {
      parsed = null
    }
  }

  if (!res.ok) {
    const errMsg =
      parsed && typeof parsed === 'object' && 'error' in parsed && typeof (parsed as { error?: unknown }).error === 'string'
        ? (parsed as { error: string }).error
        : `请求失败 (HTTP ${res.status})`
    const totpReq = Boolean(
      parsed && typeof parsed === 'object' && 'totpRequired' in parsed && (parsed as { totpRequired?: unknown }).totpRequired,
    )
    throw new ApiError(errMsg, res.status, totpReq)
  }

  return parsed as T
}

export const api = {
  auth: {
    login: (payload: AuthRequest) =>
      apiRequest<AuthResponse>('/auth/login', { method: 'POST', body: payload, skipAuth: true }),
    register: (payload: AuthRequest) =>
      apiRequest<AuthResponse>('/auth/register', { method: 'POST', body: payload, skipAuth: true }),
    logout: (refreshToken: string) =>
      apiRequest<OkResponse>('/auth/logout', {
        method: 'POST',
        body: { refreshToken },
        skipAuth: true,
      }),
    refresh: (refreshToken: string) =>
      apiRequest<AuthResponse>('/auth/refresh', {
        method: 'POST',
        body: { refreshToken },
        skipAuth: true,
      }),
    me: () => apiRequest<UserInfo>('/auth/me'),
    changePassword: (payload: ChangePasswordRequest) =>
      apiRequest<ChangePasswordResponse>('/auth/password', { method: 'POST', body: payload }),
    totpSetup: () => apiRequest<TOTPSetupResponse>('/auth/totp/setup', { method: 'POST' }),
    totpEnable: (payload: { password: string; code: string }) =>
      apiRequest<TOTPEnableResponse>('/auth/totp/enable', { method: 'POST', body: payload }),
    totpDisable: (payload: { password: string; code: string }) =>
      apiRequest<OkResponse>('/auth/totp/disable', { method: 'POST', body: payload }),
    updateSecurity: (payload: { requireNodeApproval: boolean }) =>
      apiRequest<UserInfo>('/auth/security', { method: 'PUT', body: payload }),
    listPasskeys: async (): Promise<PasskeyInfo[]> => {
      const res = await apiRequest<PasskeysListResponse>('/auth/passkeys')
      return res.passkeys ?? []
    },
    beginPasskeyRegistration: (name?: string) =>
      apiRequest<PasskeyChallengeResponse>('/auth/passkeys/register/begin', {
        method: 'POST',
        body: { name },
      }),
    finishPasskeyRegistration: (payload: {
      challengeId: string
      name: string
      credential: unknown
    }) =>
      apiRequest<PasskeyInfo>('/auth/passkeys/register/finish', {
        method: 'POST',
        body: payload,
      }),
    renamePasskey: (id: string, name: string) =>
      apiRequest<PasskeyInfo>(`/auth/passkeys/${encodeURIComponent(id)}`, {
        method: 'PATCH',
        body: { name },
      }),
    deletePasskey: (id: string) =>
      apiRequest<OkResponse>(`/auth/passkeys/${encodeURIComponent(id)}`, {
        method: 'DELETE',
      }),
    beginPasskeyLogin: (username?: string) =>
      apiRequest<PasskeyChallengeResponse>('/auth/passkeys/login/begin', {
        method: 'POST',
        body: username ? { username } : {},
        skipAuth: true,
      }),
    finishPasskeyLogin: (payload: { challengeId: string; credential: unknown }) =>
      apiRequest<AuthResponse>('/auth/passkeys/login/finish', {
        method: 'POST',
        body: payload,
        skipAuth: true,
      }),
  },

  nodes: {
    list: async (): Promise<NodeInfo[]> => {
      const res = await apiRequest<NodesListResponse>('/nodes')
      return res.nodes ?? []
    },
    approve: (id: string, approved: boolean) =>
      apiRequest<NodeInfo>(`/nodes/${encodeURIComponent(id)}/approve`, {
        method: 'POST',
        body: { approved },
      }),
    rename: (id: string, name: string) =>
      apiRequest<NodeInfo>(`/nodes/${encodeURIComponent(id)}`, {
        method: 'PUT',
        body: { name },
      }),
    updatePolicy: (id: string, policy: NodeSelfPolicy) =>
      apiRequest<NodeInfo>(`/nodes/${encodeURIComponent(id)}/policy`, {
        method: 'PUT',
        body: policy,
      }),
    remove: (id: string) =>
      apiRequest<OkResponse>(`/nodes/${encodeURIComponent(id)}`, {
        method: 'DELETE',
      }),
  },

  shares: {
    list: async () => {
      const res = await apiRequest<SharesListResponse>('/shares')
      return {
        created: res.created ?? [],
        grantsGiven: res.grantsGiven ?? [],
        grantsReceived: res.grantsReceived ?? [],
      }
    },
    create: (payload: CreateShareRequest) =>
      apiRequest<ShareCodeInfo>('/shares', { method: 'POST', body: payload }),
    revokeCode: (id: string) =>
      apiRequest<OkResponse>(`/shares/${encodeURIComponent(id)}/revoke`, { method: 'POST' }),
    redeem: (payload: RedeemShareRequest) =>
      apiRequest<ShareGrantInfo>('/shares/redeem', { method: 'POST', body: payload }),
    revokeGrant: (id: string) =>
      apiRequest<OkResponse>(`/grants/${encodeURIComponent(id)}/revoke`, { method: 'POST' }),
  },

  snapshots: {
    getCatalog: async (): Promise<WatchCatalog> => {
      const res = await apiRequest<WatchCatalog>('/watch/snapshots')
      return {
        schemaVersion: res?.schemaVersion ?? 1,
        generatedAt: res?.generatedAt ?? Date.now(),
        hosts: res?.hosts ?? [],
      }
    },
  },

  watch: {
    createToken: () => apiRequest<WatchTokenResponse>('/watch/token', { method: 'POST' }),
    revokeToken: () => apiRequest<OkResponse>('/watch/token', { method: 'DELETE' }),
  },

  admin: {
    stats: async (): Promise<DashboardStats> => {
      const res = await apiRequest<DashboardStats>('/admin/stats')
      return {
        ...res,
        natDistribution: res.natDistribution ?? {},
      }
    },
    listUsers: async (): Promise<UserInfo[]> => {
      const res = await apiRequest<AdminUsersListResponse>('/admin/users')
      return res.users ?? []
    },
    createUser: (payload: AdminCreateUserRequest) =>
      apiRequest<UserInfo>('/admin/users', { method: 'POST', body: payload }),
    updateUser: (id: string, payload: AdminUpdateUserRequest) =>
      apiRequest<UserInfo>(`/admin/users/${encodeURIComponent(id)}`, {
        method: 'PATCH',
        body: payload,
      }),
    deleteUser: (id: string) =>
      apiRequest<OkResponse>(`/admin/users/${encodeURIComponent(id)}`, {
        method: 'DELETE',
      }),
    resetUserTotp: (id: string) =>
      apiRequest<UserInfo>(`/admin/users/${encodeURIComponent(id)}/reset-totp`, {
        method: 'POST',
      }),
    listNodes: async (): Promise<NodeInfo[]> => {
      const res = await apiRequest<NodesListResponse>('/admin/nodes')
      return res.nodes ?? []
    },
    deleteNode: (id: string) =>
      apiRequest<OkResponse>(`/admin/nodes/${encodeURIComponent(id)}`, {
        method: 'DELETE',
      }),
    listShares: async () => {
      const res = await apiRequest<AdminSharesListResponse>('/admin/shares')
      return {
        shares: res.shares ?? [],
        grants: res.grants ?? [],
      }
    },
    revokeShare: (id: string) =>
      apiRequest<OkResponse>(`/admin/shares/${encodeURIComponent(id)}/revoke`, {
        method: 'POST',
      }),
    getSettings: () => apiRequest<ServerSettings>('/admin/settings'),
    updateSettings: (payload: ServerSettings) =>
      apiRequest<ServerSettings>('/admin/settings', {
        method: 'PUT',
        body: payload,
      }),
  },

  alerts: {
    getRules: () => apiRequest<AlertRulesConfig>('/alerts/rules'),
    updateRules: (payload: Partial<AlertRulesConfig>) =>
      apiRequest<AlertRulesConfig>('/alerts/rules', {
        method: 'PUT',
        body: payload,
      }),
    listEvents: async (limit = 50): Promise<AlertEventInfo[]> => {
      const res = await apiRequest<AlertEventsListResponse>(`/alerts/events?limit=${limit}`)
      return res.events ?? []
    },
  },
}
