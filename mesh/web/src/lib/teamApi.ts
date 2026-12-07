import {
  API_ORIGIN,
  ApiError,
  apiRequest,
  loadStoredSession,
  refreshSessionOnce,
  saveStoredSession,
} from '@/lib/api'
import type {
  AddTeamMemberRequest,
  AuditChainVerification,
  ConnectorProvider,
  ConnectorStatus,
  CreateRelayRegionRequest,
  CreateTeamRequest,
  CreateTeamResponse,
  LicenseStatus,
  RelayRegionInfo,
  RelayRegionsResponse,
  RotateConnectorSecretRequest,
  RotateConnectorSecretResponse,
  TeamAuditEntry,
  TeamAuditQuery,
  TeamAuditResponse,
  TeamConnectorsResponse,
  TeamMemberRecord,
  TeamMembersResponse,
  TeamSummary,
  TeamsListResponse,
  UpdateTeamMemberRoleRequest,
} from '@/types/team'

function encodeSegment(value: string, label: string): string {
  const trimmed = value.trim()
  if (!trimmed) {
    throw new Error(`${label}不能为空`)
  }
  return encodeURIComponent(trimmed)
}

async function fetchAuthenticatedText(
  path: string,
  accept: string,
  signal?: AbortSignal,
  retried = false,
): Promise<string> {
  const headers: Record<string, string> = { Accept: accept }
  const session = loadStoredSession()
  const hadAccessToken = Boolean(session?.accessToken)
  if (session?.accessToken) {
    headers.Authorization = `Bearer ${session.accessToken}`
  }

  const res = await fetch(`${API_ORIGIN}/api/v1${path}`, {
    method: 'GET',
    headers,
    signal,
  })

  if (res.status === 401 && !retried) {
    if (signal?.aborted) {
      throw new DOMException('Request aborted', 'AbortError')
    }
    const latest = loadStoredSession()
    if (!hadAccessToken || !latest) {
      throw new ApiError('登录会话已过期，请重新登录', 401)
    }
    if (!latest.refreshToken) {
      saveStoredSession(null)
      throw new ApiError('登录会话已过期，请重新登录', 401)
    }
    const refreshed = await refreshSessionOnce()
    if (signal?.aborted) {
      throw new DOMException('Request aborted', 'AbortError')
    }
    if (refreshed?.accessToken && loadStoredSession()?.accessToken) {
      return fetchAuthenticatedText(path, accept, signal, true)
    }
    throw new ApiError('登录会话已过期，请重新登录', 401)
  }

  const text = await res.text()
  if (!res.ok) {
    let errMsg = `请求失败 (HTTP ${res.status})`
    if (text) {
      try {
        const parsed = JSON.parse(text) as { error?: unknown }
        if (parsed && typeof parsed.error === 'string' && parsed.error.trim()) {
          errMsg = parsed.error
        }
      } catch {
        // leave generic status message
      }
    }
    throw new ApiError(errMsg, res.status)
  }

  return text
}

export const teamApi = {
  async listTeams(): Promise<TeamSummary[]> {
    const res = await apiRequest<TeamsListResponse>('/teams')
    return res?.teams ?? []
  },

  async createTeam(payload: CreateTeamRequest): Promise<TeamSummary> {
    const res = await apiRequest<CreateTeamResponse>('/teams', {
      method: 'POST',
      body: payload,
    })
    return res.team
  },

  async listMembers(teamId: string): Promise<TeamMemberRecord[]> {
    const id = encodeSegment(teamId, '团队 ID')
    const res = await apiRequest<TeamMembersResponse>(`/teams/${id}/members`)
    return res?.members ?? []
  },

  async addMember(teamId: string, payload: AddTeamMemberRequest): Promise<void> {
    const id = encodeSegment(teamId, '团队 ID')
    await apiRequest<unknown>(`/teams/${id}/members`, {
      method: 'POST',
      body: payload,
    })
  },

  async updateMemberRole(
    teamId: string,
    memberId: string,
    payload: UpdateTeamMemberRoleRequest,
  ): Promise<void> {
    const tId = encodeSegment(teamId, '团队 ID')
    const mId = encodeSegment(memberId, '成员 ID')
    await apiRequest<unknown>(`/teams/${tId}/members/${mId}`, {
      method: 'PATCH',
      body: payload,
    })
  },

  async removeMember(teamId: string, memberId: string): Promise<void> {
    const tId = encodeSegment(teamId, '团队 ID')
    const mId = encodeSegment(memberId, '成员 ID')
    await apiRequest<unknown>(`/teams/${tId}/members/${mId}`, {
      method: 'DELETE',
    })
  },

  async listAudit(
    teamId: string,
    query: TeamAuditQuery = {},
  ): Promise<{ entries: TeamAuditEntry[]; nextBeforeSeq: number }> {
    const id = encodeSegment(teamId, '团队 ID')
    const params = new URLSearchParams()
    const action = query.action?.trim()
    const actor = query.actor?.trim()
    const beforeSeq = Number.isFinite(query.beforeSeq) && (query.beforeSeq ?? 0) > 0
      ? Math.floor(query.beforeSeq as number)
      : 0
    const limitRaw = Number.isFinite(query.limit) ? Math.floor(query.limit as number) : 50
    const limit = Math.min(200, Math.max(1, limitRaw))

    params.set('action', action ?? '')
    params.set('actor', actor ?? '')
    params.set('beforeSeq', String(beforeSeq))
    params.set('limit', String(limit))

    const res = await apiRequest<TeamAuditResponse>(`/teams/${id}/audit?${params.toString()}`)
    return {
      entries: res?.entries ?? [],
      nextBeforeSeq: typeof res?.nextBeforeSeq === 'number' ? res.nextBeforeSeq : 0,
    }
  },

  async verifyAuditChain(teamId: string): Promise<AuditChainVerification> {
    const id = encodeSegment(teamId, '团队 ID')
    return apiRequest<AuditChainVerification>(`/teams/${id}/audit/verify`)
  },

  async exportAuditNdjson(teamId: string, limit = 1000, signal?: AbortSignal): Promise<string> {
    const id = encodeSegment(teamId, '团队 ID')
    const safeLimit = Number.isFinite(limit) ? Math.min(1000, Math.max(1, Math.floor(limit))) : 1000
    return fetchAuthenticatedText(
      `/teams/${id}/audit/export?limit=${safeLimit}`,
      'application/x-ndjson, text/plain',
      signal,
    )
  },

  async listConnectors(teamId: string): Promise<ConnectorStatus[]> {
    const id = encodeSegment(teamId, '团队 ID')
    const res = await apiRequest<TeamConnectorsResponse>(`/teams/${id}/connectors`)
    return res?.connectors ?? []
  },

  async rotateConnectorSecret(
    teamId: string,
    provider: ConnectorProvider,
    payload: RotateConnectorSecretRequest,
  ): Promise<RotateConnectorSecretResponse> {
    const tId = encodeSegment(teamId, '团队 ID')
    const p = encodeSegment(provider, '连接器类型')
    return apiRequest<RotateConnectorSecretResponse>(
      `/teams/${tId}/connectors/${p}/secret`,
      {
        method: 'PUT',
        body: payload,
      },
    )
  },

  async listRecommendedRelays(): Promise<RelayRegionInfo[]> {
    const res = await apiRequest<RelayRegionsResponse>('/relays/recommended')
    return res?.relays ?? []
  },

  async listAdminRelays(): Promise<RelayRegionInfo[]> {
    const res = await apiRequest<RelayRegionsResponse>('/admin/relays')
    return res?.relays ?? []
  },

  async createAdminRelay(payload: CreateRelayRegionRequest): Promise<void> {
    await apiRequest<unknown>('/admin/relays', {
      method: 'POST',
      body: payload,
    })
  },

  async deleteAdminRelay(relayId: string): Promise<void> {
    const id = encodeSegment(relayId, '中继区域 ID')
    await apiRequest<unknown>(`/admin/relays/${id}`, {
      method: 'DELETE',
    })
  },

  async getLicenseStatus(): Promise<LicenseStatus | null> {
    try {
      return await apiRequest<LicenseStatus>('/license/status')
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) {
        try {
          return await apiRequest<LicenseStatus>('/admin/license')
        } catch (fallbackErr) {
          if (
            fallbackErr instanceof ApiError &&
            (fallbackErr.status === 404 || fallbackErr.status === 403)
          ) {
            return null
          }
          throw fallbackErr
        }
      }
      if (err instanceof ApiError && err.status === 403) {
        return null
      }
      throw err
    }
  },
}
