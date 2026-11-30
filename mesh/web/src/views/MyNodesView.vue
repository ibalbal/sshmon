<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import {
  Activity,
  ArrowRight,
  Check,
  Copy,
  Edit3,
  KeyRound,
  Laptop,
  MoreHorizontal,
  Plus,
  RefreshCw,
  Search,
  Share2,
  ShieldCheck,
  SlidersHorizontal,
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
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from '@/components/ui/card'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import { Separator } from '@/components/ui/separator'
import {
  Sheet,
  SheetContent,
  SheetDescription,
  SheetFooter,
  SheetHeader,
  SheetTitle,
} from '@/components/ui/sheet'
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
import SubnetRulesEditor from '@/components/SubnetRulesEditor.vue'
import QrCodeCard from '@/components/QrCodeCard.vue'

interface UnifiedHostRow {
  rowKey: string
  kind: 'mesh' | 'standalone'
  node: NodeInfo | null
  snapshot: HostSnapshot | null
  online: boolean
  isShared: boolean
  isGateway: boolean
  isHighLoad: boolean
  isHighLoadOrRelay: boolean
  cpuPercent: number | null
  memoryPercent: number | null
  diskPercent: number | null
  temperatureCelsius: number | null
  rxRate: number | null
  txRate: number | null
  cpuHistory: SnapshotPoint[]
  memoryHistory: SnapshotPoint[]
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
const lastSyncedAt = ref<Date | null>(null)

const searchQuery = ref('')
const scopeFilter = ref<ScopeTab>('all')

// Right Slide-Over Inspector Sheet State
const inspectorOpen = ref(false)
const inspectorRowKey = ref<string | null>(null)

// Node Self Policy Draft State (Own Nodes inside Inspector Sheet)
const policyAllowMetrics = ref(true)
const policyAllowPTY = ref(false)
const policyAllowHostSSH = ref(false)
const policyActAsConnector = ref(false)
const policySubnetMode = ref<SubnetMode>('none')
const policySubnetRules = ref<string[]>([])
const policySubmitting = ref(false)

// Rename Dialog State
const renameOpen = ref(false)
const renameTarget = ref<NodeInfo | null>(null)
const renameInput = ref('')
const renameSubmitting = ref(false)

// Delete / Leave AlertDialog State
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
      api.alerts.listEvents(12),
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

    if (nodesRes.status === 'fulfilled' || snapRes.status === 'fulfilled') {
      lastSyncedAt.value = new Date()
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
    const disk = validMetric(snap?.diskPercent)
    const temp =
      typeof snap?.temperatureCelsius === 'number' &&
      Number.isFinite(snap.temperatureCelsius) &&
      snap.temperatureCelsius > 0
        ? snap.temperatureCelsius
        : null

    const isRelay = node.online && node.natType === 'hard_symmetric'
    const isHighLoad = (cpu !== null && cpu >= 85) || (mem !== null && mem >= 85)

    rows.push({
      rowKey: `mesh:${node.id}`,
      kind: 'mesh',
      node,
      snapshot: snap,
      online: node.online,
      isShared: Boolean(node.isSharedWithMe),
      isGateway: isNodeSubnetGateway(node),
      isHighLoad,
      isHighLoadOrRelay: isHighLoad || isRelay,
      cpuPercent: cpu,
      memoryPercent: mem,
      diskPercent: disk,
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
      memoryHistory: snap?.memoryHistory ?? [],
    })
  }

  for (const host of catalog.value.hosts ?? []) {
    const key = host.hostID?.trim().toLowerCase()
    if (!key || matchedHostIds.has(key)) continue

    const cpu = validMetric(host.cpuPercent)
    const mem = validMetric(host.memoryPercent)
    const disk = validMetric(host.diskPercent)
    const temp =
      typeof host.temperatureCelsius === 'number' &&
      Number.isFinite(host.temperatureCelsius) &&
      host.temperatureCelsius > 0
        ? host.temperatureCelsius
        : null
    const online = host.status === 'connected' || host.status === 'connecting'
    const isHighLoad = (cpu !== null && cpu >= 85) || (mem !== null && mem >= 85)

    rows.push({
      rowKey: `host:${host.hostID}`,
      kind: 'standalone',
      node: null,
      snapshot: host,
      online,
      isShared: false,
      isGateway: false,
      isHighLoad,
      isHighLoadOrRelay: isHighLoad,
      cpuPercent: cpu,
      memoryPercent: mem,
      diskPercent: disk,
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
      memoryHistory: host.memoryHistory ?? [],
    })
  }

  return rows
})

const inspectorRow = computed<UnifiedHostRow | null>(
  () => unifiedRows.value.find((r) => r.rowKey === inspectorRowKey.value) ?? null,
)

// Tab counts & definitions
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
    { key: 'all', label: '全部', count: tabCounts.value.all },
    { key: 'owned', label: '自有', count: tabCounts.value.owned },
    { key: 'shared', label: '共享', count: tabCounts.value.shared },
    { key: 'gateway', label: '子网网关', count: tabCounts.value.gateway },
    { key: 'attention', label: '高负载/中继', count: tabCounts.value.attention },
  ]
  if (tabCounts.value.standalone > 0) {
    base.push({ key: 'standalone', label: '同步主机', count: tabCounts.value.standalone })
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
      snap && (snap.name.toLowerCase().includes(q) || snap.hostID.toLowerCase().includes(q)),
    )
  })
})

// Tier 2 SectionCards KPI Aggregations
const totalCount = computed(() => unifiedRows.value.length)
const onlineCount = computed(() => unifiedRows.value.filter((r) => r.online).length)

const clusterLoadStats = computed(() => {
  let cpuSum = 0
  let cpuCnt = 0
  let memSum = 0
  let memCnt = 0
  let totalRx = 0
  let totalTx = 0

  for (const r of unifiedRows.value) {
    if (r.cpuPercent !== null) {
      cpuSum += r.cpuPercent
      cpuCnt++
    }
    if (r.memoryPercent !== null) {
      memSum += r.memoryPercent
      memCnt++
    }
    if (r.rxRate !== null && r.rxRate > 0) totalRx += r.rxRate
    if (r.txRate !== null && r.txRate > 0) totalTx += r.txRate
  }

  return {
    avgCpu: cpuCnt > 0 ? Math.round(cpuSum / cpuCnt) : 0,
    avgMem: memCnt > 0 ? Math.round(memSum / memCnt) : 0,
    totalRx,
    totalTx,
  }
})

const avgCpu = computed(() => clusterLoadStats.value.avgCpu)
const avgMem = computed(() => clusterLoadStats.value.avgMem)

const natKpi = computed(() => {
  let onlineTotal = 0
  let directOnline = 0
  let relay = 0
  const cidrSet = new Set<string>()

  for (const n of nodes.value) {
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

    if (!n.online) continue
    onlineTotal++
    if (
      n.natType === 'public_or_ipv6' ||
      n.natType === 'easy_cone' ||
      n.natType === 'sequential_symmetric'
    ) {
      directOnline++
    } else {
      relay++
    }
  }

  const ratio =
    onlineTotal > 0
      ? Math.round((directOnline / onlineTotal) * 100)
      : nodes.value.length > 0
        ? Math.round(
            (nodes.value.filter((n) =>
              ['public_or_ipv6', 'easy_cone', 'sequential_symmetric'].includes(n.natType),
            ).length /
              nodes.value.length) *
              100,
          )
        : 100

  return {
    directRatio: ratio,
    cidrCount: cidrSet.size,
    relayCount: relay,
  }
})

const directRatio = computed(() => natKpi.value.directRatio)
const cidrCount = computed(() => natKpi.value.cidrCount)
const relayCount = computed(() => natKpi.value.relayCount)

const recentTriggeredCount = computed(
  () => alertEvents.value.filter((ev) => ev.kind !== 'recovered').length,
)

const KPI_RING_RADIUS = 17
const KPI_RING_CIRCUMFERENCE = Number((2 * Math.PI * KPI_RING_RADIUS).toFixed(2))

function calcRingOffset(percent: number): number {
  const clamped = Math.max(0, Math.min(100, percent))
  return Number((KPI_RING_CIRCUMFERENCE * (1 - clamped / 100)).toFixed(2))
}

const onlineRatio = computed(() =>
  totalCount.value > 0 ? Math.round((onlineCount.value / totalCount.value) * 100) : 0,
)

const clusterPeakLoad = computed(() => Math.max(avgCpu.value, avgMem.value))

const lastSyncedTimeText = computed(() => {
  if (!lastSyncedAt.value) return '等待首次遥测快照...'
  const d = lastSyncedAt.value
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`
})

function getMetricBarClass(val: number | null): string {
  if (val === null) return 'bg-muted-foreground/25'
  if (val >= 85) return 'bg-rose-500 dark:bg-rose-400'
  if (val >= 70) return 'bg-amber-500 dark:bg-amber-400'
  return 'bg-emerald-500 dark:bg-emerald-400'
}

function getMetricValueClass(val: number | null): string {
  if (val === null) return 'text-muted-foreground'
  if (val >= 85) return 'font-semibold text-rose-600 dark:text-rose-400'
  if (val >= 70) return 'font-semibold text-amber-600 dark:text-amber-400'
  return 'font-medium text-foreground'
}

// Smooth 30s SVG Area Curve Builder for Right Slide-Over Sheet
function buildSmoothCurve(
  values: number[],
  width = 400,
  height = 108,
  padTop = 10,
  padBottom = 10,
): { linePath: string; areaPath: string; lastX: number; lastY: number } {
  const pts = (values.length >= 2 ? values : [values[0] ?? 0, values[0] ?? 0]).map((v, idx, arr) => {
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
    lastX: Math.min(width - 3, last.x),
    lastY: last.y,
  }
}

const inspectorCurves = computed(() => {
  const row = inspectorRow.value
  const extract = (pts: SnapshotPoint[], fallback: number | null) => {
    const nums = (pts ?? [])
      .map((p) => p.value)
      .filter((v): v is number => typeof v === 'number' && Number.isFinite(v))
    if (nums.length >= 2) return nums.slice(-30)
    const val = fallback ?? 0
    return [val, val, val, val, val, val]
  }

  const cpuVals = extract(row?.cpuHistory ?? [], row?.cpuPercent ?? null)
  const memVals = extract(row?.memoryHistory ?? [], row?.memoryPercent ?? null)

  return {
    cpu: buildSmoothCurve(cpuVals),
    mem: buildSmoothCurve(memVals),
  }
})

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

function getRowStatusDotClass(row: UnifiedHostRow): string {
  if (!row.online) return 'bg-muted-foreground/35'
  if (row.isHighLoad) return 'bg-amber-500'
  return 'bg-emerald-500'
}

function getNodeRouteDisplay(node: NodeInfo): {
  primaryBadge: string | null
  extraRules: string[]
  pty: boolean
} {
  const active = node.isSharedWithMe ? true : node.actAsConnector
  const mode = active ? (node.subnetPolicy?.mode ?? 'none') : 'none'

  let primaryBadge: string | null = null
  let extraRules: string[] = []

  if (mode === 'custom_list') {
    const rules = (node.subnetPolicy?.allowedRules ?? []).filter(Boolean)
    primaryBadge = rules[0] ?? '白名单路由'
    extraRules = rules.slice(1)
  } else if (mode === 'lan_auto') {
    const lans = (node.lanSubnets ?? []).filter(Boolean)
    primaryBadge = lans[0] ?? 'LAN 自动路由'
    extraRules = lans.slice(1)
  }

  return {
    primaryBadge,
    extraRules,
    pty: Boolean(node.allowHostPTY),
  }
}

function formatTransportCell(row: UnifiedHostRow): {
  label: string
  isRelay: boolean
  offline: boolean
  heartbeat: string
} {
  if (row.kind === 'standalone') {
    const ts = row.snapshot?.sampledAt
      ? formatRelativeTime(new Date(row.snapshot.sampledAt).toISOString())
      : '实时'
    if (!row.online) {
      return { label: '已离线', isRelay: false, offline: true, heartbeat: `采样 · ${ts}` }
    }
    return { label: '云端遥测通道', isRelay: false, offline: false, heartbeat: `同步 · ${ts}` }
  }

  const node = row.node!
  const rel = formatRelativeTime(node.lastSeenAt)
  if (!node.online) {
    return { label: '已离线', isRelay: false, offline: true, heartbeat: rel }
  }

  switch (node.natType) {
    case 'public_or_ipv6':
      return { label: '公网 IPv6 直连', isRelay: false, offline: false, heartbeat: rel }
    case 'easy_cone':
      return { label: 'Easy NAT 直连', isRelay: false, offline: false, heartbeat: rel }
    case 'sequential_symmetric':
      return { label: '步长预测打洞', isRelay: false, offline: false, heartbeat: rel }
    case 'hard_symmetric':
      return { label: '加密中继', isRelay: true, offline: false, heartbeat: rel }
    default:
      return { label: 'STUN 协商中', isRelay: false, offline: false, heartbeat: rel }
  }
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

// Inspector Drawer & Action Workflows
function openInspector(row: UnifiedHostRow) {
  inspectorRowKey.value = row.rowKey
  if (row.node && !row.node.isSharedWithMe) {
    policyAllowMetrics.value = row.node.allowHostMetrics
    policyAllowPTY.value = row.node.allowHostPTY
    policyAllowHostSSH.value = Boolean(row.node.allowHostSSH)
    policyActAsConnector.value = row.node.actAsConnector
    policySubnetMode.value = row.node.subnetPolicy?.mode || 'none'
    policySubnetRules.value = [...(row.node.subnetPolicy?.allowedRules ?? [])]
  }
  inspectorOpen.value = true
}

function handlePolicyModeChange(mode: SubnetMode) {
  policySubnetMode.value = mode
  if (mode !== 'none' && !policyActAsConnector.value) {
    policyActAsConnector.value = true
  }
}

async function submitPolicy() {
  const target = inspectorRow.value?.node
  if (!target || target.isSharedWithMe) return

  if (
    policyActAsConnector.value &&
    policySubnetMode.value === 'custom_list' &&
    policySubnetRules.value.length === 0
  ) {
    toast({
      title: '请添加至少一条子网白名单规则',
      description: '选择 CIDR 白名单模式时，请填写允许转发的 CIDR 网段或 IP(:端口)',
      variant: 'destructive',
    })
    return
  }

  policySubmitting.value = true
  try {
    const effectiveMode: SubnetMode = policyActAsConnector.value ? policySubnetMode.value : 'none'
    const updated = await api.nodes.updatePolicy(target.id, {
      allowHostMetrics: policyAllowMetrics.value,
      allowHostPTY: policyAllowPTY.value,
      allowHostSSH: policyAllowHostSSH.value,
      hostSSHPort: target.hostSSHPort,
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
    inspectorOpen.value = false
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

function openRenameDialog(node: NodeInfo) {
  renameTarget.value = node
  renameInput.value = node.name
  renameOpen.value = true
}

async function toggleNodeApproval(node: NodeInfo, approved: boolean) {
  try {
    const updated = await api.nodes.approve(node.id, approved)
    nodes.value = nodes.value.map((n) => (n.id === updated.id ? updated : n))
    toast({
      title: approved ? `已批准「${updated.name}」接入组网` : `已将「${updated.name}」移入隔离态`,
      description: approved ? '对端密钥已分发至已授权节点目录' : '已立即切断该节点的中继与打洞互通权限',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '变更设备审批状态失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  }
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
    if (inspectorRowKey.value === `mesh:${target.id}`) {
      inspectorOpen.value = false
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
    void router.push({ path: '/shares', query: { createForNode: node.id } })
  } else {
    void router.push({ path: '/shares', query: { create: '1' } })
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
  <TooltipProvider :delay-duration="200">
    <div class="space-y-6">
      <!-- Tier 1: Clean Page Header -->
      <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div class="space-y-1">
          <h1 class="text-2xl font-semibold tracking-tight text-foreground">
            组网与云监控
          </h1>
          <p class="text-sm text-muted-foreground">
            统一编排零信任 Ed25519 组网节点、内网子网路由宣告与 3 秒实时遥测快照池。
          </p>
        </div>

        <div class="flex items-center gap-2">
          <Button variant="outline" size="sm" @click="redeemDialogOpen = true">
            兑换共享码
          </Button>
          <Button size="sm" @click="goCreateShare()">
            <Plus class="size-4" />
            签发共享票据
          </Button>
        </div>
      </div>

      <!-- Error Banner -->
      <Alert v-if="errorMsg" variant="destructive">
        <AlertTitle>节点数据同步失败</AlertTitle>
        <AlertDescription class="flex items-center justify-between gap-4">
          <span>{{ errorMsg }}</span>
          <Button variant="outline" size="xs" @click="fetchWorkspaceData(false)">
            重试
          </Button>
        </AlertDescription>
      </Alert>

      <!-- Tier 2: Uniform 4-Column SectionCards KPI Row -->
      <div class="grid grid-cols-1 gap-4 sm:grid-cols-2 xl:grid-cols-4">
        <Card class="relative justify-between gap-2 overflow-hidden py-4">
          <div
            class="pointer-events-none absolute inset-x-0 top-0 h-0.5 bg-gradient-to-r from-emerald-500/85 via-emerald-400/45 to-transparent"
          />
          <CardHeader class="gap-1 px-5 pb-0">
            <CardDescription class="text-xs font-medium text-muted-foreground">
              在线受管主机
            </CardDescription>
            <CardTitle class="text-2xl font-semibold tracking-tight tabular-nums">
              {{ onlineCount }} / {{ totalCount }}
            </CardTitle>
            <CardAction>
              <svg
                width="44"
                height="44"
                viewBox="0 0 44 44"
                class="shrink-0"
                aria-hidden="true"
              >
                <circle
                  cx="22"
                  cy="22"
                  :r="KPI_RING_RADIUS"
                  fill="none"
                  class="stroke-muted"
                  stroke-width="3.5"
                />
                <circle
                  cx="22"
                  cy="22"
                  :r="KPI_RING_RADIUS"
                  fill="none"
                  :class="
                    onlineCount > 0
                      ? 'stroke-emerald-500 dark:stroke-emerald-400'
                      : 'stroke-muted-foreground/30'
                  "
                  stroke-width="3.5"
                  stroke-linecap="round"
                  :stroke-dasharray="KPI_RING_CIRCUMFERENCE"
                  :stroke-dashoffset="calcRingOffset(onlineRatio)"
                  transform="rotate(-90 22 22)"
                  class="transition-[stroke-dashoffset] duration-500 ease-out"
                />
                <text
                  x="22"
                  y="22"
                  text-anchor="middle"
                  dominant-baseline="central"
                  class="fill-foreground font-mono text-[10px] font-semibold tabular-nums"
                >
                  {{ onlineRatio }}%
                </text>
              </svg>
            </CardAction>
          </CardHeader>
          <CardFooter class="px-5 pt-1 text-xs tabular-nums text-muted-foreground">
            自有 {{ tabCounts.owned }} 台 · 共享接入 {{ tabCounts.shared }} 台
            <template v-if="tabCounts.standalone > 0">
              · 同步 {{ tabCounts.standalone }} 台
            </template>
          </CardFooter>
        </Card>

        <Card class="relative justify-between gap-2 overflow-hidden py-4">
          <div
            :class="[
              'pointer-events-none absolute inset-x-0 top-0 h-0.5 bg-gradient-to-r to-transparent',
              clusterPeakLoad >= 85
                ? 'from-rose-500/85 via-rose-400/45'
                : clusterPeakLoad >= 70
                  ? 'from-amber-500/85 via-amber-400/45'
                  : 'from-sky-500/80 via-cyan-400/40',
            ]"
          />
          <CardHeader class="gap-1 px-5 pb-0">
            <CardDescription class="text-xs font-medium text-muted-foreground">
              集群平均负载
            </CardDescription>
            <CardTitle class="text-2xl font-semibold tracking-tight tabular-nums">
              {{ avgCpu }}%
            </CardTitle>
            <CardAction>
              <div class="flex flex-col items-end gap-1.5 pt-1">
                <div class="flex items-center gap-1.5 font-mono text-[10px] tabular-nums text-muted-foreground">
                  <span>CPU</span>
                  <div class="bg-muted h-1.5 w-10 overflow-hidden rounded-full">
                    <div
                      class="h-full rounded-full transition-[width,background-color] duration-300"
                      :class="getMetricBarClass(avgCpu)"
                      :style="{ width: `${Math.max(avgCpu > 0 ? 6 : 0, avgCpu)}%` }"
                    />
                  </div>
                </div>
                <div class="flex items-center gap-1.5 font-mono text-[10px] tabular-nums text-muted-foreground">
                  <span>MEM</span>
                  <div class="bg-muted h-1.5 w-10 overflow-hidden rounded-full">
                    <div
                      class="h-full rounded-full transition-[width,background-color] duration-300"
                      :class="getMetricBarClass(avgMem)"
                      :style="{ width: `${Math.max(avgMem > 0 ? 6 : 0, avgMem)}%` }"
                    />
                  </div>
                </div>
              </div>
            </CardAction>
          </CardHeader>
          <CardFooter class="px-5 pt-1 text-xs tabular-nums text-muted-foreground">
            均值内存 {{ avgMem }}% · 实时总吞吐 ↓{{ formatByteRate(clusterLoadStats.totalRx) }}
          </CardFooter>
        </Card>

        <Card class="relative justify-between gap-2 overflow-hidden py-4">
          <div
            :class="[
              'pointer-events-none absolute inset-x-0 top-0 h-0.5 bg-gradient-to-r to-transparent',
              directRatio >= 75
                ? 'from-emerald-500/85 via-teal-400/45'
                : 'from-amber-500/85 via-amber-400/45',
            ]"
          />
          <CardHeader class="gap-1 px-5 pb-0">
            <CardDescription class="text-xs font-medium text-muted-foreground">
              P2P 免中继直连率
            </CardDescription>
            <CardTitle class="text-2xl font-semibold tracking-tight tabular-nums">
              {{ directRatio }}%
            </CardTitle>
            <CardAction>
              <svg
                width="44"
                height="44"
                viewBox="0 0 44 44"
                class="shrink-0"
                aria-hidden="true"
              >
                <circle
                  cx="22"
                  cy="22"
                  :r="KPI_RING_RADIUS"
                  fill="none"
                  class="stroke-muted"
                  stroke-width="3.5"
                />
                <circle
                  cx="22"
                  cy="22"
                  :r="KPI_RING_RADIUS"
                  fill="none"
                  :class="
                    directRatio >= 75
                      ? 'stroke-emerald-500 dark:stroke-emerald-400'
                      : directRatio >= 40
                        ? 'stroke-amber-500 dark:stroke-amber-400'
                        : 'stroke-rose-500 dark:stroke-rose-400'
                  "
                  stroke-width="3.5"
                  stroke-linecap="round"
                  :stroke-dasharray="KPI_RING_CIRCUMFERENCE"
                  :stroke-dashoffset="calcRingOffset(directRatio)"
                  transform="rotate(-90 22 22)"
                  class="transition-[stroke-dashoffset] duration-500 ease-out"
                />
                <text
                  x="22"
                  y="22"
                  text-anchor="middle"
                  dominant-baseline="central"
                  class="fill-foreground font-mono text-[10px] font-semibold tabular-nums"
                >
                  P2P
                </text>
              </svg>
            </CardAction>
          </CardHeader>
          <CardFooter class="px-5 pt-1 text-xs tabular-nums text-muted-foreground">
            已宣告 {{ cidrCount }} 条子网路由 · {{ relayCount }} 台中继
          </CardFooter>
        </Card>

        <Card class="relative justify-between gap-2 overflow-hidden py-4">
          <div
            :class="[
              'pointer-events-none absolute inset-x-0 top-0 h-0.5 bg-gradient-to-r to-transparent',
              recentTriggeredCount === 0
                ? 'from-emerald-500/80 via-emerald-400/40'
                : 'from-amber-500/85 via-rose-500/45',
            ]"
          />
          <CardHeader class="gap-1 px-5 pb-0">
            <CardDescription class="text-xs font-medium text-muted-foreground">
              7×24 云端告警守护
            </CardDescription>
            <CardTitle class="text-2xl font-semibold tracking-tight tabular-nums">
              {{ recentTriggeredCount === 0 ? '全部正常' : `${recentTriggeredCount} 条告警` }}
            </CardTitle>
            <CardAction>
              <Tooltip>
                <TooltipTrigger as-child>
                  <Button
                    variant="ghost"
                    size="icon-sm"
                    class="size-7 text-muted-foreground hover:text-foreground"
                    @click="handleQuickIssueWatchToken"
                  >
                    <Watch class="size-3.5" />
                    <span class="sr-only">签发 Watch 令牌</span>
                  </Button>
                </TooltipTrigger>
                <TooltipContent>签发只读 Watch 快照令牌</TooltipContent>
              </Tooltip>
            </CardAction>
          </CardHeader>
          <CardFooter class="px-5 pt-1">
            <Button
              type="button"
              variant="link"
              size="xs"
              class="h-auto p-0 text-xs font-medium text-muted-foreground hover:text-foreground"
              @click="router.push('/alerts')"
            >
              <span>配置阈值与 Watch 令牌</span>
              <ArrowRight class="size-3" />
            </Button>
          </CardFooter>
        </Card>
      </div>

      <!-- Tier 3: Primary Focal Point — Spacious 5-Column Data Table Card -->
      <Card class="gap-0 overflow-hidden py-0">
        <!-- Integrated Toolbar -->
        <div
          class="flex flex-col gap-3 border-b px-4 py-3 lg:flex-row lg:items-center lg:justify-between"
        >
          <Tabs
            :model-value="scopeFilter"
            class="w-full lg:w-auto"
            @update:model-value="(v) => (scopeFilter = String(v) as ScopeTab)"
          >
            <TabsList class="flex h-auto min-h-8 w-full flex-wrap justify-start sm:w-fit">
              <TabsTrigger
                v-for="tab in segmentedTabs"
                :key="tab.key"
                :value="tab.key"
                class="h-7 px-2.5 text-xs"
              >
                <span>{{ tab.label }}</span>
                <span class="ml-1 font-mono text-[11px] tabular-nums text-muted-foreground">
                  {{ tab.count }}
                </span>
              </TabsTrigger>
            </TabsList>
          </Tabs>

          <div class="flex items-center gap-2">
            <Tooltip>
              <TooltipTrigger as-child>
                <div
                  class="bg-muted/35 text-muted-foreground hidden h-8 items-center gap-2 rounded-md border px-2.5 text-xs tabular-nums sm:inline-flex"
                >
                  <span class="relative flex size-2 shrink-0">
                    <span
                      class="absolute inline-flex h-full w-full rounded-full bg-emerald-400 opacity-75 motion-safe:animate-ping"
                    />
                    <span class="relative inline-flex size-2 rounded-full bg-emerald-500" />
                  </span>
                  <span class="font-mono text-[11px]">3s 实时遥测</span>
                </div>
              </TooltipTrigger>
              <TooltipContent class="font-mono text-xs tabular-nums">
                最近同步 {{ lastSyncedTimeText }} · 3 秒实时快照轮询
              </TooltipContent>
            </Tooltip>

            <div class="relative flex-1 sm:w-64 sm:flex-initial">
              <Search
                class="pointer-events-none absolute top-1/2 left-2.5 size-3.5 -translate-y-1/2 text-muted-foreground"
              />
              <Input
                v-model="searchQuery"
                type="text"
                placeholder="搜索节点、主机名或 CIDR..."
                class="h-8 pl-8 text-xs"
              />
            </div>

            <Tooltip>
              <TooltipTrigger as-child>
                <Button
                  variant="outline"
                  size="icon"
                  class="size-8 shrink-0"
                  :disabled="refreshing"
                  @click="fetchWorkspaceData(false)"
                >
                  <RefreshCw class="size-3.5" :class="refreshing ? 'animate-spin' : ''" />
                  <span class="sr-only">刷新节点与遥测快照</span>
                </Button>
              </TooltipTrigger>
              <TooltipContent>立即刷新节点与遥测快照</TooltipContent>
            </Tooltip>
          </div>
        </div>

        <!-- Horizontal ScrollArea Wrapping Official Table -->
        <ScrollArea class="w-full [&_[data-slot=table-container]]:overflow-visible">
          <Table class="min-w-[860px] tabular-nums">
            <TableHeader>
              <TableRow class="hover:bg-transparent">
                <TableHead class="w-[26%] pl-5 text-xs text-muted-foreground">
                  节点
                </TableHead>
                <TableHead class="w-[26%] text-xs text-muted-foreground">
                  网络端点与路由
                </TableHead>
                <TableHead class="w-[18%] text-xs text-muted-foreground">
                  穿透链路
                </TableHead>
                <TableHead class="w-[22%] text-xs text-muted-foreground">
                  实时负载 (CPU / 内存)
                </TableHead>
                <TableHead class="w-12 pr-5 text-right text-xs text-muted-foreground">
                  操作
                </TableHead>
              </TableRow>
            </TableHeader>

            <TableBody>
              <!-- Skeleton Loading Rows -->
              <template v-if="initialLoading && unifiedRows.length === 0">
                <TableRow v-for="i in 4" :key="i" class="h-14">
                  <TableCell class="pl-5">
                    <div class="space-y-1.5">
                      <Skeleton class="h-4 w-36" />
                      <Skeleton class="h-3 w-28" />
                    </div>
                  </TableCell>
                  <TableCell>
                    <div class="space-y-1.5">
                      <Skeleton class="h-3.5 w-32" />
                      <Skeleton class="h-4 w-20" />
                    </div>
                  </TableCell>
                  <TableCell>
                    <div class="space-y-1.5">
                      <Skeleton class="h-3.5 w-24" />
                      <Skeleton class="h-3 w-16" />
                    </div>
                  </TableCell>
                  <TableCell>
                    <div class="space-y-1.5">
                      <Skeleton class="h-3 w-32" />
                      <Skeleton class="h-3 w-32" />
                    </div>
                  </TableCell>
                  <TableCell class="pr-5 text-right">
                    <Skeleton class="ml-auto size-8 rounded-md" />
                  </TableCell>
                </TableRow>
              </template>

              <!-- Empty State -->
              <TableRow v-else-if="filteredRows.length === 0" class="hover:bg-transparent">
                <TableCell colspan="5" class="py-14 text-center">
                  <div class="mx-auto max-w-md space-y-2">
                    <Laptop class="mx-auto size-6 text-muted-foreground" />
                    <p class="text-sm font-medium text-foreground">
                      {{ searchQuery || scopeFilter !== 'all' ? '没有匹配筛选条件的节点' : '暂未接入组网设备或监控主机' }}
                    </p>
                    <p class="text-xs leading-relaxed text-muted-foreground">
                      在任意 macOS / Linux 主机启动
                      <code class="rounded bg-muted px-1.5 py-0.5 font-mono text-[11px] text-foreground">
                        sshmon-netd
                      </code>
                      登录当前账号，或点击右上角「兑换共享码」接入协作节点。
                    </p>
                  </div>
                </TableCell>
              </TableRow>

              <!-- Data Rows -->
              <TableRow
                v-for="row in filteredRows"
                :key="row.rowKey"
                class="h-14 cursor-pointer"
                @click="openInspector(row)"
              >
                <!-- 1. 节点 -->
                <TableCell class="pl-5">
                  <div class="flex items-center gap-2.5">
                    <span
                      class="size-2 shrink-0 rounded-full"
                      :class="getRowStatusDotClass(row)"
                    />
                    <div class="min-w-0 space-y-0.5">
                      <div class="flex items-center gap-2">
                        <Button
                          type="button"
                          variant="link"
                          class="h-auto max-w-[200px] justify-start truncate p-0 text-left text-sm font-medium text-foreground"
                          @click.stop="openInspector(row)"
                        >
                          <span class="truncate">
                            {{ row.node ? row.node.name : row.snapshot?.name }}
                          </span>
                        </Button>
                        <Badge
                          v-if="row.node?.isSharedWithMe"
                          variant="secondary"
                          class="font-mono text-[11px] font-normal"
                        >
                          @{{ row.node.ownerUsername }}
                        </Badge>
                        <Badge
                          v-else-if="row.kind === 'standalone'"
                          variant="outline"
                          class="text-[11px] font-normal text-muted-foreground"
                        >
                          同步主机
                        </Badge>
                      </div>
                      <div class="truncate text-xs text-muted-foreground">
                        <template v-if="row.node">
                          <span class="font-mono">{{ row.node.hostname || row.node.id.slice(0, 8) }}</span>
                          <span> · {{ formatOSLabel(row.node.osType) }}</span>
                          <span v-if="row.node.version" class="font-mono">
                            · v{{ row.node.version.replace(/^v/, '') }}
                          </span>
                        </template>
                        <template v-else>
                          <span class="font-mono">{{ row.snapshot?.hostID.slice(0, 12) }}</span>
                          <span> · 客户端 SSH 遥测同步</span>
                        </template>
                      </div>
                    </div>
                  </div>
                </TableCell>

                <!-- 2. 网络端点与路由 -->
                <TableCell>
                  <template v-if="row.node">
                    <div class="space-y-1">
                      <div
                        v-if="row.node.endpoints && row.node.endpoints.length > 0"
                        class="flex items-center gap-1.5"
                      >
                        <Tooltip>
                          <TooltipTrigger as-child>
                            <Button
                              type="button"
                              variant="ghost"
                              size="xs"
                              class="group -ml-1.5 h-6 max-w-[220px] gap-1.5 px-1.5 font-mono text-xs font-normal text-foreground hover:text-foreground"
                              @click.stop="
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
                                class="size-3 shrink-0 text-foreground"
                              />
                              <Copy
                                v-else
                                class="size-3 shrink-0 text-muted-foreground opacity-70 transition-opacity group-hover:opacity-100"
                              />
                            </Button>
                          </TooltipTrigger>
                          <TooltipContent>点击复制端点</TooltipContent>
                        </Tooltip>
                      </div>
                      <div v-else class="font-mono text-xs text-muted-foreground">
                        未上报端点
                      </div>

                      <div class="flex flex-wrap items-center gap-1">
                        <Badge
                          v-if="getNodeRouteDisplay(row.node).primaryBadge"
                          variant="outline"
                          class="font-mono text-[11px] font-normal"
                        >
                          {{ getNodeRouteDisplay(row.node).primaryBadge }}
                        </Badge>

                        <Tooltip v-if="getNodeRouteDisplay(row.node).extraRules.length > 0">
                          <TooltipTrigger as-child>
                            <Badge
                              variant="outline"
                              class="font-mono text-[11px] font-normal text-muted-foreground"
                              @click.stop
                            >
                              +{{ getNodeRouteDisplay(row.node).extraRules.length }}
                            </Badge>
                          </TooltipTrigger>
                          <TooltipContent class="font-mono text-xs">
                            {{ getNodeRouteDisplay(row.node).extraRules.join(', ') }}
                          </TooltipContent>
                        </Tooltip>

                        <Badge
                          v-if="row.node.pendingApproval"
                          variant="destructive"
                          class="font-mono text-[11px] font-normal"
                        >
                          待审批隔离
                        </Badge>

                        <Badge
                          v-if="getNodeRouteDisplay(row.node).pty"
                          variant="outline"
                          class="font-mono text-[11px] font-normal"
                        >
                          PTY
                        </Badge>

                        <Badge
                          v-if="row.node.keyFingerprint"
                          variant="secondary"
                          class="font-mono text-[10px] font-normal"
                        >
                          {{ row.node.keyFingerprint }}
                        </Badge>

                        <span
                          v-if="
                            !getNodeRouteDisplay(row.node).primaryBadge &&
                            !getNodeRouteDisplay(row.node).pty
                          "
                          class="text-xs text-muted-foreground"
                        >
                          仅本机访问
                        </span>
                      </div>
                    </div>
                  </template>

                  <template v-else>
                    <div class="space-y-0.5">
                      <div class="text-xs text-foreground">客户端上报通道</div>
                      <div class="text-xs text-muted-foreground">只读遥测快照</div>
                    </div>
                  </template>
                </TableCell>

                <!-- 3. 穿透链路 -->
                <TableCell>
                  <div class="space-y-0.5">
                    <div class="flex items-center gap-1.5">
                      <span
                        class="text-xs"
                        :class="
                          formatTransportCell(row).offline
                            ? 'text-muted-foreground'
                            : 'font-medium text-foreground'
                        "
                      >
                        {{ formatTransportCell(row).label }}
                      </span>
                      <Badge
                        v-if="formatTransportCell(row).isRelay"
                        variant="outline"
                        class="px-1.5 py-0 text-[10px] font-normal text-muted-foreground"
                      >
                        Relay
                      </Badge>
                    </div>
                    <div class="text-xs tabular-nums text-muted-foreground">
                      {{ formatTransportCell(row).heartbeat }}
                    </div>
                  </div>
                </TableCell>

                <!-- 4. 实时负载 (CPU / 内存) -->
                <TableCell>
                  <div
                    v-if="row.online && (row.cpuPercent !== null || row.memoryPercent !== null)"
                    class="space-y-1.5"
                  >
                    <div class="flex items-center gap-2.5 text-xs tabular-nums">
                      <div class="flex w-[4.5rem] shrink-0 items-center justify-between font-mono">
                        <span class="text-[11px] text-muted-foreground">CPU</span>
                        <span :class="getMetricValueClass(row.cpuPercent)">
                          {{ row.cpuPercent !== null ? `${Math.round(row.cpuPercent)}%` : '—' }}
                        </span>
                      </div>
                      <div class="bg-muted h-1.5 w-20 shrink-0 overflow-hidden rounded-full">
                        <div
                          class="h-full rounded-full transition-[width,background-color] duration-300 ease-out"
                          :class="getMetricBarClass(row.cpuPercent)"
                          :style="{
                            width: `${Math.max(row.cpuPercent !== null ? 4 : 0, Math.round(row.cpuPercent ?? 0))}%`,
                          }"
                        />
                      </div>
                    </div>
                    <div class="flex items-center gap-2.5 text-xs tabular-nums">
                      <div class="flex w-[4.5rem] shrink-0 items-center justify-between font-mono">
                        <span class="text-[11px] text-muted-foreground">MEM</span>
                        <span :class="getMetricValueClass(row.memoryPercent)">
                          {{ row.memoryPercent !== null ? `${Math.round(row.memoryPercent)}%` : '—' }}
                        </span>
                      </div>
                      <div class="bg-muted h-1.5 w-20 shrink-0 overflow-hidden rounded-full">
                        <div
                          class="h-full rounded-full transition-[width,background-color] duration-300 ease-out"
                          :class="getMetricBarClass(row.memoryPercent)"
                          :style="{
                            width: `${Math.max(row.memoryPercent !== null ? 4 : 0, Math.round(row.memoryPercent ?? 0))}%`,
                          }"
                        />
                      </div>
                    </div>
                  </div>
                  <span v-else class="text-xs text-muted-foreground">—</span>
                </TableCell>

                <!-- 5. 操作 (Single DropdownMenu) -->
                <TableCell class="w-12 pr-5 text-right" @click.stop>
                  <DropdownMenu :modal="false">
                    <DropdownMenuTrigger as-child>
                      <Button variant="ghost" size="icon" class="size-8">
                        <MoreHorizontal class="size-4" />
                        <span class="sr-only">打开节点操作菜单</span>
                      </Button>
                    </DropdownMenuTrigger>
                    <DropdownMenuContent align="end" class="w-48">
                      <DropdownMenuItem @select="openInspector(row)">
                        <SlidersHorizontal class="size-4" />
                        查看遥测与路由策略
                      </DropdownMenuItem>

                      <template v-if="row.node && !row.node.isSharedWithMe">
                        <DropdownMenuItem
                          v-if="row.node.pendingApproval"
                          @select="toggleNodeApproval(row.node, true)"
                        >
                          <ShieldCheck class="size-4" />
                          批准设备入网
                        </DropdownMenuItem>
                        <DropdownMenuItem
                          v-else
                          @select="toggleNodeApproval(row.node, false)"
                        >
                          <ShieldCheck class="size-4" />
                          隔离暂停互通
                        </DropdownMenuItem>
                        <DropdownMenuItem @select="goCreateShare(row.node)">
                          <Share2 class="size-4" />
                          签发共享票据
                        </DropdownMenuItem>
                        <DropdownMenuItem @select="openRenameDialog(row.node)">
                          <Edit3 class="size-4" />
                          重命名设备
                        </DropdownMenuItem>
                        <DropdownMenuSeparator />
                        <DropdownMenuItem
                          variant="destructive"
                          @select="openDeleteDialog(row.node)"
                        >
                          <Trash2 class="size-4" />
                          移除设备
                        </DropdownMenuItem>
                      </template>

                      <template v-else-if="row.node && row.node.isSharedWithMe && row.node.grantId">
                        <DropdownMenuSeparator />
                        <DropdownMenuItem
                          variant="destructive"
                          @select="openDeleteDialog(row.node)"
                        >
                          <Unplug class="size-4" />
                          退出共享
                        </DropdownMenuItem>
                      </template>

                      <template v-else-if="row.kind === 'standalone'">
                        <DropdownMenuItem @select="router.push('/alerts')">
                          <Activity class="size-4" />
                          配置告警阈值
                        </DropdownMenuItem>
                      </template>
                    </DropdownMenuContent>
                  </DropdownMenu>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
          <ScrollBar orientation="horizontal" />
        </ScrollArea>

        <!-- Clean Table Footer -->
        <div
          class="flex flex-wrap items-center justify-between gap-2 border-t px-5 py-2.5 text-xs tabular-nums text-muted-foreground"
        >
          <span>
            显示 <strong class="font-medium text-foreground">{{ filteredRows.length }}</strong> /
            {{ unifiedRows.length }} 台受管主机
          </span>
          <span class="font-mono text-[11px]">
            内存遥测快照每 3 秒自动同步
          </span>
        </div>
      </Card>

      <!-- Right Slide-Over Sheet: Node Live Telemetry & Routing Policy Inspector -->
      <Sheet v-model:open="inspectorOpen">
        <SheetContent side="right" class="flex w-full flex-col gap-0 p-0 sm:max-w-lg">
          <SheetHeader class="border-b px-6 py-4 pr-12">
            <div class="flex items-center gap-2">
              <span
                v-if="inspectorRow"
                class="size-2 shrink-0 rounded-full"
                :class="getRowStatusDotClass(inspectorRow)"
              />
              <SheetTitle class="truncate text-base">
                {{ inspectorRow?.node ? inspectorRow.node.name : inspectorRow?.snapshot?.name || '节点详情' }}
              </SheetTitle>
              <Badge
                v-if="inspectorRow?.node?.isSharedWithMe"
                variant="secondary"
                class="font-mono text-[11px] font-normal"
              >
                @{{ inspectorRow.node.ownerUsername }}
              </Badge>
            </div>
            <SheetDescription class="text-xs">
              <template v-if="inspectorRow?.node">
                {{ inspectorRow.node.hostname || inspectorRow.node.id.slice(0, 10) }} ·
                {{ formatOSLabel(inspectorRow.node.osType) }} ·
                {{ formatTransportCell(inspectorRow).label }}
              </template>
              <template v-else>
                客户端 SSH 遥测同步主机 · 30 秒实时采样视图
              </template>
            </SheetDescription>
          </SheetHeader>

          <ScrollArea class="min-h-0 flex-1 overflow-hidden">
            <div v-if="inspectorRow" class="space-y-6 px-6 py-5">
              <!-- (a) Live 30s CPU & Memory Smooth Area Chart + Scalar Metrics -->
              <section class="space-y-3">
                <div class="flex items-center justify-between">
                  <span class="text-xs font-medium text-muted-foreground">
                    30 秒实时负载曲线 (CPU / 内存)
                  </span>
                  <div class="flex items-center gap-3 font-mono text-xs tabular-nums">
                    <span class="inline-flex items-center gap-1.5 text-foreground">
                      <span class="inline-block h-0.5 w-3 bg-foreground" />
                      CPU
                      {{
                        inspectorRow.cpuPercent !== null
                          ? `${Math.round(inspectorRow.cpuPercent)}%`
                          : '—'
                      }}
                    </span>
                    <span class="inline-flex items-center gap-1.5 text-muted-foreground">
                      <span class="inline-block h-0.5 w-3 border-t border-dashed border-muted-foreground" />
                      内存
                      {{
                        inspectorRow.memoryPercent !== null
                          ? `${Math.round(inspectorRow.memoryPercent)}%`
                          : '—'
                      }}
                    </span>
                  </div>
                </div>

                <div class="rounded-lg border bg-muted/20 p-3 text-foreground">
                  <svg
                    width="100%"
                    height="108"
                    viewBox="0 0 400 108"
                    preserveAspectRatio="none"
                    class="block"
                  >
                    <defs>
                      <linearGradient id="inspectorCpuAreaGrad" x1="0" y1="0" x2="0" y2="1">
                        <stop offset="0%" stop-color="currentColor" stop-opacity="0.16" />
                        <stop offset="100%" stop-color="currentColor" stop-opacity="0.0" />
                      </linearGradient>
                    </defs>
                    <line
                      x1="0"
                      y1="30"
                      x2="400"
                      y2="30"
                      class="stroke-border"
                      stroke-dasharray="3 3"
                      stroke-width="1"
                    />
                    <line
                      x1="0"
                      y1="68"
                      x2="400"
                      y2="68"
                      class="stroke-border"
                      stroke-dasharray="3 3"
                      stroke-width="1"
                    />
                    <path
                      :d="inspectorCurves.mem.linePath"
                      fill="none"
                      class="stroke-muted-foreground"
                      stroke-width="1.5"
                      stroke-dasharray="4 3"
                    />
                    <path :d="inspectorCurves.cpu.areaPath" fill="url(#inspectorCpuAreaGrad)" />
                    <path
                      :d="inspectorCurves.cpu.linePath"
                      fill="none"
                      stroke="currentColor"
                      stroke-width="2"
                    />
                    <circle
                      :cx="inspectorCurves.cpu.lastX"
                      :cy="inspectorCurves.cpu.lastY"
                      r="3"
                      fill="currentColor"
                    />
                  </svg>
                </div>

                <!-- 4 Scalar Metrics Strip -->
                <div class="grid grid-cols-2 gap-3 sm:grid-cols-4">
                  <div class="space-y-0.5">
                    <div class="text-[11px] text-muted-foreground">磁盘占用</div>
                    <div class="font-mono text-sm font-medium tabular-nums text-foreground">
                      {{
                        inspectorRow.diskPercent !== null
                          ? `${Math.round(inspectorRow.diskPercent)}%`
                          : '—'
                      }}
                    </div>
                  </div>
                  <div class="space-y-0.5">
                    <div class="text-[11px] text-muted-foreground">核心温度</div>
                    <div class="font-mono text-sm font-medium tabular-nums text-foreground">
                      {{
                        inspectorRow.temperatureCelsius !== null
                          ? `${Math.round(inspectorRow.temperatureCelsius)}°C`
                          : '—'
                      }}
                    </div>
                  </div>
                  <div class="space-y-0.5">
                    <div class="text-[11px] text-muted-foreground">下行速率</div>
                    <div class="font-mono text-sm font-medium tabular-nums text-foreground">
                      {{ formatByteRate(inspectorRow.rxRate) }}
                    </div>
                  </div>
                  <div class="space-y-0.5">
                    <div class="text-[11px] text-muted-foreground">上行速率</div>
                    <div class="font-mono text-sm font-medium tabular-nums text-foreground">
                      {{ formatByteRate(inspectorRow.txRate) }}
                    </div>
                  </div>
                </div>
              </section>

              <Separator />

              <!-- (b) Policy Editor for Own Nodes -->
              <section
                v-if="inspectorRow.node && !inspectorRow.node.isSharedWithMe"
                class="space-y-4"
              >
                <div class="space-y-0.5">
                  <h4 class="text-sm font-semibold text-foreground">
                    节点能力与子网路由策略
                  </h4>
                  <p class="text-xs text-muted-foreground">
                    配置此设备对外开放的本机能力与内网 CIDR 路由范围，保存后经 WSS 信令即时生效。
                  </p>
                </div>

                <Alert v-if="inspectorRow.node.keyVerified" class="py-2.5">
                  <ShieldCheck class="size-4" />
                  <AlertTitle class="text-xs font-medium">
                    零信任本机私钥锁已生效（{{ inspectorRow.node.keyFingerprint || 'Ed25519' }}）
                  </AlertTitle>
                  <AlertDescription class="text-xs">
                    开启交互式终端与内网转发须在目标设备本机授权验签；云端控制台仅允许紧急关闭权限。
                  </AlertDescription>
                </Alert>

                <div class="divide-y rounded-lg border">
                  <div class="flex items-center justify-between gap-4 p-3.5">
                    <div class="space-y-0.5">
                      <Label class="text-sm font-medium">实时监控采集</Label>
                      <p class="text-xs text-muted-foreground">
                        允许通过加密通道采集 CPU、内存、磁盘、温度与网卡吞吐。
                      </p>
                    </div>
                    <Switch v-model="policyAllowMetrics" />
                  </div>

                  <div class="space-y-2 p-3.5">
                    <div class="flex items-center justify-between gap-4">
                      <div class="space-y-0.5">
                        <Label class="text-sm font-medium">交互式 PTY 终端</Label>
                        <p class="text-xs text-muted-foreground">
                          {{
                            inspectorRow.node.keyVerified && !inspectorRow.node.allowHostPTY
                              ? '当前已关闭 · 须在该设备本机客户端通过系统验证后开启'
                              : '允许同账号受信设备或显式授权票据打开本机交互式 Shell。'
                          }}
                        </p>
                      </div>
                      <Switch
                        v-model="policyAllowPTY"
                        :disabled="Boolean(inspectorRow.node.keyVerified && !inspectorRow.node.allowHostPTY)"
                      />
                    </div>
                    <p v-if="policyAllowPTY" class="text-xs text-muted-foreground">
                      安全提示：开启后授权客户端可执行当前运行身份下的本机系统命令；若设备不在身边可在此一键关闭。
                    </p>
                  </div>

                  <div class="space-y-2 p-3.5">
                    <div class="flex items-center justify-between gap-4">
                      <div class="space-y-0.5">
                        <Label class="text-sm font-medium">本机 SSH 隧道（HOST_SSH）</Label>
                        <p class="text-xs text-muted-foreground">
                          {{
                            inspectorRow.node.keyVerified && !inspectorRow.node.allowHostSSH
                              ? '当前已关闭 · 须在该设备本机客户端通过系统验证后开启'
                              : `允许经加密组网隧道访问本机回环 SSHD（端口 ${inspectorRow.node.hostSSHPort || 22}），支持 App Sandbox 合规终端与 SFTP。`
                          }}
                        </p>
                      </div>
                      <Switch
                        v-model="policyAllowHostSSH"
                        :disabled="Boolean(inspectorRow.node.keyVerified && !inspectorRow.node.allowHostSSH)"
                      />
                    </div>
                  </div>

                  <div class="flex items-center justify-between gap-4 p-3.5">
                    <div class="space-y-0.5">
                      <Label class="text-sm font-medium">内网子网连接器</Label>
                      <p class="text-xs text-muted-foreground">
                        {{
                          inspectorRow.node.keyVerified && !inspectorRow.node.actAsConnector
                            ? '当前已关闭 · 须在该设备本机客户端开启内网网关转发'
                            : '将此节点作为零信任子网网关，代理转发局域网或指定 CIDR 流量。'
                        }}
                      </p>
                    </div>
                    <Switch
                      :model-value="policyActAsConnector"
                      :disabled="Boolean(inspectorRow.node.keyVerified && !inspectorRow.node.actAsConnector)"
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
                </div>

                <div v-if="policyActAsConnector" class="pt-1">
                  <SubnetRulesEditor
                    :mode="policySubnetMode"
                    :rules="policySubnetRules"
                    :lan-subnets="inspectorRow.node.lanSubnets ?? []"
                    context="node"
                    @update:mode="handlePolicyModeChange"
                    @update:rules="(r) => (policySubnetRules = r)"
                  />
                </div>
              </section>

              <!-- (b-alt) Ed25519 Grant Ticket Permissions for Shared Nodes -->
              <section
                v-else-if="inspectorRow.node && inspectorRow.node.isSharedWithMe"
                class="space-y-4"
              >
                <div class="space-y-0.5">
                  <h4 class="text-sm font-semibold text-foreground">
                    Ed25519 跨账号授权票据
                  </h4>
                  <p class="text-xs text-muted-foreground">
                    此节点由外部协作账号通过服务端签名票据向您授予最小权限访问。
                  </p>
                </div>

                <div class="divide-y rounded-lg border text-xs tabular-nums">
                  <div class="flex items-center justify-between px-3.5 py-2.5">
                    <span class="text-muted-foreground">设备归属账号</span>
                    <span class="font-mono font-medium text-foreground">
                      @{{ inspectorRow.node.ownerUsername }}
                    </span>
                  </div>
                  <div class="flex items-center justify-between px-3.5 py-2.5">
                    <span class="text-muted-foreground">签名票据校验</span>
                    <span class="inline-flex items-center gap-1 font-mono text-foreground">
                      <ShieldCheck class="size-3.5 text-muted-foreground" />
                      Ed25519 有效签发
                    </span>
                  </div>
                  <div class="flex items-center justify-between px-3.5 py-2.5">
                    <span class="text-muted-foreground">最近信令心跳</span>
                    <span class="font-mono text-foreground">
                      {{ formatDateTime(inspectorRow.node.lastSeenAt) }}
                    </span>
                  </div>
                  <div class="space-y-2 px-3.5 py-3">
                    <div class="text-muted-foreground">获授权限边界</div>
                    <div class="flex flex-wrap gap-1.5">
                      <Badge variant="outline" class="font-normal">
                        实时监控: {{ inspectorRow.node.allowHostMetrics ? '已授权' : '未授权' }}
                      </Badge>
                      <Badge variant="outline" class="font-normal">
                        PTY 终端: {{ inspectorRow.node.allowHostPTY ? '已授权' : '未授权' }}
                      </Badge>
                      <Badge variant="outline" class="font-normal">
                        本机 SSH: {{ inspectorRow.node.allowHostSSH ? `已授权 (:${inspectorRow.node.hostSSHPort || 22})` : '未授权' }}
                      </Badge>
                      <Badge variant="outline" class="font-normal">
                        子网路由: {{ formatSubnetPolicyLabel(inspectorRow.node.subnetPolicy, true).label }}
                      </Badge>
                    </div>
                    <div
                      v-if="
                        inspectorRow.node.subnetPolicy?.mode === 'custom_list' &&
                        (inspectorRow.node.subnetPolicy.allowedRules?.length ?? 0) > 0
                      "
                      class="pt-1 font-mono text-[11px] text-muted-foreground"
                    >
                      白名单: {{ (inspectorRow.node.subnetPolicy.allowedRules ?? []).join(', ') }}
                    </div>
                  </div>
                </div>
              </section>

              <!-- (b-standalone) Standalone Host Metadata -->
              <section v-else class="space-y-3">
                <div class="space-y-0.5">
                  <h4 class="text-sm font-semibold text-foreground">
                    云端同步主机信息
                  </h4>
                  <p class="text-xs text-muted-foreground">
                    该主机通过客户端 SSH 监控会话同步实时快照，尚未部署本机组网守护进程。
                  </p>
                </div>

                <div class="divide-y rounded-lg border text-xs tabular-nums">
                  <div class="flex items-center justify-between px-3.5 py-2.5">
                    <span class="text-muted-foreground">主机标识</span>
                    <span class="font-mono text-foreground">
                      {{ inspectorRow.snapshot?.hostID }}
                    </span>
                  </div>
                  <div class="flex items-center justify-between px-3.5 py-2.5">
                    <span class="text-muted-foreground">采集状态</span>
                    <span class="text-foreground">
                      {{ inspectorRow.online ? '在线同步中' : '连接已断开' }}
                    </span>
                  </div>
                </div>
              </section>
            </div>
          </ScrollArea>

          <SheetFooter class="border-t px-6 py-4 sm:flex-row sm:justify-end">
            <template v-if="inspectorRow?.node && !inspectorRow.node.isSharedWithMe">
              <Button type="button" variant="outline" @click="inspectorOpen = false">
                取消
              </Button>
              <Button type="button" :disabled="policySubmitting" @click="submitPolicy">
                {{ policySubmitting ? '保存中...' : '保存策略' }}
              </Button>
            </template>

            <template v-else-if="inspectorRow?.node && inspectorRow.node.isSharedWithMe">
              <Button
                v-if="inspectorRow.node.grantId"
                type="button"
                variant="outline"
                class="text-destructive hover:text-destructive"
                @click="openDeleteDialog(inspectorRow.node)"
              >
                退出共享
              </Button>
              <Button type="button" variant="outline" @click="inspectorOpen = false">
                关闭
              </Button>
            </template>

            <template v-else>
              <Button type="button" variant="outline" @click="inspectorOpen = false">
                关闭
              </Button>
              <Button type="button" @click="router.push('/alerts')">
                配置告警阈值
              </Button>
            </template>
          </SheetFooter>
        </SheetContent>
      </Sheet>

      <!-- Destructive Confirmation: Official AlertDialog -->
      <AlertDialog v-model:open="deleteOpen">
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>
              {{ deleteTarget?.isSharedWithMe ? '确认退出共享设备' : '确认移除组网设备' }}
            </AlertDialogTitle>
            <AlertDialogDescription>
              <template v-if="deleteTarget?.isSharedWithMe">
                退出后您将立即失去对 @{{ deleteTarget.ownerUsername }} 共享节点「{{ deleteTarget.name }}」的访问授权。
              </template>
              <template v-else>
                移除后节点「{{ deleteTarget?.name }}」的组网身份与关联授权会话将被立即吊销，此操作不可撤销。
              </template>
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel :disabled="deleteSubmitting">取消</AlertDialogCancel>
            <AlertDialogAction
              :class="buttonVariants({ variant: 'destructive' })"
              :disabled="deleteSubmitting"
              @click.prevent="confirmDeleteOrLeave"
            >
              {{ deleteSubmitting ? '处理中...' : deleteTarget?.isSharedWithMe ? '确认退出' : '确认移除' }}
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>

      <!-- Short Modal 1: Rename Node Dialog -->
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

      <!-- Short Modal 2: Quick Redeem Share Code Dialog -->
      <Dialog v-model:open="redeemDialogOpen">
        <DialogContent class="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>兑换跨号共享码</DialogTitle>
            <DialogDescription>
              输入协作方签发的 <code class="font-mono">SM-XXXX-XXXX</code> 共享码，或粘贴完整的
              <code class="font-mono">sshmon://share/...</code> 邀请链接接入节点。
            </DialogDescription>
          </DialogHeader>

          <form class="space-y-4" @submit.prevent="submitQuickRedeem">
            <div class="space-y-2">
              <Label for="quick-redeem-input">共享码或邀请链接</Label>
              <Input
                id="quick-redeem-input"
                v-model="redeemRawInput"
                placeholder="SM-XXXX-XXXX 或 sshmon:// 链接"
                class="font-mono"
              />
              <p
                v-if="isRedeemLinkInput && parsedRedeemCode"
                class="text-xs text-muted-foreground"
              >
                已识别共享码：<strong class="font-mono text-foreground">{{ parsedRedeemCode }}</strong>
              </p>
            </div>

            <DialogFooter class="flex items-center justify-between sm:justify-between">
              <Button
                type="button"
                variant="ghost"
                size="sm"
                class="px-2 text-xs text-muted-foreground"
                @click="
                  () => {
                    redeemDialogOpen = false
                    router.push('/shares')
                  }
                "
              >
                共享票据管理
                <ArrowRight class="size-3" />
              </Button>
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

      <!-- Short Modal 3: Watch Read-Only Token Dialog -->
      <Dialog v-model:open="watchDialogOpen">
        <DialogContent class="sm:max-w-lg">
          <DialogHeader>
            <DialogTitle>Apple Watch 只读快照令牌</DialogTitle>
            <DialogDescription>
              此令牌仅授予拉取内存遥测快照（<code class="font-mono">/v1/snapshots</code>）的只读权限，支持手机相机扫码或一键复制配置。
            </DialogDescription>
          </DialogHeader>

          <div class="space-y-3">
            <div v-if="watchTokenCreating" class="space-y-2 py-2">
              <Skeleton class="h-4 w-40" />
              <Skeleton class="h-9 w-full" />
            </div>

            <div
              v-else-if="issuedWatchToken"
              class="flex flex-col items-center gap-4 sm:flex-row sm:items-center"
            >
              <div class="shrink-0">
                <QrCodeCard
                  :value="issuedWatchToken.token"
                  :size="152"
                  badge-text="Apple Watch 只读令牌"
                />
              </div>

              <div class="min-w-0 flex-1 space-y-2.5 self-stretch sm:self-auto">
                <div class="space-y-0.5 text-xs text-muted-foreground">
                  <div class="font-medium text-foreground">新签发令牌（仅本次明文展示）</div>
                  <div class="font-mono tabular-nums">
                    签发于 {{ formatDateTime(issuedWatchToken.createdAt) }}
                  </div>
                </div>
                <div class="flex items-center gap-2">
                  <Input
                    :model-value="issuedWatchToken.token"
                    readonly
                    class="font-mono text-xs"
                  />
                  <Button
                    type="button"
                    variant="outline"
                    class="shrink-0"
                    @click="copyText(issuedWatchToken.token, 'watch-modal-token', 'Watch 令牌')"
                  >
                    <KeyRound v-if="copiedKey !== 'watch-modal-token'" class="size-3.5" />
                    <Check v-else class="size-3.5" />
                    复制
                  </Button>
                </div>
                <p class="text-[11px] leading-relaxed text-muted-foreground">
                  使用 iPhone 相机扫码可直接提取 <code class="font-mono">smw_</code> 凭证文本，同步至 Apple Watch 表盘组件。
                </p>
              </div>
            </div>
          </div>

          <DialogFooter class="flex items-center justify-between sm:justify-between">
            <Button
              type="button"
              variant="ghost"
              size="sm"
              class="px-2 text-xs text-muted-foreground"
              @click="
                () => {
                  watchDialogOpen = false
                  router.push('/alerts')
                }
              "
            >
              前往告警中心
              <ArrowRight class="size-3" />
            </Button>
            <div class="flex items-center gap-2">
              <Button
                type="button"
                variant="outline"
                :disabled="watchTokenCreating"
                @click="rotateWatchToken"
              >
                轮换令牌
              </Button>
              <Button type="button" @click="watchDialogOpen = false">完成</Button>
            </div>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  </TooltipProvider>
</template>
