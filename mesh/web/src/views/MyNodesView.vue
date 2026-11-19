<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import {
  AlertTriangle,
  Check,
  Copy,
  Edit3,
  KeyRound,
  Laptop,
  Plus,
  RefreshCw,
  Search,
  Share2,
  ShieldCheck,
  Sparkles,
  Trash2,
  Unplug,
  Watch,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import { nodeHostUUID } from '@/lib/nodeUuid'
import type {
  AlertEventInfo,
  HostSnapshot,
  NodeInfo,
  SnapshotPoint,
  SubnetMode,
  WatchCatalog,
  WatchTokenResponse,
} from '@/types/api'
import {
  formatDateTime,
  formatOSLabel,
  formatRelativeTime,
  formatSubnetPolicyLabel,
  parseShareInput,
} from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import SubnetRulesEditor from '@/components/SubnetRulesEditor.vue'

interface UnifiedHostRow {
  rowKey: string
  kind: 'mesh' | 'standalone'
  node: NodeInfo | null
  snapshot: HostSnapshot | null
  online: boolean
  isShared: boolean
  isGateway: boolean
  isHighLoadOrRelay: boolean
  cpuPercent: number | null
  memoryPercent: number | null
  temperatureCelsius: number | null
  rxRate: number | null
  txRate: number | null
  cpuHistory: SnapshotPoint[]
}

type ScopeTab = 'all' | 'owned' | 'shared' | 'gateway' | 'attention' | 'standalone'

const router = useRouter()
const { toast } = useToast()

const nodes = ref<NodeInfo[]>([])
const catalog = ref<WatchCatalog>({ schemaVersion: 1, generatedAt: 0, hosts: [] })
const alertEvents = ref<AlertEventInfo[]>([])

const initialLoading = ref(true)
const refreshing = ref(false)
const errorMsg = ref('')
const copiedKey = ref<string | null>(null)

const searchQuery = ref('')
const scopeFilter = ref<ScopeTab>('all')

// Rename Dialog State
const renameOpen = ref(false)
const renameTarget = ref<NodeInfo | null>(null)
const renameInput = ref('')
const renameSubmitting = ref(false)

// Policy Dialog State (Own Nodes)
const policyOpen = ref(false)
const policyTarget = ref<NodeInfo | null>(null)
const policyAllowMetrics = ref(true)
const policyAllowPTY = ref(false)
const policyActAsConnector = ref(false)
const policySubnetMode = ref<SubnetMode>('none')
const policySubnetRules = ref<string[]>([])
const policySubmitting = ref(false)

// Shared Ticket Detail Dialog State (Shared Nodes)
const ticketDetailOpen = ref(false)
const ticketDetailTarget = ref<NodeInfo | null>(null)

// Delete / Leave Dialog State
const deleteOpen = ref(false)
const deleteTarget = ref<NodeInfo | null>(null)
const deleteSubmitting = ref(false)

// Quick Redeem Share Code Dialog State
const redeemDialogOpen = ref(false)
const redeemRawInput = ref('')
const redeeming = ref(false)
const parsedRedeemCode = computed(() => parseShareInput(redeemRawInput.value))
const isRedeemLinkInput = computed(
  () => /^sshmon:\/\//i.test(redeemRawInput.value.trim()) || redeemRawInput.value.includes('/share/'),
)

// Quick Watch Token Dialog State
const watchDialogOpen = ref(false)
const watchTokenCreating = ref(false)
const issuedWatchToken = ref<WatchTokenResponse | null>(null)

let pollTimer: number | null = null
let pollInFlight = false

async function fetchWorkspaceData(silent = false) {
  if (pollInFlight) return
  pollInFlight = true
  if (!silent) {
    if (nodes.value.length === 0) initialLoading.value = true
    refreshing.value = true
    errorMsg.value = ''
  }

  try {
    const [nodesRes, snapRes, alertsRes] = await Promise.allSettled([
      api.nodes.list(),
      api.snapshots.getCatalog(),
      api.alerts.listEvents(6),
    ])

    if (nodesRes.status === 'fulfilled') {
      nodes.value = nodesRes.value
      errorMsg.value = ''
    } else if (!silent) {
      const reason = nodesRes.reason
      errorMsg.value = reason instanceof Error ? reason.message : '加载组网节点失败'
    }

    if (snapRes.status === 'fulfilled') {
      catalog.value = snapRes.value
    }

    if (alertsRes.status === 'fulfilled') {
      alertEvents.value = alertsRes.value
    }
  } finally {
    initialLoading.value = false
    refreshing.value = false
    pollInFlight = false
  }
}

function handleVisibilityChange() {
  if (!document.hidden) {
    void fetchWorkspaceData(true)
  }
}

onMounted(() => {
  void fetchWorkspaceData(false)
  pollTimer = window.setInterval(() => {
    if (!document.hidden) {
      void fetchWorkspaceData(true)
    }
  }, 3000)
  document.addEventListener('visibilitychange', handleVisibilityChange)
})

onUnmounted(() => {
  if (pollTimer !== null) {
    window.clearInterval(pollTimer)
    pollTimer = null
  }
  document.removeEventListener('visibilitychange', handleVisibilityChange)
})

function validMetric(val?: number | null): number | null {
  if (typeof val !== 'number' || !Number.isFinite(val)) return null
  return Math.max(0, Math.min(100, val))
}

function isNodeSubnetGateway(node: NodeInfo): boolean {
  const active = node.isSharedWithMe ? true : node.actAsConnector
  return Boolean(active && node.subnetPolicy && node.subnetPolicy.mode !== 'none')
}

// Fuse NodeInfo[] + WatchCatalog.hosts[] via nodeHostUUID(node.id)
const unifiedRows = computed<UnifiedHostRow[]>(() => {
  const hostMap = new Map<string, HostSnapshot>()
  for (const h of catalog.value.hosts ?? []) {
    if (h?.hostID) {
      hostMap.set(h.hostID.trim().toLowerCase(), h)
    }
  }

  const matchedHostIds = new Set<string>()
  const rows: UnifiedHostRow[] = []

  for (const node of nodes.value) {
    const uuidKey = nodeHostUUID(node.id).toLowerCase()
    const rawKey = node.id.trim().toLowerCase()
    const snap = hostMap.get(uuidKey) ?? hostMap.get(rawKey) ?? null
    if (snap?.hostID) {
      matchedHostIds.add(snap.hostID.trim().toLowerCase())
    }

    const cpu = validMetric(snap?.cpuPercent)
    const mem = validMetric(snap?.memoryPercent)
    const temp =
      typeof snap?.temperatureCelsius === 'number' &&
      Number.isFinite(snap.temperatureCelsius) &&
      snap.temperatureCelsius > 0
        ? snap.temperatureCelsius
        : null

    const isRelay = node.online && node.natType === 'hard_symmetric'
    const isHighLoad = (cpu !== null && cpu >= 80) || (mem !== null && mem >= 90)

    rows.push({
      rowKey: `mesh:${node.id}`,
      kind: 'mesh',
      node,
      snapshot: snap,
      online: node.online,
      isShared: Boolean(node.isSharedWithMe),
      isGateway: isNodeSubnetGateway(node),
      isHighLoadOrRelay: isHighLoad || isRelay,
      cpuPercent: cpu,
      memoryPercent: mem,
      temperatureCelsius: temp,
      rxRate:
        typeof snap?.receiveBytesPerSecond === 'number' && Number.isFinite(snap.receiveBytesPerSecond)
          ? snap.receiveBytesPerSecond
          : null,
      txRate:
        typeof snap?.sendBytesPerSecond === 'number' && Number.isFinite(snap.sendBytesPerSecond)
          ? snap.sendBytesPerSecond
          : null,
      cpuHistory: snap?.cpuHistory ?? [],
    })
  }

  // Surface standalone reported hosts (e.g., Plan A synced SSH hosts without netd)
  for (const host of catalog.value.hosts ?? []) {
    const key = host.hostID?.trim().toLowerCase()
    if (!key || matchedHostIds.has(key)) continue

    const cpu = validMetric(host.cpuPercent)
    const mem = validMetric(host.memoryPercent)
    const temp =
      typeof host.temperatureCelsius === 'number' &&
      Number.isFinite(host.temperatureCelsius) &&
      host.temperatureCelsius > 0
        ? host.temperatureCelsius
        : null
    const online = host.status === 'connected' || host.status === 'connecting'
    const isHighLoad = (cpu !== null && cpu >= 80) || (mem !== null && mem >= 90)

    rows.push({
      rowKey: `host:${host.hostID}`,
      kind: 'standalone',
      node: null,
      snapshot: host,
      online,
      isShared: false,
      isGateway: false,
      isHighLoadOrRelay: isHighLoad,
      cpuPercent: cpu,
      memoryPercent: mem,
      temperatureCelsius: temp,
      rxRate:
        typeof host.receiveBytesPerSecond === 'number' && Number.isFinite(host.receiveBytesPerSecond)
          ? host.receiveBytesPerSecond
          : null,
      txRate:
        typeof host.sendBytesPerSecond === 'number' && Number.isFinite(host.sendBytesPerSecond)
          ? host.sendBytesPerSecond
          : null,
      cpuHistory: host.cpuHistory ?? [],
    })
  }

  return rows
})

// Tab counts
const tabCounts = computed(() => {
  const all = unifiedRows.value.length
  let owned = 0
  let shared = 0
  let gateway = 0
  let attention = 0
  let standalone = 0

  for (const r of unifiedRows.value) {
    if (r.kind === 'mesh') {
      if (r.isShared) shared++
      else owned++
      if (r.isGateway) gateway++
    } else {
      standalone++
    }
    if (r.isHighLoadOrRelay) attention++
  }

  return { all, owned, shared, gateway, attention, standalone }
})

const segmentedTabs = computed(() => {
  const base: Array<{ key: ScopeTab; label: string; count: number }> = [
    { key: 'all', label: '全部节点', count: tabCounts.value.all },
    { key: 'owned', label: '自有设备', count: tabCounts.value.owned },
    { key: 'shared', label: '他人共享', count: tabCounts.value.shared },
    { key: 'gateway', label: '子网网关', count: tabCounts.value.gateway },
    { key: 'attention', label: '高负载 / 中继', count: tabCounts.value.attention },
  ]
  if (tabCounts.value.standalone > 0) {
    base.push({ key: 'standalone', label: '云端同步主机', count: tabCounts.value.standalone })
  }
  return base
})

const filteredRows = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return unifiedRows.value.filter((row) => {
    if (scopeFilter.value === 'owned' && (row.kind !== 'mesh' || row.isShared)) return false
    if (scopeFilter.value === 'shared' && (row.kind !== 'mesh' || !row.isShared)) return false
    if (scopeFilter.value === 'gateway' && !row.isGateway) return false
    if (scopeFilter.value === 'attention' && !row.isHighLoadOrRelay) return false
    if (scopeFilter.value === 'standalone' && row.kind !== 'standalone') return false

    if (!q) return true

    if (row.node) {
      const n = row.node
      const endpointMatch = (n.endpoints ?? []).some((e) => e.addr.toLowerCase().includes(q))
      const lanMatch = (n.lanSubnets ?? []).some((c) => c.toLowerCase().includes(q))
      const ruleMatch = (n.subnetPolicy?.allowedRules ?? []).some((c) => c.toLowerCase().includes(q))
      return (
        n.name.toLowerCase().includes(q) ||
        n.hostname.toLowerCase().includes(q) ||
        n.ownerUsername.toLowerCase().includes(q) ||
        n.osType.toLowerCase().includes(q) ||
        endpointMatch ||
        lanMatch ||
        ruleMatch
      )
    }

    const snap = row.snapshot
    return Boolean(
      snap &&
        (snap.name.toLowerCase().includes(q) || snap.hostID.toLowerCase().includes(q)),
    )
  })
})

// Hero Tile 1: Live Cloud Snapshot Pulse & Dual Curve Aggregation
const pulseStats = computed(() => {
  const total = unifiedRows.value.length
  const online = unifiedRows.value.filter((r) => r.online).length

  let cpuSum = 0
  let cpuCount = 0
  let memSum = 0
  let memCount = 0
  let peakHost = ''
  let peakCpu = -1
  let totalRx = 0
  let totalTx = 0

  for (const r of unifiedRows.value) {
    if (r.cpuPercent !== null) {
      cpuSum += r.cpuPercent
      cpuCount++
      if (r.cpuPercent > peakCpu) {
        peakCpu = r.cpuPercent
        peakHost = r.node?.name || r.snapshot?.name || '未知主机'
      }
    }
    if (r.memoryPercent !== null) {
      memSum += r.memoryPercent
      memCount++
    }
    if (r.rxRate !== null && r.rxRate > 0) totalRx += r.rxRate
    if (r.txRate !== null && r.txRate > 0) totalTx += r.txRate
  }

  return {
    total,
    online,
    avgCpu: cpuCount > 0 ? cpuSum / cpuCount : null,
    avgMem: memCount > 0 ? memSum / memCount : null,
    peakHost: peakCpu >= 0 ? peakHost : '',
    peakCpu: peakCpu >= 0 ? peakCpu : 0,
    totalRx,
    totalTx,
  }
})

function buildSmoothCurve(
  values: number[],
  width = 300,
  height = 58,
  padTop = 7,
  padBottom = 6,
): { linePath: string; areaPath: string; lastX: number; lastY: number } {
  const pts = (values.length >= 2 ? values : [values[0] ?? 8, values[0] ?? 8]).map((v, idx, arr) => {
    const clamped = Math.max(0, Math.min(100, v))
    const x = (idx / Math.max(1, arr.length - 1)) * width
    const y = height - padBottom - (clamped / 100) * (height - padTop - padBottom)
    return { x, y }
  })

  const first = pts[0] ?? { x: 0, y: height - padBottom }
  let d = `M ${first.x.toFixed(1)} ${first.y.toFixed(1)}`

  for (let i = 1; i < pts.length; i++) {
    const prev = pts[i - 1]!
    const curr = pts[i]!
    const dx = (curr.x - prev.x) * 0.42
    d += ` C ${(prev.x + dx).toFixed(1)} ${prev.y.toFixed(1)}, ${(curr.x - dx).toFixed(1)} ${curr.y.toFixed(1)}, ${curr.x.toFixed(1)} ${curr.y.toFixed(1)}`
  }

  const last = pts[pts.length - 1] ?? first
  const areaPath = `${d} L ${width} ${height} L 0 ${height} Z`
  return {
    linePath: d,
    areaPath,
    lastX: Math.min(width - 2.5, last.x),
    lastY: last.y,
  }
}

const fleetChart = computed(() => {
  const snaps = unifiedRows.value
    .map((r) => r.snapshot)
    .filter((s): s is HostSnapshot => Boolean(s))

  const extractSeries = (getter: (s: HostSnapshot) => SnapshotPoint[], fallbackAvg: number | null) => {
    const seriesList = snaps
      .map((s) =>
        (getter(s) ?? [])
          .map((pt) => pt.value)
          .filter((v): v is number => typeof v === 'number' && Number.isFinite(v)),
      )
      .filter((arr) => arr.length > 0)

    const maxLen = Math.min(
      30,
      seriesList.reduce((acc, arr) => Math.max(acc, arr.length), 0),
    )

    if (maxLen >= 2) {
      const agg: number[] = []
      for (let k = 0; k < maxLen; k++) {
        let sum = 0
        let cnt = 0
        for (const arr of seriesList) {
          const idx = arr.length - maxLen + k
          if (idx >= 0 && idx < arr.length) {
            sum += arr[idx]!
            cnt++
          }
        }
        agg.push(cnt > 0 ? sum / cnt : (fallbackAvg ?? 10))
      }
      return agg
    }

    const base = fallbackAvg !== null ? fallbackAvg : 8
    return [base, base, base, base, base, base]
  }

  const cpuSeries = extractSeries((s) => s.cpuHistory, pulseStats.value.avgCpu)
  const memSeries = extractSeries(
    (s) => s.memoryHistory,
    pulseStats.value.avgMem !== null ? pulseStats.value.avgMem : 16,
  )

  return {
    cpu: buildSmoothCurve(cpuSeries),
    mem: buildSmoothCurve(memSeries),
  }
})

// Bento Tile 2: P2P NAT Spectrum & Subnet CIDR Stats
const natStats = computed(() => {
  let publicIpv6 = 0
  let easyCone = 0
  let seqSymmetric = 0
  let relay = 0
  let offline = 0
  let ptyAuthorizedCount = 0
  const cidrSet = new Set<string>()

  for (const n of nodes.value) {
    if (n.allowHostPTY) ptyAuthorizedCount++

    if (isNodeSubnetGateway(n)) {
      if (n.subnetPolicy?.mode === 'custom_list') {
        for (const rule of n.subnetPolicy.allowedRules ?? []) {
          if (rule.trim()) cidrSet.add(rule.trim())
        }
      } else if (n.subnetPolicy?.mode === 'lan_auto') {
        if (n.lanSubnets && n.lanSubnets.length > 0) {
          for (const lan of n.lanSubnets) cidrSet.add(lan)
        } else {
          cidrSet.add(`lan:${n.id}`)
        }
      }
    }

    if (!n.online) {
      offline++
      continue
    }

    switch (n.natType) {
      case 'public_or_ipv6':
        publicIpv6++
        break
      case 'easy_cone':
        easyCone++
        break
      case 'sequential_symmetric':
        seqSymmetric++
        break
      default:
        relay++
        break
    }
  }

  const onlineTotal = publicIpv6 + easyCone + seqSymmetric + relay
  const directCount = publicIpv6 + easyCone + seqSymmetric
  const directRatio =
    onlineTotal > 0
      ? Math.round((directCount / onlineTotal) * 100)
      : nodes.value.length > 0
        ? Math.round(
            (nodes.value.filter((n) =>
              ['public_or_ipv6', 'easy_cone', 'sequential_symmetric'].includes(n.natType),
            ).length /
              nodes.value.length) *
              100,
          )
        : 0

  const segments = [
    { key: 'ipv6', label: '公网 IPv6 直连', count: publicIpv6, colorClass: 'bg-slate-900 dark:bg-emerald-300' },
    { key: 'cone', label: 'Easy NAT 打洞', count: easyCone, colorClass: 'bg-emerald-500 dark:bg-emerald-500' },
    { key: 'seq', label: '步长预测打洞', count: seqSymmetric, colorClass: 'bg-blue-500 dark:bg-sky-400' },
    { key: 'relay', label: '加密中继 /relay', count: relay, colorClass: 'bg-amber-500 dark:bg-amber-400' },
    { key: 'off', label: '离线', count: offline, colorClass: 'bg-slate-300 dark:bg-slate-700' },
  ]

  return {
    publicIpv6,
    easyCone,
    seqSymmetric,
    relay,
    offline,
    directRatio,
    declaredCidrCount: cidrSet.size,
    ptyAuthorizedCount,
    segments,
    hasAny: nodes.value.length > 0,
  }
})

// Formatting Helpers
function formatByteRate(bytesPerSec?: number | null): string {
  if (bytesPerSec === null || bytesPerSec === undefined || !Number.isFinite(bytesPerSec) || bytesPerSec <= 0) {
    return '0.0 KB/s'
  }
  if (bytesPerSec >= 1024 * 1024) {
    const mb = bytesPerSec / (1024 * 1024)
    return `${mb >= 100 ? mb.toFixed(0) : mb.toFixed(1)} MB/s`
  }
  if (bytesPerSec >= 1024) {
    const kb = bytesPerSec / 1024
    return `${kb >= 100 ? kb.toFixed(0) : kb.toFixed(1)} KB/s`
  }
  return `${Math.round(bytesPerSec)} B/s`
}

function buildSparklinePath(points: SnapshotPoint[], fallbackVal?: number | null): string {
  const vals = (points ?? [])
    .map((p) => p.value)
    .filter((v): v is number => typeof v === 'number' && Number.isFinite(v))

  if (vals.length >= 2) {
    return vals
      .map((v, idx) => {
        const x = 1 + (idx / (vals.length - 1)) * 54
        const y = 20 - (Math.max(0, Math.min(100, v)) / 100) * 16.5
        return `${idx === 0 ? 'M' : 'L'} ${x.toFixed(1)} ${y.toFixed(1)}`
      })
      .join(' ')
  }

  const single = vals[0] ?? fallbackVal
  if (typeof single === 'number' && Number.isFinite(single)) {
    const y = (20 - (Math.max(0, Math.min(100, single)) / 100) * 16.5).toFixed(1)
    return `M 1 ${y} L 55 ${y}`
  }

  return ''
}

function formatTransportLabel(row: UnifiedHostRow): {
  title: string
  subtitle: string
  tone: 'normal' | 'amber' | 'muted'
} {
  if (row.kind === 'standalone') {
    const ts = row.snapshot?.sampledAt
      ? formatRelativeTime(new Date(row.snapshot.sampledAt).toISOString())
      : '实时'
    if (!row.online) {
      return { title: '连接已断开', subtitle: `上次采样 ${ts}`, tone: 'muted' }
    }
    return { title: '云端遥测通道', subtitle: `采样同步 · ${ts}`, tone: 'normal' }
  }

  const node = row.node!
  const rel = formatRelativeTime(node.lastSeenAt)
  if (!node.online) {
    return { title: '连接已断开', subtitle: `${rel}离线`, tone: 'muted' }
  }

  switch (node.natType) {
    case 'public_or_ipv6':
      return { title: '公网 IPv6 直连', subtitle: `活跃 · ${rel}`, tone: 'normal' }
    case 'easy_cone':
      return { title: 'Easy NAT 打洞直连', subtitle: `Cone UDP · ${rel}`, tone: 'normal' }
    case 'sequential_symmetric':
      return { title: '步长预测打洞', subtitle: `端口预测 · ${rel}`, tone: 'normal' }
    case 'hard_symmetric':
      return { title: '对称型 NAT / 中继兜底', subtitle: `加密 /relay · ${rel}`, tone: 'amber' }
    default:
      return { title: 'STUN 探测协商中', subtitle: `信令在线 · ${rel}`, tone: 'normal' }
  }
}

function formatAlertSummary(ev: AlertEventInfo): string {
  const metricMap: Record<string, string> = {
    cpu: 'CPU',
    memory: '内存',
    disk: '磁盘',
    offline: '离线',
  }
  const metricLabel = metricMap[ev.metric] ?? '指标'
  if (ev.metric === 'offline') {
    return ev.kind === 'recovered'
      ? '节点重连恢复'
      : `离线超 ${Math.max(1, Math.round(ev.threshold || 30))}s`
  }
  const valStr = Number.isFinite(ev.value) ? `${Math.round(ev.value)}%` : ''
  return ev.kind === 'recovered'
    ? `${metricLabel} 恢复${valStr ? ` (${valStr})` : ''}`
    : `${metricLabel} 触发${valStr ? ` (${valStr})` : ''}`
}

function getNodeRouteTags(node: NodeInfo): Array<{ text: string; kind: 'cidr' | 'pty' | 'muted' }> {
  const tags: Array<{ text: string; kind: 'cidr' | 'pty' | 'muted' }> = []
  const active = node.isSharedWithMe ? true : node.actAsConnector
  const mode = active ? (node.subnetPolicy?.mode ?? 'none') : 'none'

  if (mode === 'custom_list') {
    const rules = node.subnetPolicy?.allowedRules ?? []
    for (const r of rules.slice(0, 2)) {
      tags.push({ text: r.includes('/') ? `CIDR ${r}` : r, kind: 'cidr' })
    }
    if (rules.length > 2) {
      tags.push({ text: `+${rules.length - 2} 条规则`, kind: 'cidr' })
    }
  } else if (mode === 'lan_auto') {
    const lans = node.lanSubnets ?? []
    if (lans[0]) {
      tags.push({ text: `CIDR ${lans[0]}`, kind: 'cidr' })
      if (lans.length > 1) tags.push({ text: `+${lans.length - 1} 网段`, kind: 'cidr' })
    } else {
      tags.push({ text: 'LAN 自动路由', kind: 'cidr' })
    }
  } else if (node.isSharedWithMe) {
    tags.push({ text: '单机授权票据', kind: 'muted' })
  }

  if (node.allowHostPTY) {
    tags.push({ text: 'PTY 终端已授权', kind: 'pty' })
  }

  if (tags.length === 0) {
    tags.push({ text: node.allowHostMetrics ? '本机只读监控' : '最小隔离态', kind: 'muted' })
  }

  return tags
}

async function copyText(text: string, key: string, label: string) {
  try {
    await navigator.clipboard.writeText(text)
    copiedKey.value = key
    toast({
      title: `已复制${label}`,
      description: text,
      variant: 'success',
    })
    window.setTimeout(() => {
      if (copiedKey.value === key) copiedKey.value = null
    }, 1800)
  } catch {
    toast({
      title: '复制失败',
      description: '请手动选中文本复制',
      variant: 'destructive',
    })
  }
}

// Interactive Workflows (100% preserved)
function openRenameDialog(node: NodeInfo) {
  renameTarget.value = node
  renameInput.value = node.name
  renameOpen.value = true
}

async function submitRename() {
  if (!renameTarget.value || !renameInput.value.trim()) return
  renameSubmitting.value = true
  try {
    const updated = await api.nodes.rename(renameTarget.value.id, renameInput.value.trim())
    nodes.value = nodes.value.map((n) => (n.id === updated.id ? updated : n))
    toast({
      title: '设备名称已更新',
      description: `已重命名为「${updated.name}」`,
      variant: 'success',
    })
    renameOpen.value = false
  } catch (err) {
    toast({
      title: '重命名失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    renameSubmitting.value = false
  }
}

function openPolicyDialog(node: NodeInfo) {
  policyTarget.value = node
  policyAllowMetrics.value = node.allowHostMetrics
  policyAllowPTY.value = node.allowHostPTY
  policyActAsConnector.value = node.actAsConnector
  policySubnetMode.value = node.subnetPolicy?.mode || 'none'
  policySubnetRules.value = [...(node.subnetPolicy?.allowedRules ?? [])]
  policyOpen.value = true
}

function openSharedTicketDetail(node: NodeInfo) {
  ticketDetailTarget.value = node
  ticketDetailOpen.value = true
}

function handlePolicyModeChange(mode: SubnetMode) {
  policySubnetMode.value = mode
  if (mode !== 'none' && !policyActAsConnector.value) {
    policyActAsConnector.value = true
  }
}

async function submitPolicy() {
  if (!policyTarget.value) return
  if (
    policyActAsConnector.value &&
    policySubnetMode.value === 'custom_list' &&
    policySubnetRules.value.length === 0
  ) {
    toast({
      title: '请添加至少一条子网白名单规则',
      description: '选择零信任白名单模式时，请填写允许转发的 CIDR 或 IP(:端口)',
      variant: 'destructive',
    })
    return
  }

  policySubmitting.value = true
  try {
    const effectiveMode: SubnetMode = policyActAsConnector.value ? policySubnetMode.value : 'none'
    const updated = await api.nodes.updatePolicy(policyTarget.value.id, {
      allowHostMetrics: policyAllowMetrics.value,
      allowHostPTY: policyAllowPTY.value,
      actAsConnector: policyActAsConnector.value && effectiveMode !== 'none',
      subnetPolicy: {
        mode: effectiveMode,
        allowedRules: effectiveMode === 'custom_list' ? policySubnetRules.value : [],
      },
    })
    nodes.value = nodes.value.map((n) => (n.id === updated.id ? updated : n))
    toast({
      title: '节点路由与安全策略已下发',
      description: `已通过 WSS 信令实时同步至「${updated.name}」`,
      variant: 'success',
    })
    policyOpen.value = false
  } catch (err) {
    toast({
      title: '更新节点策略失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    policySubmitting.value = false
  }
}

function openDeleteDialog(node: NodeInfo) {
  deleteTarget.value = node
  deleteOpen.value = true
}

async function confirmDeleteOrLeave() {
  if (!deleteTarget.value) return
  const target = deleteTarget.value
  deleteSubmitting.value = true
  try {
    if (target.isSharedWithMe && target.grantId) {
      await api.shares.revokeGrant(target.grantId)
      nodes.value = nodes.value.filter((n) => n.id !== target.id)
      toast({
        title: '已退出该共享设备',
        description: `已移除来自 @${target.ownerUsername} 的节点「${target.name}」`,
        variant: 'success',
      })
    } else {
      await api.nodes.remove(target.id)
      nodes.value = nodes.value.filter((n) => n.id !== target.id)
      toast({
        title: '设备已解绑移除',
        description: `节点「${target.name}」已从组网中移除`,
        variant: 'success',
      })
    }
    deleteOpen.value = false
    if (ticketDetailTarget.value?.id === target.id) {
      ticketDetailOpen.value = false
    }
  } catch (err) {
    toast({
      title: '操作失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    deleteSubmitting.value = false
  }
}

function goCreateShare(node?: NodeInfo) {
  if (node) {
    router.push({ path: '/shares', query: { createForNode: node.id } })
  } else {
    router.push({ path: '/shares', query: { create: '1' } })
  }
}

async function submitQuickRedeem() {
  const code = parsedRedeemCode.value
  if (!code) {
    toast({
      title: '请输入共享码或邀请链接',
      description: '支持 SM-XXXX-XXXX 共享码或 sshmon://share/... 链接',
      variant: 'destructive',
    })
    return
  }

  redeeming.value = true
  try {
    const grant = await api.shares.redeem({ code })
    redeemRawInput.value = ''
    redeemDialogOpen.value = false
    await fetchWorkspaceData(false)
    toast({
      title: '共享码兑换成功',
      description: `已接入 @${grant.ownerUsername} 的节点「${grant.nodeName}」`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '兑换失败',
      description: err instanceof Error ? err.message : '共享码无效、已过期或已达人数上限',
      variant: 'destructive',
    })
  } finally {
    redeeming.value = false
  }
}

async function handleQuickIssueWatchToken() {
  watchDialogOpen.value = true
  if (issuedWatchToken.value) return
  await rotateWatchToken()
}

async function rotateWatchToken() {
  watchTokenCreating.value = true
  try {
    issuedWatchToken.value = await api.watch.createToken()
    toast({
      title: 'Watch 只读令牌已签发',
      description: '请妥善复制保存，服务端仅存储 SHA-256 摘要',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '签发 Watch 令牌失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    watchTokenCreating.value = false
  }
}
</script>

<template>
  <div class="space-y-4">
    <!-- Editorial Web Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
      <div>
        <h1 class="text-[21px] font-bold tracking-[-0.025em] text-slate-900 dark:text-slate-50">
          组网与云监控
        </h1>
        <p class="mt-0.5 text-[12.5px] text-slate-500 dark:text-slate-400">
          统一编排零信任 Ed25519 组网节点、内网 CIDR 子网路由宣告，以及内存驻留的多机实时遥测快照池。
        </p>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] bg-white px-3.5 text-[12.5px] font-semibold text-slate-900 whitespace-nowrap shadow-[0_1px_2px_rgba(15,23,42,0.03)] transition-colors hover:bg-slate-50 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-100 dark:shadow-none dark:hover:bg-white/[0.05]"
          @click="redeemDialogOpen = true"
        >
          <KeyRound class="h-3.5 w-3.5 text-slate-600 dark:text-slate-300" />
          兑换共享码
        </button>

        <button
          type="button"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-[#0F172A] bg-[#0F172A] px-3.5 text-[12.5px] font-semibold text-white whitespace-nowrap shadow-[0_1px_2px_rgba(15,23,42,0.14)] transition-colors hover:bg-slate-800 dark:border-[#F8FAFC] dark:bg-[#F8FAFC] dark:text-[#090B0E] dark:shadow-none dark:hover:bg-slate-200"
          @click="goCreateShare()"
        >
          <Plus class="h-3.5 w-3.5 stroke-[2.2]" />
          签发共享票据
        </button>
      </div>
    </div>

    <!-- Error Banner -->
    <div
      v-if="errorMsg"
      class="flex items-center justify-between gap-3 rounded-[10px] border border-rose-500/25 bg-rose-50/80 px-4 py-2.5 text-[12.5px] text-rose-700 dark:border-rose-400/25 dark:bg-rose-500/10 dark:text-rose-300"
    >
      <span>{{ errorMsg }}</span>
      <button
        type="button"
        class="rounded border border-rose-500/30 px-2.5 py-1 text-[11.5px] font-semibold whitespace-nowrap hover:bg-rose-100 dark:hover:bg-rose-500/20"
        @click="fetchWorkspaceData(false)"
      >
        重新加载
      </button>
    </div>

    <!-- 12-Column Asymmetric Bento Grid (5 + 4 + 3) -->
    <section class="grid grid-cols-1 gap-3.5 lg:grid-cols-12">
      <!-- Span 5: Cloud Snapshot Telemetry Pulse -->
      <div
        class="flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] bg-white px-[17px] py-[15px] shadow-[0_1px_2px_rgba(15,23,42,0.035)] lg:col-span-5 dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
      >
        <div class="mb-2.5 flex items-center justify-between gap-2">
          <div class="flex items-center gap-1.5 text-[12.5px] font-semibold text-slate-600 dark:text-slate-300">
            <span>云端主机实时脉冲</span>
            <span
              class="rounded-[5px] border border-slate-900/[0.075] bg-[#F8FAFC] px-1.5 py-0.5 font-mono text-[10.5px] font-normal tabular-nums text-slate-500 dark:border-white/[0.075] dark:bg-[#0B0E13] dark:text-slate-400"
            >
              3s 动态采样
            </span>
          </div>
          <span
            class="rounded-full border border-emerald-600/20 bg-emerald-50 px-2 py-0.5 text-[11px] font-semibold tabular-nums text-emerald-700 whitespace-nowrap dark:border-emerald-400/25 dark:bg-emerald-500/12 dark:text-emerald-300"
          >
            内存快照池 · 零落盘
          </span>
        </div>

        <div class="grid grid-cols-1 items-center gap-3 sm:grid-cols-[132px_minmax(0,1fr)]">
          <div class="min-w-0">
            <div
              class="text-[28px] leading-[1.05] font-bold tracking-[-0.03em] tabular-nums text-slate-900 dark:text-slate-50"
            >
              {{ pulseStats.online }}
              <span class="text-[15px] font-medium text-slate-400 dark:text-slate-500">
                / {{ pulseStats.total }} 在线
              </span>
            </div>

            <div class="mt-2 flex flex-col gap-1 text-[11.5px] tabular-nums text-slate-600 dark:text-slate-400">
              <div class="flex items-center gap-1.5">
                <span class="inline-block h-[7px] w-[7px] shrink-0 rounded-full bg-slate-900 dark:bg-slate-100" />
                <span>均值 CPU</span>
                <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
                  {{ pulseStats.avgCpu !== null ? `${pulseStats.avgCpu.toFixed(1)}%` : '—' }}
                </strong>
              </div>
              <div class="flex items-center gap-1.5">
                <span class="inline-block h-[7px] w-[7px] shrink-0 rounded-full bg-emerald-500 dark:bg-emerald-400" />
                <span>均值内存</span>
                <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
                  {{ pulseStats.avgMem !== null ? `${pulseStats.avgMem.toFixed(1)}%` : '—' }}
                </strong>
              </div>
            </div>
          </div>

          <div
            class="min-w-0 overflow-hidden rounded-[8px] border border-slate-900/[0.06] bg-[#F8FAFC] px-2.5 pt-2 pb-1.5 text-slate-900 dark:border-white/[0.06] dark:bg-[#0B0E13] dark:text-slate-100"
          >
            <svg
              width="100%"
              height="58"
              viewBox="0 0 300 58"
              preserveAspectRatio="none"
              class="block"
            >
              <defs>
                <linearGradient id="fleetCpuAreaGrad" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stop-color="currentColor" stop-opacity="0.15" />
                  <stop offset="100%" stop-color="currentColor" stop-opacity="0.0" />
                </linearGradient>
              </defs>
              <line
                x1="0"
                y1="14"
                x2="300"
                y2="14"
                class="stroke-slate-200 dark:stroke-white/[0.07]"
                stroke-dasharray="3 3"
                stroke-width="1"
              />
              <line
                x1="0"
                y1="38"
                x2="300"
                y2="38"
                class="stroke-slate-200 dark:stroke-white/[0.07]"
                stroke-dasharray="3 3"
                stroke-width="1"
              />
              <!-- Memory Curve -->
              <path
                :d="fleetChart.mem.linePath"
                fill="none"
                class="stroke-emerald-500 dark:stroke-emerald-400"
                stroke-width="1.6"
                stroke-dasharray="3 2"
              />
              <!-- CPU Area + Smooth Curve -->
              <path :d="fleetChart.cpu.areaPath" fill="url(#fleetCpuAreaGrad)" />
              <path
                :d="fleetChart.cpu.linePath"
                fill="none"
                stroke="currentColor"
                stroke-width="2"
              />
              <circle
                :cx="fleetChart.cpu.lastX"
                :cy="fleetChart.cpu.lastY"
                r="2.8"
                fill="currentColor"
              />
            </svg>

            <div
              class="mt-1 flex items-center justify-between gap-2 text-[10.5px] tabular-nums text-slate-500 whitespace-nowrap dark:text-slate-400"
            >
              <span class="min-w-0 truncate">
                <template v-if="pulseStats.peakHost">
                  峰值
                  <strong
                    :class="
                      pulseStats.peakCpu >= 90
                        ? 'text-rose-600 dark:text-rose-400'
                        : pulseStats.peakCpu >= 80
                          ? 'text-amber-600 dark:text-amber-400'
                          : 'text-slate-800 dark:text-slate-200'
                    "
                  >
                    {{ pulseStats.peakHost }} ({{ Math.round(pulseStats.peakCpu) }}%)
                  </strong>
                </template>
                <template v-else>
                  实时脉冲基线已就绪
                </template>
              </span>
              <span class="shrink-0 font-mono text-slate-600 dark:text-slate-300">
                ↓ {{ formatByteRate(pulseStats.totalRx) }} · ↑ {{ formatByteRate(pulseStats.totalTx) }}
              </span>
            </div>
          </div>
        </div>
      </div>

      <!-- Span 4: P2P NAT Spectrum & Subnet Routing -->
      <div
        class="flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] bg-white px-[17px] py-[15px] shadow-[0_1px_2px_rgba(15,23,42,0.035)] lg:col-span-4 dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
      >
        <div>
          <div class="mb-2 flex items-center justify-between gap-2">
            <span class="text-[12.5px] font-semibold text-slate-600 dark:text-slate-300">
              P2P 穿透光谱与子网路由
            </span>
            <span
              class="rounded-full border border-emerald-600/20 bg-emerald-50 px-2 py-0.5 text-[11px] font-semibold tabular-nums text-emerald-700 whitespace-nowrap dark:border-emerald-400/25 dark:bg-emerald-500/12 dark:text-emerald-300"
            >
              {{ natStats.directRatio }}% 免中继直连
            </span>
          </div>

          <!-- 5-Segment Horizontal Spectrum Bar -->
          <div class="my-2.5 flex h-[9px] gap-[3px]">
            <template v-if="natStats.hasAny">
              <template v-for="seg in natStats.segments" :key="seg.key">
                <div
                  v-if="seg.count > 0"
                  class="h-full rounded-[3px] transition-all"
                  :class="seg.colorClass"
                  :style="{ flex: seg.count }"
                  :title="`${seg.label}: ${seg.count} 台`"
                />
              </template>
            </template>
            <div
              v-else
              class="h-full flex-1 rounded-[3px] bg-slate-200 dark:bg-white/[0.08]"
            />
          </div>

          <!-- 2x2 Tabular Legend -->
          <div class="grid grid-cols-2 gap-x-3.5 gap-y-1.5 text-[11.5px] tabular-nums text-slate-600 dark:text-slate-400">
            <div class="flex items-center justify-between">
              <span class="flex items-center gap-1.5">
                <i class="inline-block h-2 w-2 rounded-[2px] bg-slate-900 dark:bg-emerald-300" />
                公网 IPv6 直连
              </span>
              <strong class="font-mono text-slate-900 dark:text-slate-100">{{ natStats.publicIpv6 }}</strong>
            </div>
            <div class="flex items-center justify-between">
              <span class="flex items-center gap-1.5">
                <i class="inline-block h-2 w-2 rounded-[2px] bg-emerald-500" />
                Easy NAT 打洞
              </span>
              <strong class="font-mono text-slate-900 dark:text-slate-100">{{ natStats.easyCone }}</strong>
            </div>
            <div class="flex items-center justify-between">
              <span class="flex items-center gap-1.5">
                <i class="inline-block h-2 w-2 rounded-[2px] bg-blue-500 dark:bg-sky-400" />
                步长预测打洞
              </span>
              <strong class="font-mono text-slate-900 dark:text-slate-100">{{ natStats.seqSymmetric }}</strong>
            </div>
            <div class="flex items-center justify-between">
              <span class="flex items-center gap-1.5">
                <i class="inline-block h-2 w-2 rounded-[2px] bg-amber-500 dark:bg-amber-400" />
                加密中继 /relay
              </span>
              <strong class="font-mono text-slate-900 dark:text-slate-100">{{ natStats.relay }}</strong>
            </div>
          </div>
        </div>

        <div>
          <div class="my-2.5 h-px bg-[#EEF1F5] dark:bg-white/[0.06]" />
          <div class="flex items-center justify-between text-[11.5px] tabular-nums text-slate-500 dark:text-slate-400">
            <span>
              已宣告内网段:
              <strong class="font-semibold text-slate-900 dark:text-slate-100">
                {{ natStats.declaredCidrCount }} 条 CIDR
              </strong>
            </span>
            <span>
              远端 PTY 已授权:
              <strong class="font-semibold text-slate-900 dark:text-slate-100">
                {{ natStats.ptyAuthorizedCount }} 台
              </strong>
            </span>
          </div>
        </div>
      </div>

      <!-- Span 3: 7x24 Cloud Alert Sentinel -->
      <div
        class="flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] bg-white px-[17px] py-[15px] shadow-[0_1px_2px_rgba(15,23,42,0.035)] lg:col-span-3 dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
      >
        <div>
          <div class="mb-2.5 flex items-center justify-between gap-2">
            <span class="text-[12.5px] font-semibold text-slate-600 dark:text-slate-300">
              7×24 云端告警哨兵
            </span>
            <span
              class="rounded-[5px] border border-slate-900/[0.075] bg-[#F8FAFC] px-1.5 py-0.5 font-mono text-[10.5px] text-slate-500 dark:border-white/[0.075] dark:bg-[#0B0E13] dark:text-slate-400"
            >
              APNs ES256
            </span>
          </div>

          <!-- Latest 2 Alert Transition Items or Calm Emerald State -->
          <div v-if="alertEvents.length > 0" class="flex flex-col gap-1.5 tabular-nums">
            <div
              v-for="ev in alertEvents.slice(0, 2)"
              :key="ev.id"
              class="flex items-center justify-between gap-2 rounded-[7px] border border-slate-900/[0.06] bg-[#F8FAFC] px-2.5 py-1.5 text-[11.5px] dark:border-white/[0.06] dark:bg-[#0B0E13]"
            >
              <span class="flex min-w-0 items-center gap-1.5 font-medium text-slate-900 dark:text-slate-100">
                <span
                  class="h-1.5 w-1.5 shrink-0 rounded-full"
                  :class="ev.kind === 'recovered' ? 'bg-emerald-500' : 'bg-amber-500'"
                />
                <span class="truncate">
                  {{ ev.hostName || ev.hostID.slice(0, 8) }} · {{ formatAlertSummary(ev) }}
                </span>
              </span>
              <span class="shrink-0 font-mono text-[10.5px] text-slate-500 dark:text-slate-400">
                {{ formatRelativeTime(ev.createdAt) }}
              </span>
            </div>
          </div>

          <div
            v-else
            class="flex items-center gap-2 rounded-[8px] border border-emerald-600/18 bg-emerald-50/70 px-3 py-3 text-[11.5px] font-medium text-emerald-800 dark:border-emerald-400/20 dark:bg-emerald-500/10 dark:text-emerald-300"
          >
            <span class="h-2 w-2 shrink-0 rounded-full bg-emerald-500 dark:bg-emerald-400" />
            <span>当前全网指标平稳，无异常跃迁</span>
          </div>
        </div>

        <div>
          <div class="my-2 h-px bg-[#EEF1F5] dark:bg-white/[0.06]" />
          <div class="flex items-center justify-between gap-2 text-[11.5px]">
            <span class="text-slate-500 dark:text-slate-400">迟滞防抖守护</span>
            <button
              type="button"
              class="font-semibold text-slate-900 whitespace-nowrap transition-colors hover:text-emerald-600 dark:text-slate-100 dark:hover:text-emerald-400"
              @click="router.push('/alerts')"
            >
              管理规则与 Watch 令牌 →
            </button>
          </div>
        </div>
      </div>
    </section>

    <!-- Unified Crisp Web Data Table Card -->
    <section
      class="overflow-hidden rounded-[12px] border border-slate-900/[0.075] bg-white shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
    >
      <!-- Integrated Top Toolbar -->
      <div
        class="flex flex-col gap-2.5 border-b border-[#EEF1F5] px-4 py-2.5 lg:flex-row lg:items-center lg:justify-between dark:border-white/[0.06]"
      >
        <!-- Concentric Segmented Tabs (outer 8px, padding 3px -> inner 5px) -->
        <div
          class="inline-flex flex-wrap items-center gap-[2px] rounded-[8px] bg-[#F1F5F9] p-[3px] tabular-nums dark:border dark:border-white/[0.06] dark:bg-[#0B0E13]"
        >
          <button
            v-for="tab in segmentedTabs"
            :key="tab.key"
            type="button"
            class="inline-flex items-center gap-1.5 rounded-[5px] px-2.5 py-[4.5px] text-[12px] whitespace-nowrap transition-colors"
            :class="
              scopeFilter === tab.key
                ? 'bg-white font-semibold text-slate-900 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:bg-[#1E2430] dark:text-slate-50 dark:shadow-none'
                : 'font-medium text-slate-600 hover:text-slate-900 dark:text-slate-400 dark:hover:text-slate-200'
            "
            @click="scopeFilter = tab.key"
          >
            <span>{{ tab.label }}</span>
            <span
              class="font-mono text-[10.5px]"
              :class="
                scopeFilter === tab.key
                  ? 'text-slate-600 dark:text-slate-300'
                  : 'text-slate-400 dark:text-slate-500'
              "
            >
              {{ tab.count }}
            </span>
          </button>
        </div>

        <!-- Search Input + Watch Token Action + Refresh -->
        <div class="flex flex-wrap items-center gap-2">
          <div class="relative min-w-[210px] flex-1 sm:w-60 sm:flex-initial">
            <Search
              class="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-slate-400 dark:text-slate-500"
            />
            <input
              v-model="searchQuery"
              type="text"
              placeholder="搜索节点、主机名、端点或 CIDR..."
              class="h-[30px] w-full rounded-[7px] border border-slate-900/[0.09] bg-[#F8FAFC] pr-3 pl-8 text-[12px] text-slate-900 placeholder:text-slate-400 focus:border-slate-900/30 focus:bg-white focus:outline-none dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-100 dark:placeholder:text-slate-500 dark:focus:border-emerald-400/40"
            />
          </div>

          <button
            type="button"
            class="inline-flex h-[30px] items-center gap-1.5 rounded-[7px] border border-slate-900/[0.09] bg-white px-2.5 text-[12px] font-medium text-slate-700 whitespace-nowrap transition-colors hover:bg-slate-50 hover:text-slate-900 dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-300 dark:hover:bg-white/[0.05] dark:hover:text-slate-100"
            @click="handleQuickIssueWatchToken"
          >
            <Watch class="h-3.5 w-3.5 text-emerald-600 dark:text-emerald-400" />
            签发 Watch 令牌
          </button>

          <button
            type="button"
            class="inline-flex h-[30px] w-[30px] items-center justify-center rounded-[7px] border border-slate-900/[0.09] bg-white text-slate-600 transition-colors hover:bg-slate-50 hover:text-slate-900 disabled:opacity-50 dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-400 dark:hover:bg-white/[0.05] dark:hover:text-slate-100"
            title="立即刷新节点与快照"
            :disabled="refreshing"
            @click="fetchWorkspaceData(false)"
          >
            <RefreshCw class="h-3.5 w-3.5" :class="refreshing ? 'animate-spin' : ''" />
          </button>
        </div>
      </div>

      <!-- Crisp 6-Column Data Table -->
      <div class="overflow-x-auto">
        <table class="w-full min-w-[1040px] table-fixed border-collapse text-left tabular-nums">
          <colgroup>
            <col class="w-[21%]" />
            <col class="w-[19%]" />
            <col class="w-[14.5%]" />
            <col class="w-[13%]" />
            <col class="w-[14%]" />
            <col class="w-[18.5%]" />
          </colgroup>
          <thead>
            <tr
              class="h-[36px] border-b border-[#EEF1F5] bg-[#FAFBFD] text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:border-white/[0.06] dark:bg-white/[0.02] dark:text-slate-400"
            >
              <th class="pr-3 pl-4 whitespace-nowrap">节点与运行环境</th>
              <th class="px-3 whitespace-nowrap">端点与子网路由策略</th>
              <th class="px-3 whitespace-nowrap">传输链路 · NAT</th>
              <th class="px-3 whitespace-nowrap">实时负载 (CPU / MEM)</th>
              <th class="px-3 text-right whitespace-nowrap">30s 脉冲 · 吞吐</th>
              <th class="pr-4 pl-2.5 text-right whitespace-nowrap">操作</th>
            </tr>
          </thead>

          <tbody>
            <!-- Loading State -->
            <tr v-if="initialLoading && unifiedRows.length === 0">
              <td
                colspan="6"
                class="px-4 py-14 text-center text-[13px] text-slate-500 dark:text-slate-400"
              >
                正在同步组网拓扑与云端内存快照池...
              </td>
            </tr>

            <!-- Empty State -->
            <tr v-else-if="filteredRows.length === 0">
              <td colspan="6" class="px-4 py-14 text-center">
                <div class="mx-auto max-w-md space-y-2">
                  <Laptop class="mx-auto h-7 w-7 text-slate-400 dark:text-slate-500" />
                  <p class="text-[13.5px] font-semibold text-slate-900 dark:text-slate-100">
                    {{ searchQuery || scopeFilter !== 'all' ? '没有匹配筛选条件的节点' : '暂未接入组网设备或监控主机' }}
                  </p>
                  <p class="text-[12px] leading-relaxed text-slate-500 dark:text-slate-400">
                    在任意 macOS / Linux 主机启动
                    <code class="rounded bg-slate-100 px-1.5 py-0.5 font-mono text-[11px] dark:bg-white/[0.08]">
                      sshmon-netd
                    </code>
                    登录当前账号，或点击上方「兑换共享码」接入协作方授权节点。
                  </p>
                </div>
              </td>
            </tr>

            <!-- Unified Rows -->
            <tr
              v-for="row in filteredRows"
              :key="row.rowKey"
              class="h-[58px] border-b border-[#EEF1F5] transition-colors last:border-b-0 dark:border-white/[0.06]"
              :class="[
                row.isHighLoadOrRelay
                  ? 'bg-amber-50/40 hover:bg-amber-50/70 dark:bg-amber-500/[0.045] dark:hover:bg-amber-500/[0.075]'
                  : 'hover:bg-slate-50/70 dark:hover:bg-white/[0.02]',
                !row.online ? 'opacity-75' : '',
              ]"
            >
              <!-- 1. Node & Environment (Static Status Dot) -->
              <td class="py-2.5 pr-3 pl-4 align-middle">
                <div class="flex min-w-0 items-center gap-2">
                  <span
                    class="h-2 w-2 shrink-0 rounded-full"
                    :class="
                      !row.online
                        ? 'bg-slate-300 dark:bg-slate-600'
                        : (row.cpuPercent !== null && row.cpuPercent >= 80) ||
                            (row.memoryPercent !== null && row.memoryPercent >= 90)
                          ? 'bg-amber-500 shadow-[0_0_0_3px_rgba(245,158,11,0.16)]'
                          : 'bg-emerald-500'
                    "
                  />

                  <div class="min-w-0 max-w-[225px] flex-1">
                    <div class="flex min-w-0 items-center gap-1.5">
                      <span
                        class="truncate text-[13px] font-semibold tracking-[-0.01em] text-slate-900 dark:text-slate-100"
                      >
                        {{ row.node ? row.node.name : row.snapshot?.name }}
                      </span>

                      <span
                        v-if="row.node?.isSharedWithMe"
                        class="shrink-0 rounded-[5px] bg-indigo-50 px-1.5 py-0.5 text-[10.5px] font-semibold text-indigo-600 whitespace-nowrap dark:bg-indigo-500/15 dark:text-indigo-300"
                      >
                        @{{ row.node.ownerUsername }} 共享
                      </span>

                      <span
                        v-else-if="row.kind === 'standalone'"
                        class="shrink-0 rounded-[5px] bg-sky-50 px-1.5 py-0.5 text-[10.5px] font-semibold text-sky-700 whitespace-nowrap dark:bg-sky-500/15 dark:text-sky-300"
                      >
                        云端同步主机
                      </span>
                    </div>

                    <div class="mt-0.5 truncate text-[11px] text-slate-500 dark:text-slate-400">
                      <template v-if="row.node">
                        <span class="font-mono">{{ row.node.hostname || row.node.id.slice(0, 8) }}</span>
                        <span> · {{ formatOSLabel(row.node.osType) }}</span>
                        <span v-if="row.node.version" class="font-mono">
                          · v{{ row.node.version.replace(/^v/, '') }}
                        </span>
                        <span
                          v-if="row.temperatureCelsius !== null"
                          class="font-mono"
                          :class="
                            row.temperatureCelsius >= 75
                              ? 'font-semibold text-amber-600 dark:text-amber-400'
                              : ''
                          "
                        >
                          · {{ Math.round(row.temperatureCelsius) }}°C
                        </span>
                      </template>
                      <template v-else>
                        <span class="font-mono">{{ row.snapshot?.hostID.slice(0, 12) }}</span>
                        <span> · 遥测快照同步</span>
                        <span v-if="row.temperatureCelsius !== null" class="font-mono">
                          · {{ Math.round(row.temperatureCelsius) }}°C
                        </span>
                      </template>
                    </div>
                  </div>
                </div>
              </td>

              <!-- 2. Endpoint & Subnet Routing Policy -->
              <td class="px-3 py-2.5 align-middle">
                <div class="min-w-0 max-w-[205px]">
                  <template v-if="row.node">
                    <div
                      v-if="row.node.endpoints && row.node.endpoints.length > 0"
                      class="flex min-w-0 items-center gap-1"
                    >
                      <button
                        type="button"
                        class="group inline-flex min-w-0 max-w-full items-center gap-1 font-mono text-[11.5px] font-medium text-slate-900 transition-colors hover:text-emerald-600 dark:text-slate-100 dark:hover:text-emerald-400"
                        :title="`点击复制端点: ${row.node.endpoints[0]?.addr}`"
                        @click="
                          copyText(
                            row.node.endpoints[0]?.addr ?? '',
                            `ep-${row.node.id}`,
                            '节点端点',
                          )
                        "
                      >
                        <span class="truncate">{{ row.node.endpoints[0]?.addr }}</span>
                        <Check
                          v-if="copiedKey === `ep-${row.node.id}`"
                          class="h-3 w-3 shrink-0 text-emerald-500"
                        />
                        <Copy
                          v-else
                          class="h-3 w-3 shrink-0 text-slate-400 group-hover:text-emerald-500 dark:text-slate-500"
                        />
                      </button>
                      <span
                        v-if="row.node.endpoints.length > 1"
                        class="shrink-0 rounded bg-slate-100 px-1 py-0.2 font-mono text-[10px] text-slate-500 dark:bg-white/[0.06] dark:text-slate-400"
                        :title="row.node.endpoints.map((e) => `${e.kind}: ${e.addr}`).join('\n')"
                      >
                        +{{ row.node.endpoints.length - 1 }}
                      </span>
                    </div>
                    <div v-else class="truncate font-mono text-[11.5px] text-slate-400 dark:text-slate-500">
                      — 未上报活跃端点
                    </div>

                    <div class="mt-1 flex flex-wrap items-center gap-1 overflow-hidden">
                      <span
                        v-for="(tag, idx) in getNodeRouteTags(row.node)"
                        :key="idx"
                        class="max-w-full truncate rounded-[4px] px-1.5 py-0.5 text-[10px] whitespace-nowrap"
                        :class="
                          tag.kind === 'pty'
                            ? 'bg-amber-100/80 font-semibold text-amber-800 dark:bg-amber-500/15 dark:text-amber-300'
                            : tag.kind === 'cidr'
                              ? 'border border-slate-900/[0.07] bg-[#F1F5F9] font-mono text-slate-700 dark:border-white/[0.08] dark:bg-white/[0.05] dark:text-slate-300'
                              : 'bg-slate-100 text-slate-500 dark:bg-white/[0.04] dark:text-slate-400'
                        "
                      >
                        {{ tag.text }}
                      </span>
                    </div>
                  </template>

                  <template v-else>
                    <div class="truncate font-mono text-[11.5px] text-slate-500 dark:text-slate-400">
                      客户端 SSH 采集上报
                    </div>
                    <div class="mt-1 flex items-center gap-1">
                      <span
                        class="rounded-[4px] bg-slate-100 px-1.5 py-0.5 text-[10px] text-slate-600 whitespace-nowrap dark:bg-white/[0.05] dark:text-slate-400"
                      >
                        只读遥测快照
                      </span>
                    </div>
                  </template>
                </div>
              </td>

              <!-- 3. Transport Link & NAT -->
              <td class="px-3 py-2.5 align-middle">
                <div class="flex min-w-0 flex-col gap-0.5">
                  <span
                    class="truncate text-[12px] whitespace-nowrap"
                    :class="
                      formatTransportLabel(row).tone === 'amber'
                        ? 'font-semibold text-amber-600 dark:text-amber-400'
                        : formatTransportLabel(row).tone === 'muted'
                          ? 'font-medium text-slate-500 dark:text-slate-400'
                          : 'font-medium text-slate-900 dark:text-slate-100'
                    "
                  >
                    {{ formatTransportLabel(row).title }}
                  </span>
                  <span class="truncate font-mono text-[10.5px] text-slate-500 whitespace-nowrap dark:text-slate-400">
                    {{ formatTransportLabel(row).subtitle }}
                  </span>
                </div>
              </td>

              <!-- 4. Real-Time Load (CPU / MEM) -->
              <td class="px-3 py-2.5 align-middle">
                <div
                  v-if="row.cpuPercent !== null || row.memoryPercent !== null"
                  class="inline-flex w-[122px] max-w-full flex-col gap-1.5 font-mono text-[11px]"
                >
                  <!-- CPU Rail -->
                  <div class="flex items-center justify-between gap-1.5">
                    <span class="w-6 text-left text-[10px] text-slate-400 dark:text-slate-500">CPU</span>
                    <div class="h-[5px] flex-1 overflow-hidden rounded-full bg-[#EEF2F6] dark:bg-white/[0.08]">
                      <div
                        class="h-full rounded-full transition-all"
                        :class="
                          (row.cpuPercent ?? 0) >= 90
                            ? 'bg-rose-500'
                            : (row.cpuPercent ?? 0) >= 80
                              ? 'bg-amber-500'
                              : 'bg-slate-900 dark:bg-slate-200'
                        "
                        :style="{ width: `${Math.round(row.cpuPercent ?? 0)}%` }"
                      />
                    </div>
                    <span
                      class="w-8 text-right font-semibold"
                      :class="
                        (row.cpuPercent ?? 0) >= 90
                          ? 'text-rose-600 dark:text-rose-400'
                          : (row.cpuPercent ?? 0) >= 80
                            ? 'text-amber-600 dark:text-amber-400'
                            : 'text-slate-900 dark:text-slate-100'
                      "
                    >
                      {{ row.cpuPercent !== null ? `${Math.round(row.cpuPercent)}%` : '—' }}
                    </span>
                  </div>

                  <!-- MEM Rail -->
                  <div class="flex items-center justify-between gap-1.5">
                    <span class="w-6 text-left text-[10px] text-slate-400 dark:text-slate-500">MEM</span>
                    <div class="h-[5px] flex-1 overflow-hidden rounded-full bg-[#EEF2F6] dark:bg-white/[0.08]">
                      <div
                        class="h-full rounded-full transition-all"
                        :class="
                          (row.memoryPercent ?? 0) >= 90
                            ? 'bg-rose-500'
                            : (row.memoryPercent ?? 0) >= 80
                              ? 'bg-amber-500'
                              : 'bg-emerald-500 dark:bg-emerald-400'
                        "
                        :style="{ width: `${Math.round(row.memoryPercent ?? 0)}%` }"
                      />
                    </div>
                    <span
                      class="w-8 text-right font-semibold"
                      :class="
                        (row.memoryPercent ?? 0) >= 90
                          ? 'text-rose-600 dark:text-rose-400'
                          : (row.memoryPercent ?? 0) >= 80
                            ? 'text-amber-600 dark:text-amber-400'
                            : 'text-slate-900 dark:text-slate-100'
                      "
                    >
                      {{ row.memoryPercent !== null ? `${Math.round(row.memoryPercent)}%` : '—' }}
                    </span>
                  </div>
                </div>

                <span v-else class="font-mono text-[11px] text-slate-400 dark:text-slate-500">
                  无实时快照
                </span>
              </td>

              <!-- 5. 30s Sparkline + Throughput -->
              <td class="px-3 py-2.5 text-right align-middle">
                <div
                  v-if="row.snapshot && (row.cpuHistory.length > 0 || row.cpuPercent !== null || row.rxRate !== null)"
                  class="inline-flex items-center justify-end gap-2"
                >
                  <svg
                    v-if="buildSparklinePath(row.cpuHistory, row.cpuPercent)"
                    width="48"
                    height="20"
                    viewBox="0 0 56 22"
                    fill="none"
                    class="shrink-0"
                  >
                    <path
                      :d="buildSparklinePath(row.cpuHistory, row.cpuPercent)"
                      :class="
                        (row.cpuPercent ?? 0) >= 90
                          ? 'stroke-rose-500 dark:stroke-rose-400'
                          : (row.cpuPercent ?? 0) >= 80
                            ? 'stroke-amber-600 dark:stroke-amber-400'
                            : 'stroke-slate-900 dark:stroke-emerald-400'
                      "
                      stroke-width="1.65"
                      stroke-linecap="round"
                      stroke-linejoin="round"
                    />
                  </svg>

                  <div
                    class="flex flex-col items-end font-mono text-[10.5px] leading-[1.35] whitespace-nowrap"
                  >
                    <span class="text-slate-700 dark:text-slate-200">
                      ↓ {{ formatByteRate(row.rxRate) }}
                    </span>
                    <span class="text-slate-400 dark:text-slate-500">
                      ↑ {{ formatByteRate(row.txRate) }}
                    </span>
                  </div>
                </div>

                <span v-else class="font-mono text-[11px] text-slate-400 dark:text-slate-500">
                  —
                </span>
              </td>

              <!-- 6. Actions (Right-Aligned, whitespace-nowrap) -->
              <td class="py-2.5 pr-4 pl-2.5 text-right align-middle">
                <!-- Own Mesh Node Actions -->
                <div
                  v-if="row.node && !row.node.isSharedWithMe"
                  class="inline-flex items-center justify-end gap-1 whitespace-nowrap"
                >
                  <button
                    type="button"
                    class="inline-flex h-[27px] items-center rounded-[6px] border border-slate-900/[0.13] bg-white px-2 text-[11.5px] font-medium text-slate-900 whitespace-nowrap transition-colors hover:bg-slate-50 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-100 dark:hover:bg-white/[0.06]"
                    @click="openPolicyDialog(row.node)"
                  >
                    路由策略
                  </button>

                  <button
                    type="button"
                    class="inline-flex h-[27px] items-center gap-1 rounded-[6px] border border-slate-900/[0.09] bg-[#F8FAFC] px-1.5 text-[11.5px] font-medium text-slate-700 whitespace-nowrap transition-colors hover:bg-slate-100 hover:text-slate-900 dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-300 dark:hover:bg-white/[0.07] dark:hover:text-slate-100"
                    title="为此节点签发跨账号共享票据"
                    @click="goCreateShare(row.node)"
                  >
                    <Share2 class="h-3 w-3 text-emerald-600 dark:text-emerald-400" />
                    共享
                  </button>

                  <button
                    type="button"
                    class="inline-flex h-[27px] w-[27px] items-center justify-center rounded-[6px] border border-slate-900/[0.08] bg-[#F8FAFC] text-slate-600 transition-colors hover:bg-slate-100 hover:text-slate-900 dark:border-white/[0.08] dark:bg-[#0B0E13] dark:text-slate-400 dark:hover:bg-white/[0.07] dark:hover:text-slate-100"
                    title="重命名设备"
                    @click="openRenameDialog(row.node)"
                  >
                    <Edit3 class="h-3 w-3" />
                  </button>

                  <button
                    type="button"
                    class="inline-flex h-[27px] w-[27px] items-center justify-center rounded-[6px] border border-slate-900/[0.08] bg-[#F8FAFC] text-slate-500 transition-colors hover:border-rose-500/30 hover:bg-rose-50 hover:text-rose-600 dark:border-white/[0.08] dark:bg-[#0B0E13] dark:text-slate-400 dark:hover:border-rose-400/30 dark:hover:bg-rose-500/15 dark:hover:text-rose-400"
                    title="移除解绑设备"
                    @click="openDeleteDialog(row.node)"
                  >
                    <Trash2 class="h-3 w-3" />
                  </button>
                </div>

                <!-- Shared Mesh Node Actions -->
                <div
                  v-else-if="row.node && row.node.isSharedWithMe"
                  class="inline-flex items-center justify-end gap-1 whitespace-nowrap"
                >
                  <button
                    type="button"
                    class="inline-flex h-[27px] items-center rounded-[6px] border border-slate-900/[0.13] bg-white px-2 text-[11.5px] font-medium text-slate-900 whitespace-nowrap transition-colors hover:bg-slate-50 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-100 dark:hover:bg-white/[0.06]"
                    @click="openSharedTicketDetail(row.node)"
                  >
                    票据详情
                  </button>

                  <button
                    v-if="row.node.grantId"
                    type="button"
                    class="inline-flex h-[27px] items-center gap-1 rounded-[6px] border border-slate-900/[0.09] bg-[#F8FAFC] px-2 text-[11.5px] font-medium text-slate-600 whitespace-nowrap transition-colors hover:border-rose-500/30 hover:bg-rose-50 hover:text-rose-600 dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-300 dark:hover:border-rose-400/30 dark:hover:bg-rose-500/15 dark:hover:text-rose-400"
                    @click="openDeleteDialog(row.node)"
                  >
                    <Unplug class="h-3 w-3" />
                    退出共享
                  </button>
                </div>

                <!-- Standalone Telemetry Host Actions -->
                <div v-else class="inline-flex items-center justify-end whitespace-nowrap">
                  <button
                    type="button"
                    class="inline-flex h-[27px] items-center rounded-[6px] border border-slate-900/[0.13] bg-white px-2 text-[11.5px] font-medium text-slate-900 whitespace-nowrap transition-colors hover:bg-slate-50 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-100 dark:hover:bg-white/[0.06]"
                    @click="router.push('/alerts')"
                  >
                    告警规则
                  </button>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <!-- Crisp Table Footer -->
      <div
        class="flex flex-wrap items-center justify-between gap-2 border-t border-[#EEF1F5] bg-[#FAFBFD] px-4 py-2 text-[11.5px] tabular-nums text-slate-500 dark:border-white/[0.06] dark:bg-white/[0.015] dark:text-slate-400"
      >
        <span>
          显示 <strong class="font-semibold text-slate-800 dark:text-slate-200">{{ filteredRows.length }}</strong> / {{ unifiedRows.length }} 台受管主机
          <template v-if="tabCounts.standalone > 0">
            （含 {{ tabCounts.standalone }} 台客户端同步监控主机）
          </template>
        </span>
        <span class="font-mono text-[11px]">
          实时遥测池每 3 秒静默同步（后台标签页自动挂起节能）
        </span>
      </div>
    </section>

    <!-- Rename Node Modal -->
    <Dialog v-model:open="renameOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>重命名组网设备</DialogTitle>
          <DialogDescription>
            为节点「{{ renameTarget?.hostname || renameTarget?.name }}」设置清晰易辨识的显示名称。
          </DialogDescription>
        </DialogHeader>
        <form class="space-y-4" @submit.prevent="submitRename">
          <div class="space-y-2">
            <Label for="rename-node-input">设备显示名称</Label>
            <Input
              id="rename-node-input"
              v-model="renameInput"
              placeholder="例如: 香港边缘网关 / 办公室开发工作站"
            />
          </div>
          <DialogFooter>
            <Button type="button" variant="outline" @click="renameOpen = false">取消</Button>
            <Button type="submit" :disabled="renameSubmitting || !renameInput.trim()">
              {{ renameSubmitting ? '保存中...' : '保存名称' }}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Edit Node Self Policy & Subnet Routing Modal -->
    <Dialog v-model:open="policyOpen">
      <DialogContent class="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>配置节点访问与子网路由策略</DialogTitle>
          <DialogDescription>
            设定节点「{{ policyTarget?.name }}」对外开放的本机能力及内网 CIDR 路由白名单，保存后经 WSS 信令即时生效。
          </DialogDescription>
        </DialogHeader>

        <div class="space-y-3.5">
          <!-- Host Metrics Switch -->
          <div
            class="flex items-center justify-between gap-4 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3.5 dark:border-white/[0.08] dark:bg-[#0B0E13]"
          >
            <div class="space-y-0.5">
              <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                允许采集本机实时监控指标
              </div>
              <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
                无需开启系统 SSH 服务，即可通过加密通道采集 CPU、内存、磁盘、温度与网卡吞吐。
              </p>
            </div>
            <Switch v-model="policyAllowMetrics" />
          </div>

          <!-- Host PTY Switch -->
          <div
            class="space-y-2.5 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3.5 dark:border-white/[0.08] dark:bg-[#0B0E13]"
          >
            <div class="flex items-center justify-between gap-4">
              <div class="space-y-0.5">
                <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                  允许打开本机交互式 PTY 终端
                </div>
                <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
                  允许同账号受信设备（或显式勾选了终端权限的共享票据）打开本机原生交互式 Shell。
                </p>
              </div>
              <Switch v-model="policyAllowPTY" />
            </div>

            <div
              v-if="policyAllowPTY"
              class="flex items-start gap-2 rounded-[7px] border border-amber-500/25 bg-amber-50/80 px-3 py-2 text-[11.5px] text-amber-800 dark:border-amber-400/25 dark:bg-amber-500/12 dark:text-amber-300"
            >
              <AlertTriangle class="mt-0.5 h-3.5 w-3.5 shrink-0" />
              <span>
                安全提示：开启本机交互终端将允许授权客户端直接执行当前运行身份下的系统命令，请谨慎评估最小权限需求。
              </span>
            </div>
          </div>

          <!-- Act As Connector Switch -->
          <div
            class="flex items-center justify-between gap-4 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3.5 dark:border-white/[0.08] dark:bg-[#0B0E13]"
          >
            <div class="space-y-0.5">
              <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                启用内网子网路由连接器
              </div>
              <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
                将此节点作为零信任内网跳板网关，安全代理访问其所在局域网内的其他主机与端口。
              </p>
            </div>
            <Switch
              :model-value="policyActAsConnector"
              @update:model-value="
                (v) => {
                  policyActAsConnector = v
                  if (v && policySubnetMode === 'none') {
                    policySubnetMode = 'lan_auto'
                  }
                }
              "
            />
          </div>

          <!-- Subnet Policy Mode & Rules -->
          <div v-if="policyActAsConnector" class="pt-0.5">
            <SubnetRulesEditor
              :mode="policySubnetMode"
              :rules="policySubnetRules"
              :lan-subnets="policyTarget?.lanSubnets ?? []"
              context="node"
              @update:mode="handlePolicyModeChange"
              @update:rules="(r) => (policySubnetRules = r)"
            />
          </div>
        </div>

        <DialogFooter>
          <Button type="button" variant="outline" @click="policyOpen = false">取消</Button>
          <Button type="button" :disabled="policySubmitting" @click="submitPolicy">
            {{ policySubmitting ? '正在同步策略...' : '保存并实时下发' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>

    <!-- Shared Node Ticket Details Modal -->
    <Dialog v-model:open="ticketDetailOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>跨账号共享授权票据详情</DialogTitle>
          <DialogDescription>
            此节点由外部协作账号通过服务端 Ed25519 签名票据向您授予访问权限。
          </DialogDescription>
        </DialogHeader>

        <div v-if="ticketDetailTarget" class="space-y-3 text-[12.5px] tabular-nums">
          <div
            class="space-y-2 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3.5 dark:border-white/[0.08] dark:bg-[#0B0E13]"
          >
            <div class="flex items-center justify-between">
              <span class="text-slate-500 dark:text-slate-400">节点名称</span>
              <strong class="text-slate-900 dark:text-slate-100">{{ ticketDetailTarget.name }}</strong>
            </div>
            <div class="flex items-center justify-between">
              <span class="text-slate-500 dark:text-slate-400">设备归属账号</span>
              <span class="font-mono font-semibold text-indigo-600 dark:text-indigo-300">
                @{{ ticketDetailTarget.ownerUsername }}
              </span>
            </div>
            <div class="flex items-center justify-between">
              <span class="text-slate-500 dark:text-slate-400">加密票据校验</span>
              <span class="inline-flex items-center gap-1 font-mono text-[11.5px] text-emerald-600 dark:text-emerald-400">
                <ShieldCheck class="h-3.5 w-3.5" />
                Ed25519 有效签发
              </span>
            </div>
            <div class="flex items-center justify-between">
              <span class="text-slate-500 dark:text-slate-400">最近信令心跳</span>
              <span class="font-mono text-[11.5px] text-slate-700 dark:text-slate-300">
                {{ formatDateTime(ticketDetailTarget.lastSeenAt) }}
              </span>
            </div>
          </div>

          <div
            class="space-y-2 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3.5 dark:border-white/[0.08] dark:bg-[#0B0E13]"
          >
            <div class="text-[11.5px] font-semibold text-slate-600 dark:text-slate-300">
              当前票据获授权限边界
            </div>
            <div class="flex flex-wrap gap-1.5">
              <span
                class="rounded px-2 py-0.5 text-[11px] font-medium"
                :class="
                  ticketDetailTarget.allowHostMetrics
                    ? 'bg-emerald-50 text-emerald-700 dark:bg-emerald-500/15 dark:text-emerald-300'
                    : 'bg-slate-100 text-slate-400 dark:bg-white/[0.05] dark:text-slate-500'
                "
              >
                实时监控: {{ ticketDetailTarget.allowHostMetrics ? '已授权' : '未授权' }}
              </span>
              <span
                class="rounded px-2 py-0.5 text-[11px] font-medium"
                :class="
                  ticketDetailTarget.allowHostPTY
                    ? 'bg-amber-50 text-amber-700 dark:bg-amber-500/15 dark:text-amber-300'
                    : 'bg-slate-100 text-slate-400 dark:bg-white/[0.05] dark:text-slate-500'
                "
              >
                PTY 终端: {{ ticketDetailTarget.allowHostPTY ? '已授权' : '未授权' }}
              </span>
              <span
                class="rounded bg-slate-200/70 px-2 py-0.5 text-[11px] font-medium text-slate-700 dark:bg-white/[0.08] dark:text-slate-300"
              >
                子网路由: {{ formatSubnetPolicyLabel(ticketDetailTarget.subnetPolicy, true).label }}
              </span>
            </div>
            <div
              v-if="
                ticketDetailTarget.subnetPolicy?.mode === 'custom_list' &&
                (ticketDetailTarget.subnetPolicy.allowedRules?.length ?? 0) > 0
              "
              class="pt-1 font-mono text-[11px] text-slate-600 dark:text-slate-400"
            >
              白名单: {{ (ticketDetailTarget.subnetPolicy.allowedRules ?? []).join(', ') }}
            </div>
          </div>
        </div>

        <DialogFooter>
          <Button
            v-if="ticketDetailTarget?.grantId"
            type="button"
            variant="destructive"
            @click="ticketDetailTarget && openDeleteDialog(ticketDetailTarget)"
          >
            退出此共享
          </Button>
          <Button type="button" variant="outline" @click="ticketDetailOpen = false">关闭</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>

    <!-- Delete / Leave Confirmation Modal -->
    <Dialog v-model:open="deleteOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>
            {{ deleteTarget?.isSharedWithMe ? '确认退出共享设备' : '确认解绑移除设备' }}
          </DialogTitle>
          <DialogDescription>
            <template v-if="deleteTarget?.isSharedWithMe">
              退出后您将立即失去对 @{{ deleteTarget.ownerUsername }} 共享节点「{{ deleteTarget.name }}」的访问授权。
            </template>
            <template v-else>
              移除后节点「{{ deleteTarget?.name }}」的组网身份与关联授权会话将被立即吊销，此操作不可撤销。
            </template>
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" @click="deleteOpen = false">取消</Button>
          <Button
            type="button"
            variant="destructive"
            :disabled="deleteSubmitting"
            @click="confirmDeleteOrLeave"
          >
            {{ deleteSubmitting ? '处理中...' : deleteTarget?.isSharedWithMe ? '确认退出' : '确认移除' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>

    <!-- Quick Redeem Share Code Modal -->
    <Dialog v-model:open="redeemDialogOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>兑换跨号共享码</DialogTitle>
          <DialogDescription>
            输入协作方签发的 <code class="font-mono">SM-XXXX-XXXX</code> 共享码，或直接粘贴完整的
            <code class="font-mono">sshmon://share/...</code> 邀请链接接入节点。
          </DialogDescription>
        </DialogHeader>

        <form class="space-y-3.5" @submit.prevent="submitQuickRedeem">
          <div class="space-y-1.5">
            <Label for="quick-redeem-input">共享码或邀请链接</Label>
            <Input
              id="quick-redeem-input"
              v-model="redeemRawInput"
              placeholder="SM-8K2P-9X4A 或 sshmon://share/..."
              class="font-mono"
            />
            <p
              v-if="isRedeemLinkInput && parsedRedeemCode"
              class="flex items-center gap-1.5 text-[11.5px] text-emerald-600 dark:text-emerald-400"
            >
              <Sparkles class="h-3.5 w-3.5" />
              已从链接自动提取共享码：<strong class="font-mono">{{ parsedRedeemCode }}</strong>
            </p>
          </div>

          <DialogFooter class="flex items-center justify-between sm:justify-between">
            <button
              type="button"
              class="text-[12px] text-slate-500 hover:text-slate-900 dark:text-slate-400 dark:hover:text-slate-200"
              @click="
                () => {
                  redeemDialogOpen = false
                  router.push('/shares')
                }
              "
            >
              前往共享票据管理 →
            </button>
            <div class="flex items-center gap-2">
              <Button type="button" variant="outline" @click="redeemDialogOpen = false">取消</Button>
              <Button type="submit" :disabled="redeeming || !parsedRedeemCode">
                {{ redeeming ? '兑换中...' : '立即兑换接入' }}
              </Button>
            </div>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Quick Issue Watch Token Modal -->
    <Dialog v-model:open="watchDialogOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>Apple Watch 独立只读快照令牌</DialogTitle>
          <DialogDescription>
            此令牌仅授予拉取内存遥测快照（<code class="font-mono">/v1/snapshots</code>）的只读权限，不包含任何终端或内网转发权限。
          </DialogDescription>
        </DialogHeader>

        <div class="space-y-3">
          <div
            v-if="watchTokenCreating"
            class="rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] px-4 py-6 text-center text-[12.5px] text-slate-500 dark:border-white/[0.08] dark:bg-[#0B0E13] dark:text-slate-400"
          >
            正在签发 SHA-256 托管只读令牌...
          </div>

          <div
            v-else-if="issuedWatchToken"
            class="space-y-2.5 rounded-[9px] border border-emerald-600/25 bg-emerald-50/50 p-3.5 dark:border-emerald-400/25 dark:bg-emerald-500/10"
          >
            <div class="flex items-center justify-between text-[11.5px] text-slate-600 dark:text-slate-300">
              <span>新签发令牌（仅本次明文展示）</span>
              <span class="font-mono text-[11px] tabular-nums">
                {{ formatDateTime(issuedWatchToken.createdAt) }}
              </span>
            </div>
            <div class="flex items-center gap-2">
              <Input
                :model-value="issuedWatchToken.token"
                readonly
                class="font-mono text-[12px] font-semibold text-emerald-700 dark:text-emerald-300"
              />
              <Button
                type="button"
                variant="secondary"
                class="shrink-0 whitespace-nowrap"
                @click="copyText(issuedWatchToken.token, 'watch-modal-token', 'Watch 令牌')"
              >
                <Copy class="h-3.5 w-3.5" />
                复制
              </Button>
            </div>
          </div>
        </div>

        <DialogFooter class="flex items-center justify-between sm:justify-between">
          <button
            type="button"
            class="text-[12px] text-slate-500 hover:text-slate-900 dark:text-slate-400 dark:hover:text-slate-200"
            @click="
              () => {
                watchDialogOpen = false
                router.push('/alerts')
              }
            "
          >
            前往告警与令牌中心 →
          </button>
          <div class="flex items-center gap-2">
            <Button
              type="button"
              variant="outline"
              :disabled="watchTokenCreating"
              @click="rotateWatchToken"
            >
              轮换新令牌
            </Button>
            <Button type="button" @click="watchDialogOpen = false">完成</Button>
          </div>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
