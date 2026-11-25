<script setup lang="ts">
import { computed, onMounted, onUnmounted, reactive, ref, watch } from 'vue'
import {
  AlertCircle,
  Check,
  Copy,
  KeyRound,
  Link2,
  RefreshCw,
  Search,
  ShieldCheck,
  Smartphone,
  Watch,
} from 'lucide-vue-next'
import { API_ORIGIN, api } from '@/lib/api'
import { useAuthStore } from '@/stores/auth'
import type {
  AlertEventInfo,
  AlertRuleItem,
  AlertRulesConfig,
  TOTPSetupResponse,
  WatchTokenResponse,
} from '@/types/api'
import { useToast } from '@/composables/useToast'
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert'
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from '@/components/ui/alert-dialog'
import { Badge } from '@/components/ui/badge'
import { Button, buttonVariants } from '@/components/ui/button'
import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from '@/components/ui/card'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import { Separator } from '@/components/ui/separator'
import { Skeleton } from '@/components/ui/skeleton'
import { Switch } from '@/components/ui/switch'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs'
import {
  Tooltip,
  TooltipContent,
  TooltipProvider,
  TooltipTrigger,
} from '@/components/ui/tooltip'

type EventFilterTab = 'all' | 'triggered' | 'recovered' | 'offline' | 'security'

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
const authStore = useAuthStore()

// Account 2FA & Node Quarantine Security State
const totpSetupData = ref<TOTPSetupResponse | null>(null)
const totpPassword = ref('')
const totpCodeInput = ref('')
const totpRecoveryCodes = ref<string[]>([])
const totpBusy = ref(false)
const approvalBusy = ref(false)

async function handleToggleNodeApproval(nextVal: boolean) {
  approvalBusy.value = true
  try {
    await api.auth.updateSecurity({ requireNodeApproval: nextVal })
    await authStore.refreshProfile()
    toast({
      title: nextVal ? '已开启新设备入网审批保护' : '已关闭新设备入网审批',
      description: nextVal
        ? '后续新登录注册的陌生设备将自动进入隔离态，需您手动批准后方可互通'
        : '新登录设备将自动加入同账号组网',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '更新安全策略失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    approvalBusy.value = false
  }
}

async function startTotpSetup() {
  totpBusy.value = true
  totpRecoveryCodes.value = []
  try {
    totpSetupData.value = await api.auth.totpSetup()
  } catch (err) {
    toast({
      title: '生成两步验证密钥失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    totpBusy.value = false
  }
}

async function confirmEnableTotp() {
  if (!totpPassword.value || !totpCodeInput.value.trim()) {
    toast({ title: '请输入当前密码与 6 位动态码', variant: 'destructive' })
    return
  }
  totpBusy.value = true
  try {
    const res = await api.auth.totpEnable({
      password: totpPassword.value,
      code: totpCodeInput.value.trim(),
    })
    totpRecoveryCodes.value = res.recoveryCodes ?? []
    totpSetupData.value = null
    totpPassword.value = ''
    totpCodeInput.value = ''
    await authStore.refreshProfile()
    await loadEvents()
    toast({
      title: '两步验证（2FA）已开启',
      description: '请妥善备份下方展示的 8 组一次性恢复码',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '绑定两步验证失败',
      description: err instanceof Error ? err.message : '请核对密码与验证码',
      variant: 'destructive',
    })
  } finally {
    totpBusy.value = false
  }
}

async function confirmDisableTotp() {
  if (!totpPassword.value || !totpCodeInput.value.trim()) {
    toast({ title: '请输入当前密码与动态码（或恢复码）以关闭 2FA', variant: 'destructive' })
    return
  }
  totpBusy.value = true
  try {
    await api.auth.totpDisable({
      password: totpPassword.value,
      code: totpCodeInput.value.trim(),
    })
    totpPassword.value = ''
    totpCodeInput.value = ''
    totpRecoveryCodes.value = []
    await authStore.refreshProfile()
    await loadEvents()
    toast({
      title: '两步验证（2FA）已关闭',
      variant: 'default',
    })
  } catch (err) {
    toast({
      title: '关闭两步验证失败',
      description: err instanceof Error ? err.message : '验证未通过',
      variant: 'destructive',
    })
  } finally {
    totpBusy.value = false
  }
}

const loadingRules = ref(true)
const loadingEvents = ref(true)
const refreshing = ref(false)
const saving = ref(false)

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
const kindFilter = ref<EventFilterTab>('all')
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
  if (API_ORIGIN) {
    return `${API_ORIGIN}/v1/snapshots`
  }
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
  const num = Number(val)
  if (!Number.isFinite(num)) return '0'
  const rounded = Math.round(num * 10) / 10
  return Number.isInteger(rounded) ? String(rounded) : rounded.toFixed(1)
}

function computeRecoveryThreshold(threshold: number, delta: number): number {
  const th = Number.isFinite(Number(threshold)) ? Number(threshold) : 0
  const dl = Number.isFinite(Number(delta)) ? Math.max(0, Number(delta)) : 0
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
    eventsError.value = err instanceof Error ? err.message : '加载告警事件流失败'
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

function validateForm(): string | null {
  const checks: Array<[number, number, number, string]> = [
    [Number(form.cpuThreshold), 1, 100, 'CPU 负载阈值需在 1% ~ 100% 之间'],
    [Number(form.memoryThreshold), 1, 100, '内存占用阈值需在 1% ~ 100% 之间'],
    [Number(form.diskThreshold), 1, 100, '磁盘空间阈值需在 1% ~ 100% 之间'],
    [Number(form.recoveryDelta), 0, 50, '恢复回差 Δ% 需在 0% ~ 50% 之间'],
    [Number(form.consecutiveSamples), 1, 10000, '连续采样次数需在 1 ~ 10000 次之间'],
    [Number(form.cooldownSeconds), 0, 604800, '冷却窗口秒数需在 0 ~ 604800 秒之间'],
    [Number(form.offlineSeconds), 1, 86400, '节点离线判定秒数需在 1 ~ 86400 秒之间'],
    [Number(form.offlineRecoverySeconds), 1, 3600, '重连稳定秒数需在 1 ~ 3600 秒之间'],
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

async function issueToken() {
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
      description: '关联的只读快照令牌已失效，表盘直连轮询已停止',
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
const securityCount = computed(
  () => events.value.filter((ev) => ev.metric === 'security').length,
)

const filterTabs = computed<Array<{ key: EventFilterTab; label: string; count: number }>>(() => [
  { key: 'all', label: '全部', count: events.value.length },
  { key: 'security', label: '安全审计', count: securityCount.value },
  { key: 'triggered', label: '触发告警', count: triggeredCount.value },
  { key: 'recovered', label: '自动恢复', count: recoveredCount.value },
  { key: 'offline', label: '节点离线', count: offlineCount.value },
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
    case 'security':
      return '安全防护'
    default:
      return metric || '未知'
  }
}

const filteredEvents = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return events.value.filter((ev) => {
    if (kindFilter.value === 'triggered' && ev.kind !== 'triggered') return false
    if (kindFilter.value === 'recovered' && ev.kind !== 'recovered') return false
    if (kindFilter.value === 'offline' && ev.metric !== 'offline') return false
    if (kindFilter.value === 'security' && ev.metric !== 'security') return false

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

watch([kindFilter, searchQuery], () => {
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
  kindFilter.value = 'all'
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

  if (metric === 'security') {
    return '实时安全审计'
  }

  if (metric === 'offline') {
    if (isRecovered) {
      return `稳定重连 ≥ ${thStr}s`
    }
    return `失联 ${valStr}s vs 阈值 > ${thStr}s`
  }

  if (isRecovered) {
    return `实测 ${valStr}% vs 恢复线 ≤ ${thStr}%`
  }
  return `实测 ${valStr}% vs 阈值 ≥ ${thStr}%`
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
  return `${Math.floor(diffSec / 86400)} 天前`
}

onMounted(() => {
  void refreshAll(false)
})

onUnmounted(() => {
  if (copiedTimer) window.clearTimeout(copiedTimer)
})
</script>

<template>
  <TooltipProvider :delay-duration="200">
    <div class="flex flex-col gap-6">
      <!-- Tier 1: Page Header -->
      <header class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div class="min-w-0 space-y-1">
          <div class="flex flex-wrap items-center gap-2.5">
            <h1 class="text-2xl font-semibold tracking-tight text-foreground">
              7×24 云端告警与多端凭证
            </h1>
            <Badge v-if="isDirty" variant="secondary">
              未保存更改
            </Badge>
          </div>
          <p class="text-sm text-muted-foreground">
            配置云端常驻迟滞防抖阈值策略，审阅状态跃迁记录，并管理 Apple Watch 只读凭证。
          </p>
        </div>

        <div class="flex shrink-0 items-center gap-2">
          <Button
            variant="outline"
            size="sm"
            :disabled="refreshing"
            @click="refreshAll(true)"
          >
            <RefreshCw :class="['size-3.5', refreshing && 'animate-spin']" />
            刷新
          </Button>
          <Button
            size="sm"
            :disabled="saving || !isDirty"
            @click="saveRules"
          >
            {{ saving ? '保存中...' : '保存告警策略' }}
          </Button>
        </div>
      </header>

      <!-- Rules Load Error Alert -->
      <Alert v-if="rulesError" variant="destructive">
        <AlertCircle />
        <AlertTitle>加载云端告警策略失败</AlertTitle>
        <AlertDescription class="flex flex-wrap items-center justify-between gap-3">
          <span>{{ rulesError }}</span>
          <Button variant="outline" size="xs" @click="loadRules">
            重试
          </Button>
        </AlertDescription>
      </Alert>

      <!-- Tier 2: Clean 2-Card Grid (7 + 5) -->
      <section class="grid grid-cols-1 gap-5 xl:grid-cols-12">
        <!-- Span 7: 告警阈值与防抖规则 -->
        <Card class="xl:col-span-7">
          <CardHeader>
            <CardTitle class="text-base">告警阈值与防抖规则</CardTitle>
            <CardDescription>
              云端独立巡检遥测指标并按回差防抖，无需桌面端常驻在线。
            </CardDescription>
            <CardAction>
              <div class="flex items-center gap-2">
                <Label
                  for="alerts-master-enabled"
                  class="cursor-pointer text-xs text-muted-foreground"
                >
                  {{ form.enabled ? '全局已启用' : '全局已暂停' }}
                </Label>
                <Switch
                  id="alerts-master-enabled"
                  v-model="form.enabled"
                  aria-label="启用全局云端告警"
                />
              </div>
            </CardAction>
          </CardHeader>

          <CardContent>
            <div v-if="loadingRules" class="space-y-3">
              <Skeleton v-for="idx in 4" :key="idx" class="h-11 w-full" />
              <Separator class="my-4" />
              <div class="grid grid-cols-2 gap-3 sm:grid-cols-4">
                <Skeleton v-for="idx in 4" :key="`param-${idx}`" class="h-12 w-full" />
              </div>
            </div>

            <template v-else>
              <div
                :class="[
                  'divide-y divide-border transition-opacity',
                  !form.enabled && 'opacity-60',
                ]"
              >
                <!-- Row 1: CPU -->
                <div class="flex items-center justify-between gap-4 py-3 first:pt-0">
                  <div class="min-w-0 space-y-0.5">
                    <Label for="rule-cpu-threshold" class="text-sm font-medium">
                      CPU 负载阈值 (%)
                    </Label>
                    <p class="text-xs text-muted-foreground tabular-nums">
                      恢复线 ≤ {{ cpuRecoveryLine }}%
                    </p>
                  </div>
                  <div class="flex shrink-0 items-center gap-3">
                    <Input
                      id="rule-cpu-threshold"
                      v-model.number="form.cpuThreshold"
                      type="number"
                      min="1"
                      max="100"
                      step="1"
                      aria-label="CPU 负载阈值百分比"
                      :class="[
                        'h-8 w-20 text-right font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none',
                        !form.cpuEnabled && 'opacity-50',
                      ]"
                    />
                    <Switch
                      v-model="form.cpuEnabled"
                      aria-label="启用 CPU 负载告警"
                    />
                  </div>
                </div>

                <!-- Row 2: Memory -->
                <div class="flex items-center justify-between gap-4 py-3">
                  <div class="min-w-0 space-y-0.5">
                    <Label for="rule-memory-threshold" class="text-sm font-medium">
                      内存占用阈值 (%)
                    </Label>
                    <p class="text-xs text-muted-foreground tabular-nums">
                      恢复线 ≤ {{ memoryRecoveryLine }}%
                    </p>
                  </div>
                  <div class="flex shrink-0 items-center gap-3">
                    <Input
                      id="rule-memory-threshold"
                      v-model.number="form.memoryThreshold"
                      type="number"
                      min="1"
                      max="100"
                      step="1"
                      aria-label="内存占用阈值百分比"
                      :class="[
                        'h-8 w-20 text-right font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none',
                        !form.memoryEnabled && 'opacity-50',
                      ]"
                    />
                    <Switch
                      v-model="form.memoryEnabled"
                      aria-label="启用内存占用告警"
                    />
                  </div>
                </div>

                <!-- Row 3: Disk -->
                <div class="flex items-center justify-between gap-4 py-3">
                  <div class="min-w-0 space-y-0.5">
                    <Label for="rule-disk-threshold" class="text-sm font-medium">
                      磁盘空间阈值 (%)
                    </Label>
                    <p class="text-xs text-muted-foreground tabular-nums">
                      恢复线 ≤ {{ diskRecoveryLine }}%
                    </p>
                  </div>
                  <div class="flex shrink-0 items-center gap-3">
                    <Input
                      id="rule-disk-threshold"
                      v-model.number="form.diskThreshold"
                      type="number"
                      min="1"
                      max="100"
                      step="1"
                      aria-label="磁盘空间阈值百分比"
                      :class="[
                        'h-8 w-20 text-right font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none',
                        !form.diskEnabled && 'opacity-50',
                      ]"
                    />
                    <Switch
                      v-model="form.diskEnabled"
                      aria-label="启用磁盘空间告警"
                    />
                  </div>
                </div>

                <!-- Row 4: Offline -->
                <div class="flex items-center justify-between gap-4 py-3 last:pb-0">
                  <div class="min-w-0 space-y-0.5">
                    <Label for="rule-offline-seconds" class="text-sm font-medium">
                      节点离线判定 (秒)
                    </Label>
                    <p class="text-xs text-muted-foreground tabular-nums">
                      恢复线 稳定重连 ≥ {{ formatCleanNumber(form.offlineRecoverySeconds || 15) }}s
                    </p>
                  </div>
                  <div class="flex shrink-0 items-center gap-3">
                    <Input
                      id="rule-offline-seconds"
                      v-model.number="form.offlineSeconds"
                      type="number"
                      min="1"
                      max="86400"
                      step="1"
                      aria-label="节点离线判定秒数"
                      :class="[
                        'h-8 w-20 text-right font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none',
                        !form.offlineEnabled && 'opacity-50',
                      ]"
                    />
                    <Switch
                      v-model="form.offlineEnabled"
                      aria-label="启用节点离线告警"
                    />
                  </div>
                </div>
              </div>

              <Separator class="my-4" />

              <!-- 4-Column Compact Hysteresis & Debounce Parameters -->
              <div class="grid grid-cols-2 gap-3 sm:grid-cols-4">
                <div class="space-y-1.5">
                  <Label for="param-recovery-delta" class="text-xs text-muted-foreground">
                    恢复回差 Δ%
                  </Label>
                  <Input
                    id="param-recovery-delta"
                    v-model.number="form.recoveryDelta"
                    type="number"
                    min="0"
                    max="50"
                    step="1"
                    class="h-8 font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                  />
                </div>

                <div class="space-y-1.5">
                  <Label for="param-consecutive-samples" class="text-xs text-muted-foreground">
                    连续采样次数
                  </Label>
                  <Input
                    id="param-consecutive-samples"
                    v-model.number="form.consecutiveSamples"
                    type="number"
                    min="1"
                    max="10000"
                    step="1"
                    class="h-8 font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                  />
                </div>

                <div class="space-y-1.5">
                  <Label for="param-cooldown-seconds" class="text-xs text-muted-foreground">
                    冷却窗口秒数
                  </Label>
                  <Input
                    id="param-cooldown-seconds"
                    v-model.number="form.cooldownSeconds"
                    type="number"
                    min="0"
                    max="604800"
                    step="10"
                    class="h-8 font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                  />
                </div>

                <div class="space-y-1.5">
                  <Label for="param-offline-recovery" class="text-xs text-muted-foreground">
                    重连稳定秒数
                  </Label>
                  <Input
                    id="param-offline-recovery"
                    v-model.number="form.offlineRecoverySeconds"
                    type="number"
                    min="1"
                    max="3600"
                    step="1"
                    class="h-8 font-mono tabular-nums [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                  />
                </div>
              </div>
            </template>
          </CardContent>
        </Card>

        <!-- Span 5: Apple Watch 只读令牌与推送终端 -->
        <Card class="xl:col-span-5">
          <CardHeader>
            <CardTitle class="text-base">Apple Watch 只读令牌与推送终端</CardTitle>
            <CardDescription>
              签发独立只读快照凭证（<span class="font-mono">smw_</span> 前缀），轮换即作废旧令牌。
            </CardDescription>
            <CardAction>
              <Badge variant="outline" class="font-mono">
                SHA-256
              </Badge>
            </CardAction>
          </CardHeader>

          <CardContent class="space-y-4">
            <!-- Token Issuance Controls -->
            <div class="space-y-3">
              <div class="flex flex-wrap items-center gap-2">
                <Button
                  size="sm"
                  :disabled="creatingToken"
                  @click="issueToken"
                >
                  <KeyRound class="size-3.5" />
                  {{ creatingToken ? '签发中...' : '签发新令牌' }}
                </Button>
                <Button
                  variant="outline"
                  size="sm"
                  :disabled="revokingToken"
                  @click="revokeConfirmOpen = true"
                >
                  吊销现有令牌
                </Button>
                <Tooltip>
                  <TooltipTrigger as-child>
                    <Button
                      variant="ghost"
                      size="icon-sm"
                      aria-label="复制快照接口地址"
                      @click="copyToClipboard(snapshotsEndpointUrl, 'endpoint', '快照接口地址')"
                    >
                      <Check v-if="copiedTarget === 'endpoint'" class="size-3.5" />
                      <Link2 v-else class="size-3.5" />
                    </Button>
                  </TooltipTrigger>
                  <TooltipContent class="font-mono text-xs">
                    复制接口 {{ snapshotsEndpointUrl }}
                  </TooltipContent>
                </Tooltip>
                <Badge v-if="revokedInSession && !issuedToken" variant="secondary">
                  已吊销
                </Badge>
              </div>

              <div v-if="issuedToken" class="space-y-2">
                <p class="text-xs text-muted-foreground">
                  明文令牌仅在本次签发时展示一次，请立即复制保存（签发于
                  <span class="font-mono tabular-nums">{{ formatDateTimeExact(issuedToken.createdAt) }}</span>）。
                </p>
                <div class="flex items-center gap-2">
                  <Input
                    readonly
                    :model-value="issuedToken.token"
                    aria-label="新签发的只读令牌"
                    class="h-8 font-mono text-xs"
                  />
                  <Button
                    variant="secondary"
                    size="sm"
                    class="shrink-0"
                    @click="copyToClipboard(issuedToken.token, 'token', '只读令牌')"
                  >
                    <Check v-if="copiedTarget === 'token'" class="size-3.5" />
                    <Copy v-else class="size-3.5" />
                    {{ copiedTarget === 'token' ? '已复制' : '复制' }}
                  </Button>
                </div>
              </div>
              <p v-else class="text-xs leading-relaxed text-muted-foreground">
                服务端仅保存令牌的 SHA-256 单向摘要；签发新令牌将自动轮换并使既有凭证立即失效。
              </p>
            </div>

            <Separator />

            <!-- Multi-Device Push & Watch Polling Guidance Rows -->
            <div class="divide-y divide-border">
              <div class="flex items-start gap-3 pb-3">
                <Smartphone class="mt-0.5 size-4 shrink-0 text-muted-foreground" />
                <div class="min-w-0 flex-1 space-y-0.5">
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <span class="text-sm font-medium text-foreground">iPhone 时效性推送</span>
                    <span class="font-mono text-xs text-muted-foreground">APNs Time-Sensitive</span>
                  </div>
                  <p class="text-xs leading-relaxed text-muted-foreground">
                    在 iOS 客户端登录同一账号即自动绑定 APNs 推送通道，实时接收越限与恢复告警。
                  </p>
                </div>
              </div>

              <div class="flex items-start gap-3 pt-3">
                <Watch class="mt-0.5 size-4 shrink-0 text-muted-foreground" />
                <div class="min-w-0 flex-1 space-y-0.5">
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <span class="text-sm font-medium text-foreground">Apple Watch 表盘直连</span>
                    <span class="font-mono text-xs text-muted-foreground tabular-nums">
                      3s 轮询 · 零控制权
                    </span>
                  </div>
                  <p class="text-xs leading-relaxed text-muted-foreground">
                    配置 <span class="font-mono">smw_</span> 凭证后以 3s 周期直连拉取
                    <span class="font-mono">/v1/snapshots</span> 快照，无任何 SSH / PTY 权限。
                  </p>
                </div>
              </div>
            </div>
          </CardContent>
        </Card>
      </section>

      <!-- Account Zero-Trust Security Card: 2FA TOTP & New Device Quarantine -->
      <Card>
        <CardHeader>
          <CardTitle class="flex items-center gap-2 text-base">
            <ShieldCheck class="size-4 text-emerald-500" />
            <span>账号登录安全与新设备准入防护</span>
          </CardTitle>
          <CardDescription>
            防止账号密码泄露后被陌生设备直接接入组网；所有异常登录、新设备接入与越权操作均实时推送安全告警。
          </CardDescription>
          <CardAction>
            <Badge :variant="authStore.user?.totpEnabled ? 'default' : 'outline'" class="font-mono">
              {{ authStore.user?.totpEnabled ? '2FA 已开启' : '2FA 未开启' }}
            </Badge>
          </CardAction>
        </CardHeader>

        <CardContent class="grid gap-6 lg:grid-cols-2">
          <!-- Left: New Device Approval Quarantine -->
          <div class="space-y-3 rounded-lg border p-4">
            <div class="flex items-center justify-between gap-4">
              <div class="space-y-1">
                <div class="text-sm font-medium text-foreground">新设备登录待审批隔离</div>
                <p class="text-xs leading-relaxed text-muted-foreground">
                  开启后，即使他人知道您的账号密码甚至通过登录验证，新注册设备也会默认处于「待审批隔离」状态，无法与您名下任何主机建立打洞或中继连接，直到您手动批准放行。
                </p>
              </div>
              <Switch
                :model-value="Boolean(authStore.user?.requireNodeApproval)"
                :disabled="approvalBusy"
                @update:model-value="handleToggleNodeApproval"
              />
            </div>
          </div>

          <!-- Right: RFC 6238 TOTP Two-Factor Authentication -->
          <div class="space-y-3 rounded-lg border p-4">
            <div class="flex items-center justify-between gap-2">
              <div class="space-y-0.5">
                <div class="text-sm font-medium text-foreground">动态口令两步验证（TOTP 2FA）</div>
                <p class="text-xs text-muted-foreground">
                  支持 Apple 密码、1Password、Google Authenticator 等标准验证器。
                </p>
              </div>
              <Button
                v-if="!authStore.user?.totpEnabled && !totpSetupData"
                size="sm"
                :disabled="totpBusy"
                @click="startTotpSetup"
              >
                配置两步验证
              </Button>
            </div>

            <div v-if="totpSetupData && !authStore.user?.totpEnabled" class="space-y-3 pt-1">
              <div class="space-y-1">
                <Label class="text-xs text-muted-foreground">1. 在手机验证器中添加此 Base32 密钥（或复制 URI）</Label>
                <div class="flex items-center gap-2">
                  <Input :model-value="totpSetupData.secret" readonly class="h-8 font-mono text-xs" />
                  <Button
                    type="button"
                    variant="outline"
                    size="sm"
                    @click="copyToClipboard(totpSetupData.otpauthUrl, 'token', '2FA 绑定链接')"
                  >
                    复制 URI
                  </Button>
                </div>
              </div>
              <div class="grid grid-cols-2 gap-2">
                <Input
                  v-model="totpPassword"
                  type="password"
                  placeholder="当前账号密码"
                  class="h-8 text-xs"
                />
                <Input
                  v-model="totpCodeInput"
                  placeholder="6 位动态验证码"
                  class="h-8 font-mono text-xs"
                />
              </div>
              <div class="flex justify-end gap-2">
                <Button type="button" variant="ghost" size="sm" @click="totpSetupData = null">
                  取消
                </Button>
                <Button type="button" size="sm" :disabled="totpBusy" @click="confirmEnableTotp">
                  验证并启用 2FA
                </Button>
              </div>
            </div>

            <div v-else-if="authStore.user?.totpEnabled" class="space-y-2.5 pt-1">
              <div class="grid grid-cols-2 gap-2">
                <Input
                  v-model="totpPassword"
                  type="password"
                  placeholder="当前密码（用于关闭）"
                  class="h-8 text-xs"
                />
                <Input
                  v-model="totpCodeInput"
                  placeholder="6 位验证码或恢复码"
                  class="h-8 font-mono text-xs"
                />
              </div>
              <div class="flex justify-end">
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  :disabled="totpBusy"
                  @click="confirmDisableTotp"
                >
                  关闭两步验证
                </Button>
              </div>
            </div>

            <Alert v-if="totpRecoveryCodes.length > 0" class="py-2.5">
              <KeyRound class="size-4" />
              <AlertTitle class="text-xs font-semibold">
                请立即离线保存以下 8 组一次性应急恢复码（仅展示一次）
              </AlertTitle>
              <AlertDescription class="pt-1 font-mono text-xs">
                {{ totpRecoveryCodes.join('   ') }}
              </AlertDescription>
            </Alert>
          </div>
        </CardContent>
      </Card>

      <!-- Tier 3: Official Card Event Timeline Table -->
      <Card class="gap-0 overflow-hidden py-0">
        <CardHeader class="flex flex-col gap-3 py-4 lg:flex-row lg:items-center lg:justify-between">
          <div class="flex flex-wrap items-center gap-3">
            <CardTitle class="text-base">告警跃迁事件流</CardTitle>
            <Tabs v-model="kindFilter" class="w-auto">
              <TabsList>
                <TabsTrigger
                  v-for="tab in filterTabs"
                  :key="tab.key"
                  :value="tab.key"
                  class="text-xs"
                >
                  <span>{{ tab.label }}</span>
                  <span class="font-mono text-xs text-muted-foreground tabular-nums">
                    {{ tab.count }}
                  </span>
                </TabsTrigger>
              </TabsList>
            </Tabs>
          </div>

          <div class="relative w-full lg:w-64">
            <Search
              class="pointer-events-none absolute top-1/2 left-2.5 size-4 -translate-y-1/2 text-muted-foreground"
            />
            <Input
              v-model="searchQuery"
              type="search"
              placeholder="搜索主机名称或判定详情..."
              aria-label="搜索告警事件"
              class="h-8 pl-8 text-sm"
            />
          </div>
        </CardHeader>

        <Separator />

        <CardContent class="px-0">
          <!-- Loading Skeleton -->
          <div v-if="loadingEvents && events.length === 0" class="space-y-3 px-6 py-5">
            <Skeleton v-for="rowIdx in 5" :key="rowIdx" class="h-10 w-full" />
          </div>

          <!-- Error State -->
          <div v-else-if="eventsError && events.length === 0" class="px-6 py-6">
            <Alert variant="destructive">
              <AlertCircle />
              <AlertTitle>无法读取告警跃迁事件流</AlertTitle>
              <AlertDescription class="flex flex-wrap items-center justify-between gap-3">
                <span>{{ eventsError }}</span>
                <Button variant="outline" size="xs" @click="loadEvents">
                  重新加载
                </Button>
              </AlertDescription>
            </Alert>
          </div>

          <!-- Empty State -->
          <div
            v-else-if="events.length === 0"
            class="flex flex-col items-center justify-center px-6 py-14 text-center"
          >
            <ShieldCheck class="mb-2.5 size-8 text-muted-foreground/70" />
            <p class="text-sm font-medium text-foreground">
              暂无告警跃迁记录
            </p>
            <p class="mt-1 max-w-md text-xs leading-relaxed text-muted-foreground">
              云端状态机正在后台持续巡检；当节点连续越过阈值或回落至恢复线以下时将自动记录并推送通知。
            </p>
          </div>

          <!-- Filtered Empty State -->
          <div
            v-else-if="filteredEvents.length === 0"
            class="flex flex-col items-center justify-center px-6 py-12 text-center"
          >
            <p class="text-sm font-medium text-foreground">
              未找到匹配的告警事件
            </p>
            <p class="mt-1 text-xs text-muted-foreground">
              可切换状态分类或清空搜索关键词后查看全部记录。
            </p>
            <Button variant="outline" size="sm" class="mt-3" @click="resetFilters">
              清空筛选条件
            </Button>
          </div>

          <!-- Event Timeline Table wrapped in ScrollArea -->
          <ScrollArea
            v-else
            class="w-full [&_[data-slot=table-container]]:overflow-visible"
          >
            <Table class="min-w-[680px]">
              <TableHeader>
                <TableRow class="hover:bg-transparent">
                  <TableHead class="w-[132px] pl-6">状态</TableHead>
                  <TableHead class="w-[220px]">主机名称</TableHead>
                  <TableHead>判定详情</TableHead>
                  <TableHead class="w-[188px] pr-6 text-right">时间</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                <TableRow v-for="ev in paginatedEvents" :key="ev.id">
                  <!-- Col 1: 状态 -->
                  <TableCell class="pl-6 py-3">
                    <Badge variant="outline" class="gap-1.5 font-normal">
                      <span
                        :class="[
                          'size-1.5 rounded-full',
                          ev.kind === 'recovered' ? 'bg-emerald-500' : 'bg-amber-500',
                        ]"
                      />
                      <span>
                        {{
                          ev.kind === 'recovered'
                            ? '已恢复'
                            : ev.metric === 'security'
                              ? '安全拦截'
                              : ev.metric === 'offline'
                                ? '离线触发'
                                : '触发告警'
                        }}
                      </span>
                    </Badge>
                  </TableCell>

                  <!-- Col 2: 主机名称 -->
                  <TableCell class="py-3">
                    <div class="font-medium text-foreground">
                      {{ ev.hostName || '未命名节点' }}
                    </div>
                    <Tooltip v-if="ev.hostID">
                      <TooltipTrigger as-child>
                        <div class="w-fit cursor-default font-mono text-xs text-muted-foreground tabular-nums">
                          {{ formatShortHostId(ev.hostID) }}
                        </div>
                      </TooltipTrigger>
                      <TooltipContent class="font-mono text-xs">
                        {{ ev.hostID }}
                      </TooltipContent>
                    </Tooltip>
                  </TableCell>

                  <!-- Col 3: 判定详情 -->
                  <TableCell class="py-3 whitespace-normal">
                    <div class="flex flex-wrap items-center gap-2">
                      <Badge variant="secondary" class="px-1.5 py-0 font-mono text-[11px]">
                        {{ formatMetricBadgeLabel(ev.metric) }}
                      </Badge>
                      <span class="text-sm text-foreground">
                        {{ ev.message }}
                      </span>
                      <span class="font-mono text-xs text-muted-foreground tabular-nums">
                        {{ formatMetricComparison(ev) }}
                      </span>
                    </div>
                  </TableCell>

                  <!-- Col 4: 时间 -->
                  <TableCell class="pr-6 py-3 text-right tabular-nums">
                    <div class="font-mono text-xs text-foreground">
                      {{ formatEventTimestamp(ev) }}
                    </div>
                    <div class="text-xs text-muted-foreground">
                      {{ formatEventRelative(ev) }}
                    </div>
                  </TableCell>
                </TableRow>
              </TableBody>
            </Table>
            <ScrollBar orientation="horizontal" />
          </ScrollArea>
        </CardContent>

        <Separator v-if="filteredEvents.length > 0" />

        <CardFooter
          v-if="filteredEvents.length > 0"
          class="flex flex-wrap items-center justify-between gap-2 py-3 text-xs text-muted-foreground tabular-nums"
        >
          <span>
            显示 {{ paginatedEvents.length }} / {{ filteredEvents.length }} 条记录（单租户循环保留最新 200 条）
          </span>

          <div v-if="totalPages > 1" class="flex items-center gap-1.5">
            <Button
              variant="outline"
              size="xs"
              :disabled="currentPage <= 1"
              @click="currentPage = Math.max(1, currentPage - 1)"
            >
              上一页
            </Button>
            <span class="px-1 font-mono">
              第 {{ currentPage }} / {{ totalPages }} 页
            </span>
            <Button
              variant="outline"
              size="xs"
              :disabled="currentPage >= totalPages"
              @click="currentPage = Math.min(totalPages, currentPage + 1)"
            >
              下一页
            </Button>
          </div>
          <span v-else class="font-mono">
            第 1 / 1 页
          </span>
        </CardFooter>
      </Card>

      <!-- Official AlertDialog for Revoke Confirmation -->
      <AlertDialog v-model:open="revokeConfirmOpen">
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>确认吊销现有 Apple Watch 只读令牌？</AlertDialogTitle>
            <AlertDialogDescription>
              吊销后，当前账号下已签发的 <span class="font-mono">smw_</span> 快照凭证将立即失效，所有依赖该凭证轮询
              <span class="font-mono">/v1/snapshots</span> 的 Apple Watch 设备将停止同步，直至重新签发新令牌。
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel :disabled="revokingToken">
              取消
            </AlertDialogCancel>
            <AlertDialogAction
              :disabled="revokingToken"
              :class="buttonVariants({ variant: 'destructive' })"
              @click="confirmRevokeWatchToken"
            >
              {{ revokingToken ? '正在吊销...' : '确认吊销' }}
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  </TooltipProvider>
</template>
