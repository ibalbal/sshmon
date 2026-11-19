<script setup lang="ts">
import { computed, onMounted, onUnmounted, reactive, ref, watch } from 'vue'
import { api } from '@/lib/api'
import type {
  AlertEventInfo,
  AlertRuleItem,
  AlertRulesConfig,
  WatchTokenResponse,
} from '@/types/api'
import { useToast } from '@/composables/useToast'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'

type EventFilterTab = 'all' | 'triggered' | 'recovered' | 'offline'

interface RuleFormState {
  enabled: boolean
  cpuEnabled: boolean
  cpuThreshold: number
  memoryEnabled: boolean
  memoryThreshold: number
  diskEnabled: boolean
  diskThreshold: number
  recoveryDelta: number
  consecutiveSamples: number
  cooldownSeconds: number
  offlineEnabled: boolean
  offlineSeconds: number
  offlineRecoverySeconds: number
}

const PAGE_SIZE = 15

const { toast } = useToast()

const loadingRules = ref(true)
const loadingEvents = ref(true)
const refreshing = ref(false)
const saving = ref(false)
const justSaved = ref(false)
let savedTimer: number | undefined

const rulesError = ref('')
const eventsError = ref('')

function createDefaultForm(): RuleFormState {
  return {
    enabled: true,
    cpuEnabled: true,
    cpuThreshold: 90,
    memoryEnabled: true,
    memoryThreshold: 90,
    diskEnabled: true,
    diskThreshold: 90,
    recoveryDelta: 5,
    consecutiveSamples: 3,
    cooldownSeconds: 300,
    offlineEnabled: true,
    offlineSeconds: 30,
    offlineRecoverySeconds: 15,
  }
}

const form = reactive<RuleFormState>(createDefaultForm())
const savedSnapshot = ref<RuleFormState>(createDefaultForm())

const events = ref<AlertEventInfo[]>([])
const activeFilter = ref<EventFilterTab>('all')
const searchQuery = ref('')
const currentPage = ref(1)

// Apple Watch Scoped Token State
const issuedToken = ref<WatchTokenResponse | null>(null)
const creatingToken = ref(false)
const revokeConfirmOpen = ref(false)
const revokingToken = ref(false)
const revokedInSession = ref(false)
const copiedTarget = ref<'token' | 'endpoint' | null>(null)
let copiedTimer: number | undefined

const snapshotsEndpointUrl = computed(() => {
  if (typeof window !== 'undefined' && window.location?.origin) {
    return `${window.location.origin}/v1/snapshots`
  }
  return '/v1/snapshots'
})

function extractRuleEnabled(
  rules: AlertRuleItem[] | undefined | null,
  metric: string,
  fallback: boolean,
): boolean {
  if (!Array.isArray(rules) || rules.length === 0) return fallback
  const found = rules.find((item) => item.metric?.toLowerCase() === metric)
  return found ? Boolean(found.enabled) : fallback
}

function normalizeConfigToForm(cfg?: Partial<AlertRulesConfig> | null): RuleFormState {
  const masterEnabled = cfg?.enabled ?? true
  return {
    enabled: Boolean(masterEnabled),
    cpuEnabled: extractRuleEnabled(cfg?.rules, 'cpu', true),
    cpuThreshold: Number.isFinite(cfg?.cpuThreshold) ? Number(cfg!.cpuThreshold) : 90,
    memoryEnabled: extractRuleEnabled(cfg?.rules, 'memory', true),
    memoryThreshold: Number.isFinite(cfg?.memoryThreshold) ? Number(cfg!.memoryThreshold) : 90,
    diskEnabled: extractRuleEnabled(cfg?.rules, 'disk', true),
    diskThreshold: Number.isFinite(cfg?.diskThreshold) ? Number(cfg!.diskThreshold) : 90,
    recoveryDelta: Number.isFinite(cfg?.recoveryDelta) ? Number(cfg!.recoveryDelta) : 5,
    consecutiveSamples: Number.isFinite(cfg?.consecutiveSamples)
      ? Math.trunc(Number(cfg!.consecutiveSamples))
      : 3,
    cooldownSeconds: Number.isFinite(cfg?.cooldownSeconds)
      ? Math.trunc(Number(cfg!.cooldownSeconds))
      : 300,
    offlineEnabled: cfg?.offlineEnabled ?? true,
    offlineSeconds: Number.isFinite(cfg?.offlineSeconds)
      ? Math.trunc(Number(cfg!.offlineSeconds))
      : 30,
    offlineRecoverySeconds: Number.isFinite(cfg?.offlineRecoverySeconds)
      ? Math.trunc(Number(cfg!.offlineRecoverySeconds))
      : 15,
  }
}

function applyFormState(target: RuleFormState, source: RuleFormState) {
  target.enabled = source.enabled
  target.cpuEnabled = source.cpuEnabled
  target.cpuThreshold = source.cpuThreshold
  target.memoryEnabled = source.memoryEnabled
  target.memoryThreshold = source.memoryThreshold
  target.diskEnabled = source.diskEnabled
  target.diskThreshold = source.diskThreshold
  target.recoveryDelta = source.recoveryDelta
  target.consecutiveSamples = source.consecutiveSamples
  target.cooldownSeconds = source.cooldownSeconds
  target.offlineEnabled = source.offlineEnabled
  target.offlineSeconds = source.offlineSeconds
  target.offlineRecoverySeconds = source.offlineRecoverySeconds
}

const isDirty = computed(() => {
  const s = savedSnapshot.value
  return (
    form.enabled !== s.enabled ||
    form.cpuEnabled !== s.cpuEnabled ||
    Number(form.cpuThreshold) !== s.cpuThreshold ||
    form.memoryEnabled !== s.memoryEnabled ||
    Number(form.memoryThreshold) !== s.memoryThreshold ||
    form.diskEnabled !== s.diskEnabled ||
    Number(form.diskThreshold) !== s.diskThreshold ||
    Number(form.recoveryDelta) !== s.recoveryDelta ||
    Number(form.consecutiveSamples) !== s.consecutiveSamples ||
    Number(form.cooldownSeconds) !== s.cooldownSeconds ||
    form.offlineEnabled !== s.offlineEnabled ||
    Number(form.offlineSeconds) !== s.offlineSeconds ||
    Number(form.offlineRecoverySeconds) !== s.offlineRecoverySeconds
  )
})

function formatCleanNumber(val: number): string {
  if (!Number.isFinite(val)) return '0'
  const rounded = Math.round(val * 10) / 10
  return Number.isInteger(rounded) ? String(rounded) : rounded.toFixed(1)
}

function computeRecoveryThreshold(threshold: number, delta: number): number {
  const th = Number.isFinite(threshold) ? threshold : 0
  const dl = Number.isFinite(delta) ? Math.max(0, delta) : 0
  return Math.max(0, Math.round((th - dl) * 10) / 10)
}

const cpuRecoveryLine = computed(() =>
  formatCleanNumber(computeRecoveryThreshold(form.cpuThreshold, form.recoveryDelta)),
)
const memoryRecoveryLine = computed(() =>
  formatCleanNumber(computeRecoveryThreshold(form.memoryThreshold, form.recoveryDelta)),
)
const diskRecoveryLine = computed(() =>
  formatCleanNumber(computeRecoveryThreshold(form.diskThreshold, form.recoveryDelta)),
)

async function loadRules() {
  loadingRules.value = true
  rulesError.value = ''
  try {
    const cfg = await api.alerts.getRules()
    const normalized = normalizeConfigToForm(cfg)
    applyFormState(form, normalized)
    savedSnapshot.value = { ...normalized }
  } catch (err) {
    rulesError.value = err instanceof Error ? err.message : '加载云端告警策略失败'
  } finally {
    loadingRules.value = false
  }
}

async function loadEvents() {
  loadingEvents.value = true
  eventsError.value = ''
  try {
    const list = await api.alerts.listEvents(100)
    events.value = Array.isArray(list) ? list : []
  } catch (err) {
    eventsError.value = err instanceof Error ? err.message : '加载告警跃迁事件流失败'
  } finally {
    loadingEvents.value = false
  }
}

async function refreshAll(showFeedback = false) {
  refreshing.value = true
  try {
    await Promise.all([loadRules(), loadEvents()])
    if (showFeedback && !rulesError.value && !eventsError.value) {
      toast({
        title: '数据已刷新',
        description: '告警策略与跃迁事件流已同步最新状态',
        variant: 'default',
      })
    }
  } finally {
    refreshing.value = false
  }
}

function resetDirtyChanges() {
  applyFormState(form, savedSnapshot.value)
}

function validateForm(): string | null {
  const checks: Array<[number, number, number, string]> = [
    [Number(form.cpuThreshold), 1, 100, 'CPU 触发阈值需在 1% ~ 100% 之间'],
    [Number(form.memoryThreshold), 1, 100, '内存触发阈值需在 1% ~ 100% 之间'],
    [Number(form.diskThreshold), 1, 100, '磁盘触发阈值需在 1% ~ 100% 之间'],
    [Number(form.recoveryDelta), 0, 50, '恢复回差 Δ 需在 0% ~ 50% 之间'],
    [Number(form.consecutiveSamples), 1, 10000, '连续超限采样次数需在 1 ~ 10000 次之间'],
    [Number(form.cooldownSeconds), 0, 604800, '通知冷却窗口需在 0 ~ 604800 秒之间'],
    [Number(form.offlineSeconds), 1, 86400, '节点离线判定阈值需在 1 ~ 86400 秒之间'],
    [Number(form.offlineRecoverySeconds), 1, 3600, '重连稳定确认时长需在 1 ~ 3600 秒之间'],
  ]

  for (const [val, min, max, message] of checks) {
    if (!Number.isFinite(val) || val < min || val > max) {
      return message
    }
  }
  return null
}

async function saveRules() {
  const validationError = validateForm()
  if (validationError) {
    toast({
      title: '参数超出允许范围',
      description: validationError,
      variant: 'destructive',
    })
    return
  }

  saving.value = true
  justSaved.value = false
  try {
    const cpuTh = Math.round(Number(form.cpuThreshold) * 10) / 10
    const memTh = Math.round(Number(form.memoryThreshold) * 10) / 10
    const diskTh = Math.round(Number(form.diskThreshold) * 10) / 10
    const delta = Math.round(Number(form.recoveryDelta) * 10) / 10
    const samples = Math.trunc(Number(form.consecutiveSamples))
    const cooldown = Math.trunc(Number(form.cooldownSeconds))
    const offlineSec = Math.trunc(Number(form.offlineSeconds))
    const offlineRecSec = Math.trunc(Number(form.offlineRecoverySeconds))

    const rulesPayload: AlertRuleItem[] = [
      {
        metric: 'cpu',
        enabled: form.cpuEnabled,
        threshold: cpuTh,
        recoveryThreshold: computeRecoveryThreshold(cpuTh, delta),
        consecutiveSamples: samples,
        cooldownSeconds: cooldown,
      },
      {
        metric: 'memory',
        enabled: form.memoryEnabled,
        threshold: memTh,
        recoveryThreshold: computeRecoveryThreshold(memTh, delta),
        consecutiveSamples: samples,
        cooldownSeconds: cooldown,
      },
      {
        metric: 'disk',
        enabled: form.diskEnabled,
        threshold: diskTh,
        recoveryThreshold: computeRecoveryThreshold(diskTh, delta),
        consecutiveSamples: samples,
        cooldownSeconds: cooldown,
      },
    ]

    const payload: Partial<AlertRulesConfig> = {
      enabled: form.enabled,
      cpuThreshold: cpuTh,
      memoryThreshold: memTh,
      diskThreshold: diskTh,
      recoveryDelta: delta,
      consecutiveSamples: samples,
      cooldownSeconds: cooldown,
      offlineEnabled: form.offlineEnabled,
      offlineSeconds: offlineSec,
      offlineRecoverySeconds: offlineRecSec,
      rules: rulesPayload,
    }

    const updated = await api.alerts.updateRules(payload)
    const normalized = normalizeConfigToForm(updated)
    applyFormState(form, normalized)
    savedSnapshot.value = { ...normalized }

    justSaved.value = true
    if (savedTimer) window.clearTimeout(savedTimer)
    savedTimer = window.setTimeout(() => {
      justSaved.value = false
    }, 2800)

    toast({
      title: '告警策略已保存',
      description: '7×24 云端状态机已实时应用最新的迟滞防抖策略',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '保存告警策略失败',
      description: err instanceof Error ? err.message : '请检查网络连接或输入参数后重试',
      variant: 'destructive',
    })
  } finally {
    saving.value = false
  }
}

async function handleCreateWatchToken() {
  creatingToken.value = true
  try {
    const res = await api.watch.createToken()
    issuedToken.value = res
    revokedInSession.value = false
    toast({
      title: 'Apple Watch 只读令牌已签发',
      description: '明文令牌仅在本次签发时展示，请立即复制保存',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '签发只读令牌失败',
      description: err instanceof Error ? err.message : '无法签发新的 Watch 快照令牌',
      variant: 'destructive',
    })
  } finally {
    creatingToken.value = false
  }
}

async function confirmRevokeWatchToken() {
  revokingToken.value = true
  try {
    await api.watch.revokeToken()
    issuedToken.value = null
    revokedInSession.value = true
    revokeConfirmOpen.value = false
    toast({
      title: '现有 Watch 令牌已吊销',
      description: '关联的只读快照令牌已失效，表盘直连轮询已阻断',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '吊销令牌失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    revokingToken.value = false
  }
}

async function copyToClipboard(
  text: string,
  target: 'token' | 'endpoint',
  label: string,
) {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text)
    } else {
      const textarea = document.createElement('textarea')
      textarea.value = text
      textarea.style.position = 'fixed'
      textarea.style.opacity = '0'
      document.body.appendChild(textarea)
      textarea.select()
      document.execCommand('copy')
      document.body.removeChild(textarea)
    }
    copiedTarget.value = target
    if (copiedTimer) window.clearTimeout(copiedTimer)
    copiedTimer = window.setTimeout(() => {
      if (copiedTarget.value === target) {
        copiedTarget.value = null
      }
    }, 2000)

    toast({
      title: `已复制${label}`,
      description: target === 'endpoint' ? text : '只读快照令牌已写入系统剪贴板',
      variant: 'success',
    })
  } catch {
    toast({
      title: '复制失败',
      description: '当前浏览器限制剪贴板访问，请手动选中文本复制',
      variant: 'destructive',
    })
  }
}

// Event Timeline Filtering & Formatting
const triggeredCount = computed(
  () => events.value.filter((ev) => ev.kind === 'triggered').length,
)
const recoveredCount = computed(
  () => events.value.filter((ev) => ev.kind === 'recovered').length,
)
const offlineCount = computed(
  () => events.value.filter((ev) => ev.metric === 'offline').length,
)

const filterTabs = computed<Array<{ key: EventFilterTab; label: string; count: number }>>(() => [
  { key: 'all', label: '全部事件', count: events.value.length },
  { key: 'triggered', label: '阈值触发', count: triggeredCount.value },
  { key: 'recovered', label: '自动恢复', count: recoveredCount.value },
  { key: 'offline', label: '仅节点离线', count: offlineCount.value },
])

function formatMetricBadgeLabel(metric?: string): string {
  switch ((metric || '').toLowerCase()) {
    case 'cpu':
      return 'CPU'
    case 'memory':
      return '内存'
    case 'disk':
      return '磁盘'
    case 'offline':
      return '离线'
    default:
      return metric || '未知'
  }
}

const filteredEvents = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return events.value.filter((ev) => {
    if (activeFilter.value === 'triggered' && ev.kind !== 'triggered') return false
    if (activeFilter.value === 'recovered' && ev.kind !== 'recovered') return false
    if (activeFilter.value === 'offline' && ev.metric !== 'offline') return false

    if (!q) return true
    const hostName = (ev.hostName || '').toLowerCase()
    const hostId = (ev.hostID || '').toLowerCase()
    const msg = (ev.message || '').toLowerCase()
    const metricLabel = formatMetricBadgeLabel(ev.metric).toLowerCase()
    return (
      hostName.includes(q) ||
      hostId.includes(q) ||
      msg.includes(q) ||
      metricLabel.includes(q)
    )
  })
})

watch([activeFilter, searchQuery], () => {
  currentPage.value = 1
})

const totalPages = computed(() =>
  Math.max(1, Math.ceil(filteredEvents.value.length / PAGE_SIZE)),
)

const paginatedEvents = computed(() => {
  const safePage = Math.min(Math.max(1, currentPage.value), totalPages.value)
  const start = (safePage - 1) * PAGE_SIZE
  return filteredEvents.value.slice(start, start + PAGE_SIZE)
})

function resetFilters() {
  activeFilter.value = 'all'
  searchQuery.value = ''
  currentPage.value = 1
}

function formatShortHostId(hostID?: string): string {
  const raw = (hostID || '').trim()
  if (!raw) return '—'
  if (raw.length <= 16) return raw
  return `${raw.slice(0, 8)}…${raw.slice(-4)}`
}

function formatMetricComparison(ev: AlertEventInfo): string {
  const metric = (ev.metric || '').toLowerCase()
  const isRecovered = ev.kind === 'recovered'
  const valStr = formatCleanNumber(ev.value)
  const thStr = formatCleanNumber(ev.threshold)

  if (metric === 'offline') {
    if (isRecovered) {
      return `稳定重连 ≥ ${thStr}s`
    }
    return `失联 ${valStr}s / 阈值 > ${thStr}s`
  }

  if (isRecovered) {
    return `回落 ${valStr}% / 恢复线 ≤ ${thStr}%`
  }
  return `实测 ${valStr}% / 阈值 ≥ ${thStr}%`
}

function resolveEventDate(ev: AlertEventInfo): Date | null {
  if (ev.createdAt) {
    const parsed = new Date(ev.createdAt)
    if (!Number.isNaN(parsed.getTime()) && parsed.getFullYear() > 1971) {
      return parsed
    }
  }
  if (ev.sampledAt && ev.sampledAt > 0) {
    const parsed = new Date(ev.sampledAt)
    if (!Number.isNaN(parsed.getTime()) && parsed.getFullYear() > 1971) {
      return parsed
    }
  }
  return null
}

function formatDateTimeExact(isoOrDate?: string | Date | null): string {
  if (!isoOrDate) return '—'
  const d = typeof isoOrDate === 'string' ? new Date(isoOrDate) : isoOrDate
  if (Number.isNaN(d.getTime()) || d.getFullYear() <= 1971) return '—'
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`
}

function formatEventTimestamp(ev: AlertEventInfo): string {
  return formatDateTimeExact(resolveEventDate(ev))
}

function formatEventRelative(ev: AlertEventInfo): string {
  const date = resolveEventDate(ev)
  if (!date) return '—'
  const diffSec = Math.max(0, Math.floor((Date.now() - date.getTime()) / 1000))
  if (diffSec < 10) return '刚刚'
  if (diffSec < 60) return `${diffSec} 秒前`
  if (diffSec < 3600) return `${Math.floor(diffSec / 60)} 分钟前`
  if (diffSec < 86400) return `${Math.floor(diffSec / 3600)} 小时前`
  if (diffSec < 86400 * 30) return `${Math.floor(diffSec / 86400)} 天前`
  return `${Math.floor(diffSec / 86400)} 天前`
}

onMounted(() => {
  void refreshAll(false)
})

onUnmounted(() => {
  if (savedTimer) window.clearTimeout(savedTimer)
  if (copiedTimer) window.clearTimeout(copiedTimer)
})
</script>

<template>
  <div class="flex flex-col gap-4">
    <!-- 1. Editorial Page Header -->
    <header class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
      <div class="min-w-0">
        <div class="flex flex-wrap items-center gap-2.5">
          <h1
            class="text-[21px] font-bold tracking-[-0.025em] text-[#0F172A] dark:text-[#F8FAFC]"
          >
            7×24 云端告警与多端凭证
          </h1>
          <span
            v-if="isDirty"
            class="inline-flex items-center gap-1.5 rounded-full border border-[#D97706]/25 bg-[#FFFBEB] px-2.5 py-0.5 text-[11px] font-semibold text-[#D97706] dark:border-[#FBBF24]/25 dark:bg-amber-500/[0.13] dark:text-[#FBBF24]"
          >
            <span class="h-1.5 w-1.5 rounded-full bg-current" />
            存在未保存修改
          </span>
          <span
            v-else-if="justSaved"
            class="inline-flex items-center gap-1 rounded-full border border-[#059669]/20 bg-[#ECFDF5] px-2.5 py-0.5 text-[11px] font-semibold text-[#059669] dark:border-[#34D399]/25 dark:bg-emerald-500/[0.12] dark:text-[#34D399]"
          >
            <svg
              class="h-3 w-3"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2.4"
              stroke-linecap="round"
              stroke-linejoin="round"
            >
              <path d="M20 6 9 17l-5-5" />
            </svg>
            策略已同步生效
          </span>
        </div>
        <p class="mt-1 text-[12.5px] leading-relaxed text-[#475569] dark:text-[#94A3B8]">
          配置云端常驻迟滞防抖阈值状态机（无需 Mac 开机）、审阅告警跃迁事件流，并管理 Apple Watch 独立只读快照令牌。
        </p>
      </div>

      <div class="flex shrink-0 flex-wrap items-center gap-2">
        <button
          v-if="isDirty"
          type="button"
          class="h-[33px] rounded-[8px] px-2.5 text-[12px] font-medium whitespace-nowrap text-[#64748B] transition-colors hover:bg-slate-900/[0.04] hover:text-[#0F172A] dark:text-[#94A3B8] dark:hover:bg-white/[0.05] dark:hover:text-[#F8FAFC]"
          @click="resetDirtyChanges"
        >
          撤销修改
        </button>

        <button
          type="button"
          :disabled="refreshing"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] bg-white px-3 text-[12.5px] font-medium whitespace-nowrap text-[#0F172A] shadow-[0_1px_2px_rgba(15,23,42,0.03)] transition-colors hover:bg-[#F8FAFC] disabled:cursor-not-allowed disabled:opacity-60 dark:border-white/[0.13] dark:bg-[#141820] dark:text-[#F1F5F9] dark:shadow-none dark:hover:bg-[#1A202C]"
          @click="refreshAll(true)"
        >
          <svg
            :class="['h-3.5 w-3.5 text-[#64748B] dark:text-[#94A3B8]', refreshing ? 'animate-spin' : '']"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.9"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="M21 12a9 9 0 1 1-9-9c2.52 0 4.93 1 6.74 2.74L21 8" />
            <path d="M21 3v5h-5" />
          </svg>
          <span>刷新数据</span>
        </button>

        <button
          type="button"
          :disabled="saving || loadingRules"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-[#0F172A] bg-[#0F172A] px-3.5 text-[12.5px] font-semibold whitespace-nowrap text-white transition-colors hover:bg-[#1E293B] disabled:cursor-not-allowed disabled:opacity-55 dark:border-[#F8FAFC] dark:bg-[#F8FAFC] dark:text-[#090B0E] dark:hover:bg-[#E2E8F0]"
          @click="saveRules"
        >
          <svg
            v-if="saving"
            class="h-3.5 w-3.5 animate-spin"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
          >
            <path d="M21 12a9 9 0 1 1-6.219-8.56" />
          </svg>
          <svg
            v-else
            class="h-3.5 w-3.5"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="M19 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h11l5 5v11a2 2 0 0 1-2 2z" />
            <polyline points="17 21 17 13 7 13 7 21" />
            <polyline points="7 3 7 8 15 8" />
          </svg>
          <span>{{ saving ? '正在保存...' : '保存告警策略' }}</span>
        </button>
      </div>
    </header>

    <!-- Rules Load Error Callout (if initial rules load failed) -->
    <div
      v-if="rulesError"
      class="flex flex-wrap items-center justify-between gap-3 rounded-[10px] border border-[#E11D48]/25 bg-[#FFF1F2] px-4 py-2.5 text-[12.5px] text-[#BE123C] dark:border-[#FB7185]/25 dark:bg-rose-500/[0.12] dark:text-[#FB7185]"
    >
      <div class="flex items-center gap-2">
        <svg
          class="h-4 w-4 shrink-0"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          stroke-linejoin="round"
        >
          <circle cx="12" cy="12" r="10" />
          <line x1="12" y1="8" x2="12" y2="12" />
          <line x1="12" y1="16" x2="12.01" y2="16" />
        </svg>
        <span>告警规则加载异常：{{ rulesError }}</span>
      </div>
      <button
        type="button"
        class="rounded-[6px] border border-current/25 px-2.5 py-1 text-[11.5px] font-semibold whitespace-nowrap hover:bg-black/[0.04] dark:hover:bg-white/[0.06]"
        @click="loadRules"
      >
        重试读取规则
      </button>
    </div>

    <!-- 2. 12-Column Asymmetric Bento Grid (7 + 5) -->
    <section class="grid grid-cols-1 gap-3.5 xl:grid-cols-12">
      <!-- Span 7: 迟滞防抖阈值矩阵 -->
      <div
        class="flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] bg-white p-4 shadow-[0_1px_2px_rgba(15,23,42,0.035)] sm:px-[18px] sm:py-4 xl:col-span-7 dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
      >
        <div>
          <!-- Card Header -->
          <div class="mb-3 flex flex-wrap items-center justify-between gap-2.5">
            <div class="flex flex-wrap items-center gap-2">
              <h2 class="text-[13.5px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
                迟滞防抖阈值矩阵
              </h2>
              <span
                v-if="form.enabled"
                class="inline-flex items-center gap-1.5 rounded-full border border-[#059669]/20 bg-[#ECFDF5] px-2.5 py-0.5 text-[11px] font-semibold whitespace-nowrap text-[#059669] dark:border-[#34D399]/25 dark:bg-emerald-500/[0.12] dark:text-[#34D399]"
              >
                <span class="h-1.5 w-1.5 rounded-full bg-[#059669] dark:bg-[#34D399]" />
                7×24 云端守护已启用
              </span>
              <span
                v-else
                class="inline-flex items-center gap-1.5 rounded-full border border-slate-900/[0.1] bg-[#F1F5F9] px-2.5 py-0.5 text-[11px] font-medium whitespace-nowrap text-[#64748B] dark:border-white/[0.1] dark:bg-white/[0.06] dark:text-[#94A3B8]"
              >
                <span class="h-1.5 w-1.5 rounded-full bg-current" />
                全局指标守护已暂停
              </span>
            </div>

            <!-- Master Toggle: 启用指标阈值告警 -->
            <button
              type="button"
              role="switch"
              :aria-checked="form.enabled"
              class="inline-flex items-center gap-2 rounded-[7px] px-1.5 py-0.5 text-[12px] font-medium text-[#475569] transition-colors hover:text-[#0F172A] dark:text-[#94A3B8] dark:hover:text-[#F8FAFC]"
              @click="form.enabled = !form.enabled"
            >
              <span>启用指标阈值告警</span>
              <span
                :class="[
                  'relative inline-flex h-[18px] w-[32px] shrink-0 items-center rounded-full transition-colors',
                  form.enabled
                    ? 'bg-[#059669] dark:bg-[#34D399]'
                    : 'bg-slate-300 dark:bg-white/[0.16]',
                ]"
              >
                <span
                  :class="[
                    'inline-block h-[14px] w-[14px] rounded-full bg-white shadow-xs transition-transform dark:bg-[#090B0E]',
                    form.enabled ? 'translate-x-[16px]' : 'translate-x-[2px]',
                  ]"
                />
              </span>
            </button>
          </div>

          <!-- Loading Skeleton for Rules -->
          <div
            v-if="loadingRules"
            class="grid grid-cols-1 gap-2.5 sm:grid-cols-2 lg:grid-cols-4"
          >
            <div
              v-for="idx in 4"
              :key="idx"
              class="h-[94px] animate-pulse rounded-[9px] border border-slate-900/[0.06] bg-[#F8FAFC] p-3 dark:border-white/[0.06] dark:bg-[#0B0E13]"
            />
          </div>

          <!-- 4 Crisp Sub-Cards -->
          <div
            v-else
            :class="[
              'grid grid-cols-1 gap-2.5 tabular-nums transition-opacity sm:grid-cols-2 lg:grid-cols-4',
              !form.enabled ? 'opacity-65' : '',
            ]"
          >
            <!-- 1. CPU 负载 -->
            <div
              class="rounded-[9px] border border-slate-900/[0.075] bg-[#F8FAFC] p-3 dark:border-white/[0.075] dark:bg-[#0B0E13]"
            >
              <div class="mb-2 flex items-center justify-between gap-1">
                <span class="text-[12px] font-semibold text-[#475569] dark:text-[#94A3B8]">
                  CPU 负载
                </span>
                <button
                  type="button"
                  role="switch"
                  aria-label="启用 CPU 负载告警"
                  :aria-checked="form.cpuEnabled"
                  :class="[
                    'relative inline-flex h-[15px] w-[26px] shrink-0 items-center rounded-full transition-colors',
                    form.cpuEnabled && form.enabled
                      ? 'bg-[#059669] dark:bg-[#34D399]'
                      : 'bg-slate-300 dark:bg-white/[0.16]',
                  ]"
                  @click="form.cpuEnabled = !form.cpuEnabled"
                >
                  <span
                    :class="[
                      'inline-block h-[11px] w-[11px] rounded-full bg-white transition-transform dark:bg-[#090B0E]',
                      form.cpuEnabled ? 'translate-x-[13px]' : 'translate-x-[2px]',
                    ]"
                  />
                </button>
              </div>

              <div class="flex items-baseline gap-1">
                <span class="font-mono text-[14px] font-semibold text-[#64748B]">≥</span>
                <input
                  v-model.number="form.cpuThreshold"
                  type="number"
                  min="1"
                  max="100"
                  step="1"
                  aria-label="CPU 负载告警阈值百分比"
                  class="w-[64px] [appearance:textfield] rounded-[6px] border border-slate-900/[0.11] bg-white px-2 py-0.5 text-right font-mono text-[18px] font-bold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:outline-none dark:border-white/[0.11] dark:bg-[#141820] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                />
                <span class="font-mono text-[13px] font-semibold text-[#64748B]">%</span>
              </div>

              <div class="mt-1.5 font-mono text-[11px] tabular-nums text-[#64748B]">
                恢复线 ≤ {{ cpuRecoveryLine }}%
              </div>
            </div>

            <!-- 2. 内存占用 -->
            <div
              class="rounded-[9px] border border-slate-900/[0.075] bg-[#F8FAFC] p-3 dark:border-white/[0.075] dark:bg-[#0B0E13]"
            >
              <div class="mb-2 flex items-center justify-between gap-1">
                <span class="text-[12px] font-semibold text-[#475569] dark:text-[#94A3B8]">
                  内存占用
                </span>
                <button
                  type="button"
                  role="switch"
                  aria-label="启用内存占用告警"
                  :aria-checked="form.memoryEnabled"
                  :class="[
                    'relative inline-flex h-[15px] w-[26px] shrink-0 items-center rounded-full transition-colors',
                    form.memoryEnabled && form.enabled
                      ? 'bg-[#059669] dark:bg-[#34D399]'
                      : 'bg-slate-300 dark:bg-white/[0.16]',
                  ]"
                  @click="form.memoryEnabled = !form.memoryEnabled"
                >
                  <span
                    :class="[
                      'inline-block h-[11px] w-[11px] rounded-full bg-white transition-transform dark:bg-[#090B0E]',
                      form.memoryEnabled ? 'translate-x-[13px]' : 'translate-x-[2px]',
                    ]"
                  />
                </button>
              </div>

              <div class="flex items-baseline gap-1">
                <span class="font-mono text-[14px] font-semibold text-[#64748B]">≥</span>
                <input
                  v-model.number="form.memoryThreshold"
                  type="number"
                  min="1"
                  max="100"
                  step="1"
                  aria-label="内存占用告警阈值百分比"
                  class="w-[64px] [appearance:textfield] rounded-[6px] border border-slate-900/[0.11] bg-white px-2 py-0.5 text-right font-mono text-[18px] font-bold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:outline-none dark:border-white/[0.11] dark:bg-[#141820] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                />
                <span class="font-mono text-[13px] font-semibold text-[#64748B]">%</span>
              </div>

              <div class="mt-1.5 font-mono text-[11px] tabular-nums text-[#64748B]">
                恢复线 ≤ {{ memoryRecoveryLine }}%
              </div>
            </div>

            <!-- 3. 磁盘空间 -->
            <div
              class="rounded-[9px] border border-slate-900/[0.075] bg-[#F8FAFC] p-3 dark:border-white/[0.075] dark:bg-[#0B0E13]"
            >
              <div class="mb-2 flex items-center justify-between gap-1">
                <span class="text-[12px] font-semibold text-[#475569] dark:text-[#94A3B8]">
                  磁盘空间
                </span>
                <button
                  type="button"
                  role="switch"
                  aria-label="启用磁盘空间告警"
                  :aria-checked="form.diskEnabled"
                  :class="[
                    'relative inline-flex h-[15px] w-[26px] shrink-0 items-center rounded-full transition-colors',
                    form.diskEnabled && form.enabled
                      ? 'bg-[#059669] dark:bg-[#34D399]'
                      : 'bg-slate-300 dark:bg-white/[0.16]',
                  ]"
                  @click="form.diskEnabled = !form.diskEnabled"
                >
                  <span
                    :class="[
                      'inline-block h-[11px] w-[11px] rounded-full bg-white transition-transform dark:bg-[#090B0E]',
                      form.diskEnabled ? 'translate-x-[13px]' : 'translate-x-[2px]',
                    ]"
                  />
                </button>
              </div>

              <div class="flex items-baseline gap-1">
                <span class="font-mono text-[14px] font-semibold text-[#64748B]">≥</span>
                <input
                  v-model.number="form.diskThreshold"
                  type="number"
                  min="1"
                  max="100"
                  step="1"
                  aria-label="磁盘空间告警阈值百分比"
                  class="w-[64px] [appearance:textfield] rounded-[6px] border border-slate-900/[0.11] bg-white px-2 py-0.5 text-right font-mono text-[18px] font-bold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:outline-none dark:border-white/[0.11] dark:bg-[#141820] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                />
                <span class="font-mono text-[13px] font-semibold text-[#64748B]">%</span>
              </div>

              <div class="mt-1.5 font-mono text-[11px] tabular-nums text-[#64748B]">
                恢复线 ≤ {{ diskRecoveryLine }}%
              </div>
            </div>

            <!-- 4. 节点离线 -->
            <div
              class="rounded-[9px] border border-slate-900/[0.075] bg-[#F8FAFC] p-3 dark:border-white/[0.075] dark:bg-[#0B0E13]"
            >
              <div class="mb-2 flex items-center justify-between gap-1">
                <span class="text-[12px] font-semibold text-[#475569] dark:text-[#94A3B8]">
                  节点离线
                </span>
                <button
                  type="button"
                  role="switch"
                  aria-label="启用节点离线告警"
                  :aria-checked="form.offlineEnabled"
                  :class="[
                    'relative inline-flex h-[15px] w-[26px] shrink-0 items-center rounded-full transition-colors',
                    form.offlineEnabled && form.enabled
                      ? 'bg-[#059669] dark:bg-[#34D399]'
                      : 'bg-slate-300 dark:bg-white/[0.16]',
                  ]"
                  @click="form.offlineEnabled = !form.offlineEnabled"
                >
                  <span
                    :class="[
                      'inline-block h-[11px] w-[11px] rounded-full bg-white transition-transform dark:bg-[#090B0E]',
                      form.offlineEnabled ? 'translate-x-[13px]' : 'translate-x-[2px]',
                    ]"
                  />
                </button>
              </div>

              <div class="flex items-baseline gap-1">
                <span class="font-mono text-[14px] font-semibold text-[#64748B]">&gt;</span>
                <input
                  v-model.number="form.offlineSeconds"
                  type="number"
                  min="1"
                  max="86400"
                  step="1"
                  aria-label="节点离线触发秒数"
                  class="w-[68px] [appearance:textfield] rounded-[6px] border border-slate-900/[0.11] bg-white px-2 py-0.5 text-right font-mono text-[18px] font-bold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:outline-none dark:border-white/[0.11] dark:bg-[#141820] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                />
                <span class="text-[12px] font-semibold text-[#64748B]">秒</span>
              </div>

              <div class="mt-1.5 font-mono text-[11px] tabular-nums text-[#64748B]">
                重连稳定 {{ form.offlineRecoverySeconds || 15 }}s 恢复
              </div>
            </div>
          </div>
        </div>

        <!-- Bottom Hysteresis & Debounce Strip -->
        <div
          class="mt-3.5 border-t border-[#EEF1F5] pt-3 tabular-nums dark:border-white/[0.06]"
        >
          <div class="grid grid-cols-2 gap-2.5 sm:grid-cols-4">
            <label class="flex flex-col gap-1">
              <span class="text-[11px] font-medium text-[#64748B] dark:text-[#94A3B8]">
                恢复回差 Δ (%)
              </span>
              <input
                v-model.number="form.recoveryDelta"
                type="number"
                min="0"
                max="50"
                step="1"
                class="h-[30px] w-full [appearance:textfield] rounded-[6px] border border-slate-900/[0.1] bg-[#F8FAFC] px-2.5 font-mono text-[12.5px] font-semibold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:bg-white focus:outline-none dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
              />
            </label>

            <label class="flex flex-col gap-1">
              <span class="text-[11px] font-medium text-[#64748B] dark:text-[#94A3B8]">
                连续超限采样 (次)
              </span>
              <input
                v-model.number="form.consecutiveSamples"
                type="number"
                min="1"
                max="10000"
                step="1"
                class="h-[30px] w-full [appearance:textfield] rounded-[6px] border border-slate-900/[0.1] bg-[#F8FAFC] px-2.5 font-mono text-[12.5px] font-semibold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:bg-white focus:outline-none dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
              />
            </label>

            <label class="flex flex-col gap-1">
              <span class="text-[11px] font-medium text-[#64748B] dark:text-[#94A3B8]">
                通知冷却窗口 (秒)
              </span>
              <input
                v-model.number="form.cooldownSeconds"
                type="number"
                min="0"
                max="604800"
                step="10"
                class="h-[30px] w-full [appearance:textfield] rounded-[6px] border border-slate-900/[0.1] bg-[#F8FAFC] px-2.5 font-mono text-[12.5px] font-semibold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:bg-white focus:outline-none dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
              />
            </label>

            <label class="flex flex-col gap-1">
              <span class="text-[11px] font-medium text-[#64748B] dark:text-[#94A3B8]">
                重连稳定确认 (秒)
              </span>
              <input
                v-model.number="form.offlineRecoverySeconds"
                type="number"
                min="1"
                max="3600"
                step="1"
                class="h-[30px] w-full [appearance:textfield] rounded-[6px] border border-slate-900/[0.1] bg-[#F8FAFC] px-2.5 font-mono text-[12.5px] font-semibold tabular-nums text-[#0F172A] transition-colors focus:border-[#059669] focus:bg-white focus:outline-none dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-[#F8FAFC] dark:focus:border-[#34D399] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
              />
            </label>
          </div>
        </div>
      </div>

      <!-- Span 5: Apple Watch 只读令牌与多端接入 -->
      <div
        class="flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] bg-white p-4 shadow-[0_1px_2px_rgba(15,23,42,0.035)] sm:px-[18px] sm:py-4 xl:col-span-5 dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
      >
        <div>
          <!-- Card Header -->
          <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
            <h2 class="text-[13.5px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
              Watch 只读令牌与推送说明
            </h2>
            <span
              class="rounded-[5px] border border-slate-900/[0.08] bg-[#F1F5F9] px-2 py-0.5 font-mono text-[11px] font-medium whitespace-nowrap text-[#475569] dark:border-white/[0.08] dark:bg-white/[0.05] dark:text-[#94A3B8]"
            >
              SHA-256 哈希托管
            </span>
          </div>

          <!-- Token Issuance Box -->
          <div
            class="mb-3 rounded-[9px] border border-slate-900/[0.075] bg-[#F8FAFC] p-3 dark:border-white/[0.075] dark:bg-[#0B0E13]"
          >
            <!-- Before generating in current session -->
            <template v-if="!issuedToken">
              <div class="flex items-start justify-between gap-2">
                <div>
                  <div class="text-[12px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
                    Apple Watch 直连快照凭证（<span class="font-mono">smw_</span> 前缀）
                  </div>
                  <p class="mt-1 text-[11.5px] leading-relaxed text-[#64748B] dark:text-[#94A3B8]">
                    明文令牌仅在签发当次展示一次，服务端仅保存 SHA-256 哈希摘要；签发新令牌将自动轮换并作废此前签发的旧令牌。
                  </p>
                </div>
                <span
                  v-if="revokedInSession"
                  class="shrink-0 rounded-full border border-[#E11D48]/25 bg-[#FFF1F2] px-2 py-0.5 text-[10.5px] font-semibold whitespace-nowrap text-[#BE123C] dark:border-[#FB7185]/25 dark:bg-rose-500/[0.12] dark:text-[#FB7185]"
                >
                  已吊销旧凭证
                </span>
              </div>

              <div class="mt-2.5 flex flex-wrap items-center gap-2">
                <button
                  type="button"
                  :disabled="creatingToken"
                  class="inline-flex h-[30px] items-center gap-1.5 rounded-[7px] border border-[#059669]/25 bg-[#ECFDF5] px-3 text-[12px] font-semibold whitespace-nowrap text-[#047857] transition-colors hover:bg-[#D1FAE5] disabled:cursor-not-allowed disabled:opacity-60 dark:border-[#34D399]/30 dark:bg-emerald-500/[0.13] dark:text-[#34D399] dark:hover:bg-emerald-500/[0.2]"
                  @click="handleCreateWatchToken"
                >
                  <svg
                    class="h-3.5 w-3.5"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="1.9"
                    stroke-linecap="round"
                    stroke-linejoin="round"
                  >
                    <circle cx="7.5" cy="15.5" r="5.5" />
                    <path d="m21 2-9.6 9.6" />
                    <path d="m15.5 7.5 3 3L22 7l-3-3" />
                  </svg>
                  <span>{{ creatingToken ? '签发中...' : '签发新令牌' }}</span>
                </button>

                <button
                  type="button"
                  :disabled="revokingToken"
                  class="inline-flex h-[30px] items-center gap-1.5 rounded-[7px] border border-slate-900/[0.12] bg-white px-2.5 text-[12px] font-medium whitespace-nowrap text-[#475569] transition-colors hover:border-[#E11D48]/35 hover:text-[#BE123C] disabled:cursor-not-allowed disabled:opacity-60 dark:border-white/[0.11] dark:bg-[#141820] dark:text-[#94A3B8] dark:hover:border-[#FB7185]/35 dark:hover:text-[#FB7185]"
                  @click="revokeConfirmOpen = true"
                >
                  <span>吊销现有令牌</span>
                </button>
              </div>
            </template>

            <!-- After createToken() succeeds -->
            <template v-else>
              <div class="mb-1.5 flex flex-wrap items-center justify-between gap-1.5">
                <span
                  class="inline-flex items-center gap-1 text-[11.5px] font-semibold text-[#059669] dark:text-[#34D399]"
                >
                  <span class="h-1.5 w-1.5 rounded-full bg-current" />
                  新令牌已签发 · 请立即复制保存
                </span>
                <span class="font-mono text-[11px] tabular-nums text-[#64748B]">
                  签发于 {{ formatDateTimeExact(issuedToken.createdAt) }}
                </span>
              </div>

              <div
                class="rounded-[7px] border border-[#059669]/25 bg-[#ECFDF5]/75 px-2.5 py-2 font-mono text-[12px] font-semibold break-all text-[#047857] select-all dark:border-[#34D399]/25 dark:bg-emerald-500/[0.09] dark:text-[#34D399]"
              >
                {{ issuedToken.token }}
              </div>

              <div class="mt-2.5 flex flex-wrap items-center gap-1.5">
                <button
                  type="button"
                  class="inline-flex h-[29px] items-center gap-1.5 rounded-[6px] border border-[#059669]/25 bg-[#ECFDF5] px-2.5 text-[11.5px] font-semibold whitespace-nowrap text-[#047857] transition-colors hover:bg-[#D1FAE5] dark:border-[#34D399]/30 dark:bg-emerald-500/[0.14] dark:text-[#34D399] dark:hover:bg-emerald-500/[0.22]"
                  @click="copyToClipboard(issuedToken.token, 'token', '只读令牌')"
                >
                  <svg
                    v-if="copiedTarget === 'token'"
                    class="h-3.5 w-3.5"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.2"
                    stroke-linecap="round"
                    stroke-linejoin="round"
                  >
                    <path d="M20 6 9 17l-5-5" />
                  </svg>
                  <svg
                    v-else
                    class="h-3.5 w-3.5"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="1.9"
                    stroke-linecap="round"
                    stroke-linejoin="round"
                  >
                    <rect x="9" y="9" width="13" height="13" rx="2" />
                    <path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1" />
                  </svg>
                  <span>{{ copiedTarget === 'token' ? '已复制令牌' : '复制令牌' }}</span>
                </button>

                <button
                  type="button"
                  class="inline-flex h-[29px] items-center gap-1.5 rounded-[6px] border border-slate-900/[0.12] bg-white px-2.5 text-[11.5px] font-medium whitespace-nowrap text-[#0F172A] transition-colors hover:bg-[#F1F5F9] dark:border-white/[0.12] dark:bg-[#141820] dark:text-[#F1F5F9] dark:hover:bg-[#1C2331]"
                  @click="copyToClipboard(snapshotsEndpointUrl, 'endpoint', '快照接口地址')"
                >
                  <svg
                    v-if="copiedTarget === 'endpoint'"
                    class="h-3.5 w-3.5 text-[#059669] dark:text-[#34D399]"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="2.2"
                    stroke-linecap="round"
                    stroke-linejoin="round"
                  >
                    <path d="M20 6 9 17l-5-5" />
                  </svg>
                  <svg
                    v-else
                    class="h-3.5 w-3.5 text-[#64748B]"
                    viewBox="0 0 24 24"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="1.9"
                    stroke-linecap="round"
                    stroke-linejoin="round"
                  >
                    <path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71" />
                    <path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71" />
                  </svg>
                  <span>复制快照接口地址</span>
                  <span class="font-mono text-[10.5px] text-[#64748B]">/v1/snapshots</span>
                </button>

                <button
                  type="button"
                  :disabled="creatingToken"
                  class="inline-flex h-[29px] items-center rounded-[6px] px-2 text-[11.5px] font-medium whitespace-nowrap text-[#64748B] transition-colors hover:bg-slate-900/[0.05] hover:text-[#0F172A] dark:text-[#94A3B8] dark:hover:bg-white/[0.06] dark:hover:text-[#F8FAFC]"
                  @click="handleCreateWatchToken"
                >
                  重新轮换
                </button>

                <button
                  type="button"
                  class="inline-flex h-[29px] items-center rounded-[6px] px-2 text-[11.5px] font-medium whitespace-nowrap text-[#BE123C] transition-colors hover:bg-[#FFF1F2] dark:text-[#FB7185] dark:hover:bg-rose-500/[0.12]"
                  @click="revokeConfirmOpen = true"
                >
                  吊销现有令牌
                </button>
              </div>
            </template>
          </div>
        </div>

        <!-- Multi-Device Status Info Rows (Clean Inline SVGs) -->
        <div class="flex flex-col gap-2">
          <!-- Row 1: iPhone 移动端推送 -->
          <div
            class="flex items-start gap-2.5 rounded-[8px] border border-[#EEF1F5] bg-[#F8FAFC]/65 px-3 py-2.5 dark:border-white/[0.06] dark:bg-white/[0.025]"
          >
            <span
              class="mt-0.5 inline-flex h-6 w-6 shrink-0 items-center justify-center rounded-[6px] border border-slate-900/[0.08] bg-white text-[#475569] dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-[#94A3B8]"
            >
              <svg
                class="h-3.5 w-3.5"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="1.9"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <rect x="5" y="2" width="14" height="20" rx="2.5" />
                <path d="M12 18h.01" />
              </svg>
            </span>
            <div class="min-w-0 flex-1">
              <div class="flex flex-wrap items-center justify-between gap-1.5">
                <span class="text-[12px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
                  iPhone 移动端推送
                </span>
                <span
                  class="font-mono text-[10.5px] font-medium text-[#059669] dark:text-[#34D399]"
                >
                  APNs Time-Sensitive
                </span>
              </div>
              <p class="mt-0.5 text-[11.5px] leading-snug text-[#64748B] dark:text-[#94A3B8]">
                在 SSH Mon iOS 客户端登录同一账号，即自动注册并绑定 APNs 时效性推送通知。
              </p>
            </div>
          </div>

          <!-- Row 2: Apple Watch 独立直连 -->
          <div
            class="flex items-start gap-2.5 rounded-[8px] border border-[#EEF1F5] bg-[#F8FAFC]/65 px-3 py-2.5 dark:border-white/[0.06] dark:bg-white/[0.025]"
          >
            <span
              class="mt-0.5 inline-flex h-6 w-6 shrink-0 items-center justify-center rounded-[6px] border border-slate-900/[0.08] bg-white text-[#475569] dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-[#94A3B8]"
            >
              <svg
                class="h-3.5 w-3.5"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="1.9"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <rect x="6" y="5" width="12" height="14" rx="3" />
                <path d="M9 2h6" />
                <path d="M9 22h6" />
              </svg>
            </span>
            <div class="min-w-0 flex-1">
              <div class="flex flex-wrap items-center justify-between gap-1.5">
                <span class="text-[12px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
                  Apple Watch 独立直连
                </span>
                <span class="font-mono text-[10.5px] tabular-nums text-[#64748B] dark:text-[#94A3B8]">
                  3s 表盘直连轮询 · 零控制权
                </span>
              </div>
              <p class="mt-0.5 text-[11.5px] leading-snug text-[#64748B] dark:text-[#94A3B8]">
                粘贴或同步 <span class="font-mono">smw_</span> 只读令牌即可开启表盘 3s 实时遥测拉取，零 SSH / PTY 权限。
              </p>
            </div>
          </div>
        </div>
      </div>
    </section>

    <!-- 3. Alert Event Timeline Data Table (告警触发与恢复事件流) -->
    <section
      class="flex flex-col overflow-hidden rounded-[12px] border border-slate-900/[0.075] bg-white shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
    >
      <!-- Integrated Toolbar: Concentric Segmented Filter Tabs + Search Input -->
      <div
        class="flex flex-col gap-3 border-b border-[#EEF1F5] px-4 py-3 lg:flex-row lg:items-center lg:justify-between dark:border-white/[0.06]"
      >
        <div class="flex flex-wrap items-center gap-3">
          <h2 class="text-[13.5px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
            告警触发与恢复事件流
          </h2>

          <!-- Concentric Segmented Tabs: outer 8px - padding 3px = inner 5px -->
          <div
            role="tablist"
            aria-label="告警事件类型筛选"
            class="inline-flex flex-wrap items-center gap-0.5 rounded-[8px] border border-slate-900/[0.05] bg-[#F1F5F9] p-[3px] tabular-nums dark:border-white/[0.06] dark:bg-[#0B0E13]"
          >
            <button
              v-for="tab in filterTabs"
              :key="tab.key"
              type="button"
              role="tab"
              :aria-selected="activeFilter === tab.key"
              :class="[
                'inline-flex items-center gap-1.5 rounded-[5px] px-2.5 py-1 text-[12px] whitespace-nowrap transition-all',
                activeFilter === tab.key
                  ? 'bg-white font-semibold text-[#0F172A] shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:bg-[#1E2430] dark:text-[#F8FAFC] dark:shadow-none'
                  : 'font-medium text-[#475569] hover:text-[#0F172A] dark:text-[#94A3B8] dark:hover:text-[#F1F5F9]',
              ]"
              @click="activeFilter = tab.key"
            >
              <span>{{ tab.label }}</span>
              <span
                :class="[
                  'font-mono text-[11px]',
                  activeFilter === tab.key
                    ? 'text-[#059669] dark:text-[#34D399]'
                    : 'text-[#64748B]',
                ]"
              >
                {{ tab.count }}
              </span>
            </button>
          </div>
        </div>

        <!-- Search Input -->
        <div class="relative w-full sm:w-[260px]">
          <svg
            class="pointer-events-none absolute top-1/2 left-2.5 h-3.5 w-3.5 -translate-y-1/2 text-[#94A3B8] dark:text-[#64748B]"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <circle cx="11" cy="11" r="8" />
            <path d="m21 21-4.3-4.3" />
          </svg>
          <input
            v-model="searchQuery"
            type="text"
            placeholder="搜索主机名或告警详情..."
            aria-label="搜索告警事件"
            class="h-[32px] w-full rounded-[7px] border border-slate-900/[0.09] bg-[#F8FAFC] pr-7 pl-8 text-[12.5px] text-[#0F172A] placeholder:text-[#94A3B8] transition-colors focus:border-[#059669] focus:bg-white focus:outline-none dark:border-white/[0.08] dark:bg-[#0B0E13] dark:text-[#F1F5F9] dark:placeholder:text-[#64748B] dark:focus:border-[#34D399]"
          />
          <button
            v-if="searchQuery"
            type="button"
            aria-label="清除搜索关键词"
            class="absolute top-1/2 right-2 -translate-y-1/2 rounded p-0.5 text-[#94A3B8] hover:text-[#0F172A] dark:hover:text-[#F8FAFC]"
            @click="searchQuery = ''"
          >
            <svg
              class="h-3.5 w-3.5"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="2"
              stroke-linecap="round"
              stroke-linejoin="round"
            >
              <path d="M18 6 6 18" />
              <path d="m6 6 12 12" />
            </svg>
          </button>
        </div>
      </div>

      <!-- Loading Skeleton -->
      <div v-if="loadingEvents && events.length === 0" class="divide-y divide-[#EEF1F5] dark:divide-white/[0.06]">
        <div
          v-for="rowIdx in 5"
          :key="rowIdx"
          class="flex h-[54px] items-center justify-between gap-4 px-4"
        >
          <div class="h-5 w-20 animate-pulse rounded-full bg-[#F1F5F9] dark:bg-white/[0.06]" />
          <div class="h-4 w-36 animate-pulse rounded bg-[#F1F5F9] dark:bg-white/[0.06]" />
          <div class="h-4 flex-1 animate-pulse rounded bg-[#F1F5F9] dark:bg-white/[0.06]" />
          <div class="h-4 w-28 animate-pulse rounded bg-[#F1F5F9] dark:bg-white/[0.06]" />
        </div>
      </div>

      <!-- Error Retry State -->
      <div
        v-else-if="eventsError && events.length === 0"
        class="flex flex-col items-center justify-center px-6 py-12 text-center"
      >
        <div
          class="mb-2.5 inline-flex h-9 w-9 items-center justify-center rounded-full border border-[#E11D48]/25 bg-[#FFF1F2] text-[#BE123C] dark:border-[#FB7185]/25 dark:bg-rose-500/[0.12] dark:text-[#FB7185]"
        >
          <svg
            class="h-4 w-4"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3Z" />
            <path d="M12 9v4" />
            <path d="M12 17h.01" />
          </svg>
        </div>
        <p class="text-[13px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
          无法读取告警跃迁事件流
        </p>
        <p class="mt-1 text-[12px] text-[#64748B] dark:text-[#94A3B8]">
          {{ eventsError }}
        </p>
        <button
          type="button"
          class="mt-3 inline-flex h-[31px] items-center gap-1.5 rounded-[7px] border border-slate-900/[0.13] bg-white px-3 text-[12px] font-medium whitespace-nowrap text-[#0F172A] hover:bg-[#F8FAFC] dark:border-white/[0.13] dark:bg-[#1A202C] dark:text-[#F1F5F9] dark:hover:bg-[#222A3A]"
          @click="loadEvents"
        >
          重新加载事件流
        </button>
      </div>

      <!-- Calm Empty State (No Events Recorded) -->
      <div
        v-else-if="events.length === 0"
        class="flex flex-col items-center justify-center px-6 py-14 text-center"
      >
        <div
          class="mb-3 inline-flex h-10 w-10 items-center justify-center rounded-[10px] border border-[#059669]/20 bg-[#ECFDF5] text-[#059669] dark:border-[#34D399]/25 dark:bg-emerald-500/[0.12] dark:text-[#34D399]"
        >
          <svg
            class="h-5 w-5"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            stroke-width="1.9"
            stroke-linecap="round"
            stroke-linejoin="round"
          >
            <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z" />
            <path d="m9 12 2 2 4-4" />
          </svg>
        </div>
        <p class="text-[13.5px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
          暂无告警跃迁记录，云端状态机正在后台持续巡检
        </p>
        <p class="mt-1 max-w-md text-[12px] leading-relaxed text-[#64748B] dark:text-[#94A3B8]">
          当节点采样连续越过设定阈值或重新回落至安全恢复线以下时，跃迁事件将自动写入此处并异步派发通知。
        </p>
      </div>

      <!-- Filtered Empty State -->
      <div
        v-else-if="filteredEvents.length === 0"
        class="flex flex-col items-center justify-center px-6 py-12 text-center"
      >
        <p class="text-[13px] font-semibold text-[#0F172A] dark:text-[#F1F5F9]">
          未找到符合当前筛选条件的告警事件
        </p>
        <p class="mt-1 text-[12px] text-[#64748B] dark:text-[#94A3B8]">
          可切换事件分类标签或清空搜索关键词查看完整记录。
        </p>
        <button
          type="button"
          class="mt-3 inline-flex h-[30px] items-center rounded-[7px] border border-slate-900/[0.12] bg-white px-3 text-[12px] font-medium whitespace-nowrap text-[#0F172A] hover:bg-[#F8FAFC] dark:border-white/[0.12] dark:bg-[#1A202C] dark:text-[#F1F5F9]"
          @click="resetFilters"
        >
          重置筛选条件
        </button>
      </div>

      <!-- Crisp 1px Hairline Data Table -->
      <template v-else>
        <div class="overflow-x-auto">
          <table class="w-full min-w-[720px] border-collapse text-left tabular-nums">
            <thead>
              <tr
                class="h-[36px] border-b border-[#EEF1F5] bg-[#F8FAFC]/80 text-[11px] font-semibold text-[#64748B] dark:border-white/[0.06] dark:bg-white/[0.02] dark:text-[#64748B]"
              >
                <th class="w-[140px] px-4 font-semibold">事件类型</th>
                <th class="w-[220px] px-4 font-semibold">关联主机 / 节点</th>
                <th class="px-4 font-semibold">指标详情与阈值判定</th>
                <th class="w-[196px] px-4 text-right font-semibold">采样与发生时间</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-[#EEF1F5] text-[12.5px] dark:divide-white/[0.06]">
              <tr
                v-for="ev in paginatedEvents"
                :key="ev.id"
                class="min-h-[54px] transition-colors hover:bg-[#F8FAFC]/80 dark:hover:bg-white/[0.02]"
              >
                <!-- Col 1: 事件类型 -->
                <td class="px-4 py-2.5 align-middle">
                  <span
                    v-if="ev.kind === 'recovered'"
                    class="inline-flex items-center gap-1 rounded-full border border-[#059669]/20 bg-[#ECFDF5] px-2.5 py-0.5 text-[11px] font-semibold whitespace-nowrap text-[#059669] dark:border-[#34D399]/25 dark:bg-emerald-500/[0.12] dark:text-[#34D399]"
                  >
                    ● 已恢复
                  </span>
                  <span
                    v-else
                    class="inline-flex items-center gap-1 rounded-full border border-[#D97706]/25 bg-[#FFFBEB] px-2.5 py-0.5 text-[11px] font-semibold whitespace-nowrap text-[#D97706] dark:border-[#FBBF24]/25 dark:bg-amber-500/[0.13] dark:text-[#FBBF24]"
                  >
                    {{ ev.metric === 'offline' ? '▲ 离线告警' : '▲ 阈值触发' }}
                  </span>
                </td>

                <!-- Col 2: 关联主机 / 节点 -->
                <td class="px-4 py-2.5 align-middle">
                  <div class="font-semibold text-[#0F172A] dark:text-[#F8FAFC]">
                    {{ ev.hostName || '未命名节点' }}
                  </div>
                  <div
                    :title="ev.hostID"
                    class="mt-0.5 font-mono text-[11px] tabular-nums text-[#64748B]"
                  >
                    {{ formatShortHostId(ev.hostID) }}
                  </div>
                </td>

                <!-- Col 3: 指标详情与阈值判定 -->
                <td class="px-4 py-2.5 align-middle">
                  <div class="flex flex-wrap items-center gap-2">
                    <span
                      :class="[
                        'inline-flex items-center rounded-[4px] border px-1.5 py-0.5 text-[11px] font-semibold whitespace-nowrap',
                        ev.metric === 'offline'
                          ? 'border-slate-900/[0.12] bg-[#F1F5F9] text-[#334155] dark:border-white/[0.12] dark:bg-white/[0.06] dark:text-[#CBD5E1]'
                          : 'border-slate-900/[0.1] bg-[#F8FAFC] font-mono text-[#0F172A] dark:border-white/[0.1] dark:bg-[#0B0E13] dark:text-[#E2E8F0]',
                      ]"
                    >
                      {{ formatMetricBadgeLabel(ev.metric) }}
                    </span>

                    <span class="text-[#334155] dark:text-[#CBD5E1]">
                      {{ ev.message }}
                    </span>

                    <span
                      :class="[
                        'rounded-[4px] px-1.5 py-0.5 font-mono text-[11px] font-medium whitespace-nowrap tabular-nums',
                        ev.kind === 'recovered'
                          ? 'bg-[#ECFDF5] text-[#047857] dark:bg-emerald-500/[0.1] dark:text-[#34D399]'
                          : 'bg-[#FFFBEB] text-[#B45309] dark:bg-amber-500/[0.11] dark:text-[#FBBF24]',
                      ]"
                    >
                      {{ formatMetricComparison(ev) }}
                    </span>
                  </div>
                </td>

                <!-- Col 4: 采样与发生时间 (right-aligned, mono) -->
                <td class="px-4 py-2.5 text-right align-middle font-mono tabular-nums">
                  <div class="text-[12px] text-[#334155] dark:text-[#CBD5E1]">
                    {{ formatEventTimestamp(ev) }}
                  </div>
                  <div class="mt-0.5 font-sans text-[11px] text-[#64748B]">
                    {{ formatEventRelative(ev) }}
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <!-- Table Footer -->
        <div
          class="flex flex-wrap items-center justify-between gap-2 border-t border-[#EEF1F5] px-4 py-2.5 text-[11.5px] tabular-nums text-[#64748B] dark:border-white/[0.06]"
        >
          <span>
            显示 {{ paginatedEvents.length }} / {{ filteredEvents.length }} 条告警跃迁记录（单租户云端循环保留最新 200 条）
          </span>

          <div v-if="totalPages > 1" class="flex items-center gap-1.5">
            <button
              type="button"
              :disabled="currentPage <= 1"
              class="rounded-[5px] border border-slate-900/[0.1] bg-white px-2 py-0.5 text-[11.5px] font-medium whitespace-nowrap text-[#0F172A] hover:bg-[#F8FAFC] disabled:cursor-not-allowed disabled:opacity-45 dark:border-white/[0.1] dark:bg-[#0B0E13] dark:text-[#F1F5F9]"
              @click="currentPage = Math.max(1, currentPage - 1)"
            >
              上一页
            </button>
            <span class="px-1 font-mono text-[11.5px] text-[#475569] dark:text-[#94A3B8]">
              第 {{ currentPage }} / {{ totalPages }} 页
            </span>
            <button
              type="button"
              :disabled="currentPage >= totalPages"
              class="rounded-[5px] border border-slate-900/[0.1] bg-white px-2 py-0.5 text-[11.5px] font-medium whitespace-nowrap text-[#0F172A] hover:bg-[#F8FAFC] disabled:cursor-not-allowed disabled:opacity-45 dark:border-white/[0.1] dark:bg-[#0B0E13] dark:text-[#F1F5F9]"
              @click="currentPage = Math.min(totalPages, currentPage + 1)"
            >
              下一页
            </button>
          </div>
          <span v-else class="font-mono text-[11px] text-[#94A3B8] dark:text-[#64748B]">
            第 1 / 1 页
          </span>
        </div>
      </template>
    </section>

    <!-- Revoke Watch Token Confirmation Dialog -->
    <Dialog v-model:open="revokeConfirmOpen">
      <DialogContent
        class="max-w-[420px] border-slate-900/[0.1] bg-white p-5 shadow-xl dark:border-white/[0.1] dark:bg-[#141820]"
      >
        <DialogHeader>
          <DialogTitle class="text-[15px] font-bold text-[#0F172A] dark:text-[#F8FAFC]">
            确认吊销现有 Apple Watch 只读令牌？
          </DialogTitle>
          <DialogDescription class="mt-1.5 text-[12.5px] leading-relaxed text-[#475569] dark:text-[#94A3B8]">
            吊销后，当前账号下已签发的 <span class="font-mono">smw_</span> 快照凭证将立即失效，所有依赖该凭证直连轮询 <span class="font-mono">/v1/snapshots</span> 的 Apple Watch 设备将停止同步，直至重新签发新令牌。
          </DialogDescription>
        </DialogHeader>
        <DialogFooter class="mt-4 flex items-center justify-end gap-2">
          <button
            type="button"
            :disabled="revokingToken"
            class="inline-flex h-[32px] items-center rounded-[7px] border border-slate-900/[0.12] bg-white px-3 text-[12.5px] font-medium whitespace-nowrap text-[#0F172A] hover:bg-[#F8FAFC] dark:border-white/[0.12] dark:bg-[#0B0E13] dark:text-[#F1F5F9] dark:hover:bg-[#1A202C]"
            @click="revokeConfirmOpen = false"
          >
            取消
          </button>
          <button
            type="button"
            :disabled="revokingToken"
            class="inline-flex h-[32px] items-center rounded-[7px] border border-[#DC2626] bg-[#DC2626] px-3.5 text-[12.5px] font-semibold whitespace-nowrap text-white hover:bg-[#B91C1C] disabled:cursor-not-allowed disabled:opacity-60 dark:border-[#E11D48] dark:bg-[#E11D48] dark:hover:bg-[#BE123C]"
            @click="confirmRevokeWatchToken"
          >
            {{ revokingToken ? '正在吊销...' : '确认吊销令牌' }}
          </button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
