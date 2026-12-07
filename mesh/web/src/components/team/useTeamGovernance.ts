import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { ApiError } from '@/lib/api'
import { teamApi } from '@/lib/teamApi'
import { useAuthStore } from '@/stores/auth'
import { useToast } from '@/composables/useToast'
import type {
  AuditChainVerification,
  ConnectorStatus,
  LicenseStatus,
  RelayRegionInfo,
  TeamAuditEntry,
  TeamMemberRecord,
  TeamSummary,
} from '@/types/team'
import { formatErrorMessage, sortRelaysRecommended } from '@/components/team/teamFormat'

export function useTeamGovernance() {
  const auth = useAuthStore()
  const { toast } = useToast()

  const teams = ref<TeamSummary[]>([])
  const selectedTeamId = ref('')
  const teamsLoading = ref(false)
  const teamsError = ref('')

  const members = ref<TeamMemberRecord[]>([])
  const membersLoading = ref(false)
  const membersError = ref('')

  const auditEntries = ref<TeamAuditEntry[]>([])
  const auditNextBeforeSeq = ref(0)
  const auditLoading = ref(false)
  const auditLoadingMore = ref(false)
  const auditError = ref('')
  const auditActionFilter = ref('')
  const auditActorFilter = ref('')
  const auditVerification = ref<AuditChainVerification | null>(null)
  const auditVerifying = ref(false)

  const connectors = ref<ConnectorStatus[]>([])
  const connectorsLoading = ref(false)
  const connectorsError = ref('')

  const relays = ref<RelayRegionInfo[]>([])
  const relaysLoading = ref(false)
  const relaysError = ref('')

  const license = ref<LicenseStatus | null>(null)
  const licenseUnavailable = ref(false)
  const licenseLoading = ref(false)
  const licenseError = ref('')

  // Monotonic generation counters guard against stale async races during rapid switches or logout.
  let teamsGen = 0
  let teamScopeGen = 0
  let auditGen = 0
  let verifyGen = 0
  let relayGen = 0
  let licenseGen = 0

  const activeTeam = computed(
    () => teams.value.find((t) => t.id === selectedTeamId.value) ?? null,
  )
  const anyRefreshing = computed(
    () =>
      teamsLoading.value ||
      membersLoading.value ||
      auditLoading.value ||
      connectorsLoading.value ||
      relaysLoading.value ||
      licenseLoading.value,
  )

  function invalidateAllRequests() {
    teamsGen++
    teamScopeGen++
    auditGen++
    verifyGen++
    relayGen++
    licenseGen++
  }

  function clearTeamScopedState(clearFilters = true) {
    members.value = []
    membersLoading.value = false
    membersError.value = ''
    auditEntries.value = []
    auditNextBeforeSeq.value = 0
    auditLoading.value = false
    auditLoadingMore.value = false
    auditError.value = ''
    auditVerification.value = null
    auditVerifying.value = false
    connectors.value = []
    connectorsLoading.value = false
    connectorsError.value = ''
    if (clearFilters) {
      auditActionFilter.value = ''
      auditActorFilter.value = ''
    }
  }

  function clearAllState() {
    invalidateAllRequests()
    teams.value = []
    selectedTeamId.value = ''
    teamsLoading.value = false
    teamsError.value = ''
    clearTeamScopedState(true)
    relays.value = []
    relaysLoading.value = false
    relaysError.value = ''
    license.value = null
    licenseUnavailable.value = false
    licenseLoading.value = false
    licenseError.value = ''
  }

  async function loadTeams(preferredId?: string): Promise<boolean> {
    const gen = ++teamsGen
    if (!auth.isAuthenticated) {
      teamsLoading.value = false
      return false
    }
    const prevId = selectedTeamId.value
    teamsLoading.value = true
    teamsError.value = ''
    try {
      const list = await teamApi.listTeams()
      if (gen !== teamsGen) return false
      teams.value = list
      const targetId = preferredId || selectedTeamId.value
      const nextId = targetId && list.some((t) => t.id === targetId) ? targetId : (list[0]?.id ?? '')
      selectedTeamId.value = nextId
      return nextId !== prevId
    } catch (err) {
      if (gen !== teamsGen) return false
      teamsError.value = formatErrorMessage(err, '加载团队列表失败')
      return false
    } finally {
      if (gen === teamsGen) teamsLoading.value = false
    }
  }

  async function loadAuditPage(teamId: string, reset: boolean) {
    if (!teamId || !auth.isAuthenticated) return
    if (!reset && (auditLoadingMore.value || auditLoading.value || auditNextBeforeSeq.value <= 0)) {
      return
    }
    const scopeGen = teamScopeGen
    const gen = ++auditGen
    if (reset) {
      auditLoading.value = true
      auditLoadingMore.value = false
    } else {
      auditLoadingMore.value = true
    }
    auditError.value = ''
    try {
      const res = await teamApi.listAudit(teamId, {
        action: auditActionFilter.value,
        actor: auditActorFilter.value,
        beforeSeq: reset ? 0 : auditNextBeforeSeq.value,
        limit: 50,
      })
      if (scopeGen !== teamScopeGen || gen !== auditGen) return
      if (reset) {
        auditEntries.value = res.entries
      } else {
        const seen = new Set(auditEntries.value.map((e) => e.seq))
        auditEntries.value = [...auditEntries.value, ...res.entries.filter((e) => !seen.has(e.seq))]
      }
      auditNextBeforeSeq.value = res.nextBeforeSeq
    } catch (err) {
      if (scopeGen !== teamScopeGen || gen !== auditGen) return
      auditError.value = formatErrorMessage(err, '加载审计链记录失败')
    } finally {
      if (scopeGen === teamScopeGen && gen === auditGen) {
        auditLoading.value = false
        auditLoadingMore.value = false
      }
    }
  }

  async function loadTeamScoped(teamId: string, options: { preserveFilters?: boolean } = {}) {
    const { preserveFilters = false } = options
    const gen = ++teamScopeGen
    auditGen++
    verifyGen++
    auditVerifying.value = false
    auditVerification.value = null
    auditLoadingMore.value = false

    if (!teamId || !auth.isAuthenticated) {
      clearTeamScopedState(true)
      return
    }

    if (!preserveFilters) {
      // Clear previous team rows immediately so cross-team records never leak during load or error.
      clearTeamScopedState(true)
    }

    membersLoading.value = true
    membersError.value = ''
    connectorsLoading.value = true
    connectorsError.value = ''

    const membersTask = teamApi
      .listMembers(teamId)
      .then((res) => {
        if (gen === teamScopeGen) members.value = res
      })
      .catch((err) => {
        if (gen === teamScopeGen) membersError.value = formatErrorMessage(err, '加载成员列表失败')
      })
      .finally(() => {
        if (gen === teamScopeGen) membersLoading.value = false
      })

    const connectorsTask = teamApi
      .listConnectors(teamId)
      .then((res) => {
        if (gen === teamScopeGen) connectors.value = res
      })
      .catch((err) => {
        if (gen === teamScopeGen) connectorsError.value = formatErrorMessage(err, '加载连接器状态失败')
      })
      .finally(() => {
        if (gen === teamScopeGen) connectorsLoading.value = false
      })

    await Promise.all([membersTask, connectorsTask, loadAuditPage(teamId, true)])
  }

  async function handleVerifyAudit() {
    const teamId = selectedTeamId.value
    if (!teamId || !auth.isAuthenticated || auditVerifying.value) return
    const scopeGen = teamScopeGen
    const gen = ++verifyGen
    auditVerifying.value = true
    try {
      const result = await teamApi.verifyAuditChain(teamId)
      if (scopeGen !== teamScopeGen || gen !== verifyGen) return
      auditVerification.value = result
      toast({
        title: result.valid ? 'SHA-256 审计链校验通过' : '警告：检测到审计链异常',
        description: result.valid
          ? `已验证 ${result.checkedCount} 条记录，链头序号 #${result.headSeq}`
          : `首个异常条目 #${result.firstBrokenSeq || '?'}：${result.error || '哈希不匹配'}`,
        variant: result.valid ? 'success' : 'destructive',
      })
    } catch (err) {
      if (scopeGen !== teamScopeGen || gen !== verifyGen) return
      toast({
        title: '审计链校验失败',
        description: formatErrorMessage(err, '无法完成完整性校验'),
        variant: 'destructive',
      })
    } finally {
      if (scopeGen === teamScopeGen && gen === verifyGen) {
        auditVerifying.value = false
      }
    }
  }

  async function loadRelays() {
    const gen = ++relayGen
    if (!auth.isAuthenticated) {
      relaysLoading.value = false
      return
    }
    relaysLoading.value = true
    relaysError.value = ''
    try {
      let list: RelayRegionInfo[]
      if (auth.isAdmin) {
        try {
          list = await teamApi.listAdminRelays()
        } catch (adminErr) {
          if (adminErr instanceof ApiError && (adminErr.status === 403 || adminErr.status === 404)) {
            list = await teamApi.listRecommendedRelays()
          } else {
            throw adminErr
          }
        }
      } else {
        list = await teamApi.listRecommendedRelays()
      }
      if (gen !== relayGen) return
      relays.value = sortRelaysRecommended(list)
    } catch (err) {
      if (gen !== relayGen) return
      relaysError.value = formatErrorMessage(err, '加载中继区域列表失败')
    } finally {
      if (gen === relayGen) relaysLoading.value = false
    }
  }

  async function loadLicense() {
    const gen = ++licenseGen
    if (!auth.isAuthenticated || !auth.isAdmin) {
      license.value = null
      licenseUnavailable.value = false
      licenseLoading.value = false
      licenseError.value = ''
      return
    }
    licenseLoading.value = true
    licenseError.value = ''
    licenseUnavailable.value = false
    try {
      const st = await teamApi.getLicenseStatus()
      if (gen !== licenseGen) return
      license.value = st
      licenseUnavailable.value = st === null
    } catch (err) {
      if (gen !== licenseGen) return
      licenseError.value = formatErrorMessage(err, '加载离线授权状态失败')
    } finally {
      if (gen === licenseGen) licenseLoading.value = false
    }
  }

  async function refreshAll() {
    const [teamChanged] = await Promise.all([loadTeams(), loadRelays(), loadLicense()])
    if (!teamChanged && selectedTeamId.value) {
      await loadTeamScoped(selectedTeamId.value, { preserveFilters: true })
    }
  }

  async function refreshAfterTeamMutation() {
    const changed = await loadTeams(selectedTeamId.value)
    if (!changed && selectedTeamId.value) {
      await loadTeamScoped(selectedTeamId.value, { preserveFilters: true })
    }
  }

  async function handleTeamCreated(team: TeamSummary) {
    toast({
      title: '团队已创建',
      description: `「${team.name}」(${team.slug}) 创世审计链 #1 已生成`,
      variant: 'success',
    })
    const changed = await loadTeams(team.id)
    if (!changed && selectedTeamId.value) {
      await loadTeamScoped(selectedTeamId.value, { preserveFilters: false })
    }
  }

  function handleAuditFilter(payload: { action: string; actor: string }) {
    auditActionFilter.value = payload.action
    auditActorFilter.value = payload.actor
    if (selectedTeamId.value) {
      void loadAuditPage(selectedTeamId.value, true)
    }
  }

  watch(selectedTeamId, (nextId) => {
    void loadTeamScoped(nextId, { preserveFilters: false })
  })

  watch(
    () => [auth.isAuthenticated, auth.user?.id ?? '', auth.isAdmin] as const,
    ([isAuthed, userId, isAdmin], [prevAuthed, prevUserId, prevAdmin]) => {
      if (!isAuthed) {
        clearAllState()
        return
      }
      if (!prevAuthed || userId !== prevUserId) {
        clearAllState()
        void Promise.all([loadTeams(), loadRelays(), loadLicense()])
        return
      }
      if (isAdmin !== prevAdmin) {
        void Promise.all([loadRelays(), loadLicense()])
      }
    },
  )

  onMounted(() => {
    if (auth.isAuthenticated) {
      void Promise.all([loadTeams(), loadRelays(), loadLicense()])
    }
  })

  onBeforeUnmount(() => {
    invalidateAllRequests()
  })

  return {
    auth,
    teams,
    selectedTeamId,
    activeTeam,
    teamsLoading,
    teamsError,
    members,
    membersLoading,
    membersError,
    auditEntries,
    auditNextBeforeSeq,
    auditLoading,
    auditLoadingMore,
    auditError,
    auditVerification,
    auditVerifying,
    connectors,
    connectorsLoading,
    connectorsError,
    relays,
    relaysLoading,
    relaysError,
    license,
    licenseUnavailable,
    licenseLoading,
    licenseError,
    anyRefreshing,
    loadAuditPage,
    loadTeamScoped,
    handleVerifyAudit,
    loadRelays,
    refreshAll,
    refreshAfterTeamMutation,
    handleTeamCreated,
    handleAuditFilter,
  }
}
