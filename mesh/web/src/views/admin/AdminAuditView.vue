<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Ban,
  Check,
  Copy,
  KeyRound,
  Link2,
  MoreHorizontal,
  Network,
  RefreshCw,
  Search,
  Server,
  Share2,
  Ticket,
  Trash2,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { NodeInfo, ShareCodeInfo, ShareGrantInfo, SubnetPolicy } from '@/types/api'
import {
  formatDateTime,
  formatOSLabel,
  formatRelativeTime,
  formatSubnetPolicyLabel,
  getNATMeta,
  isExpired,
} from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Alert, AlertDescription } from '@/components/ui/alert'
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
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu'
import { Input } from '@/components/ui/input'
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import { Skeleton } from '@/components/ui/skeleton'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs'
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from '@/components/ui/tooltip'

const { toast } = useToast()

interface ForceRevokeTarget {
  shareId: string
  code: string
  ownerUsername: string
  nodeName: string
  fromGrantGrantee?: string
}

const activeTab = ref<string>('nodes')
const loading = ref(false)
const errorMsg = ref('')
const searchQuery = ref('')

const allNodes = ref<NodeInfo[]>([])
const allShares = ref<ShareCodeInfo[]>([])
const allGrants = ref<ShareGrantInfo[]>([])

// Force-Delete Node AlertDialog
const forceDeleteNodeTarget = ref<NodeInfo | null>(null)
const forceDeleteOpen = ref(false)

// Force-Revoke Share/Grant AlertDialog
const forceRevokeTarget = ref<ForceRevokeTarget | null>(null)
const forceRevokeOpen = ref(false)

const actionBusyId = ref<string | null>(null)

// 1-Click Copy feedback state
const copiedKey = ref<string | null>(null)
let copiedResetTimer: number | null = null

async function copyIdentifier(value: string, key: string, label: string) {
  if (!value) return
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(value)
    } else {
      const el = document.createElement('textarea')
      el.value = value
      el.style.position = 'fixed'
      el.style.opacity = '0'
      document.body.appendChild(el)
      el.select()
      document.execCommand('copy')
      document.body.removeChild(el)
    }
    copiedKey.value = key
    if (copiedResetTimer !== null) {
      window.clearTimeout(copiedResetTimer)
    }
    copiedResetTimer = window.setTimeout(() => {
      if (copiedKey.value === key) copiedKey.value = null
    }, 1800)
    toast(
      {
        title: `已复制${label}`,
        description: value.length > 52 ? `${value.slice(0, 48)}...` : value,
        variant: 'success',
      },
      2200,
    )
  } catch {
    toast({
      title: `复制${label}失败`,
      description: '当前浏览器环境限制剪贴板写入，请手动选中复制',
      variant: 'destructive',
    })
  }
}

async function loadAuditData() {
  loading.value = true
  errorMsg.value = ''
  try {
    const [nodesRes, sharesRes] = await Promise.all([
      api.admin.listNodes(),
      api.admin.listShares(),
    ])
    allNodes.value = nodesRes
    allShares.value = sharesRes.shares
    allGrants.value = sharesRes.grants
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '读取全网安全审计快照失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadAuditData)

function isShareActive(s: ShareCodeInfo): boolean {
  return !s.revokedAt && !isExpired(s.expiresAt)
}

function isGrantActive(g: ShareGrantInfo): boolean {
  return !g.revokedAt && !isExpired(g.expiresAt)
}

function hasSubnetAccess(policy?: SubnetPolicy | null, actAsConnector = true): boolean {
  return Boolean(actAsConnector && policy && policy.mode !== 'none')
}

// 4-Stat Summary Strip Metrics
const auditSummary = computed(() => {
  const totalNodes = allNodes.value.length
  const onlineNodes = allNodes.value.filter((n) => n.online).length
  const onlinePct = totalNodes > 0 ? Math.round((onlineNodes / totalNodes) * 100) : 0

  const connectorNodes = allNodes.value.filter((n) =>
    hasSubnetAccess(n.subnetPolicy, n.actAsConnector),
  )
  const onlineConnectors = connectorNodes.filter((n) => n.online).length

  const activeShares = allShares.value.filter((s) => isShareActive(s)).length
  const activeGrantsList = allGrants.value.filter((g) => isGrantActive(g))
  const activeGrantSessions = activeGrantsList.reduce(
    (sum, g) => sum + (g.usedSessions ?? 0),
    0,
  )

  return {
    totalNodes,
    onlineNodes,
    onlinePct,
    connectorCount: connectorNodes.length,
    onlineConnectors,
    activeShares,
    totalShares: allShares.value.length,
    activeGrants: activeGrantsList.length,
    activeGrantSessions,
    totalGrants: allGrants.value.length,
  }
})

function getPrimaryEndpoint(node: NodeInfo): string {
  const first = node.endpoints?.[0]?.addr
  if (first) return first
  const lan = node.lanSubnets?.[0]
  if (lan) return lan
  return '无上报端点'
}

function getCopyableEndpoint(node: NodeInfo): string | null {
  return node.endpoints?.[0]?.addr || node.lanSubnets?.[0] || null
}

function getNodeFingerprintMeta(node: NodeInfo): {
  value: string
  short: string
  label: string
} {
  const fp = node.keyFingerprint?.trim()
  if (fp) {
    const short = fp.length > 18 ? `${fp.slice(0, 10)}…${fp.slice(-6)}` : fp
    return { value: fp, short, label: '密钥指纹' }
  }
  const pk = node.publicKey?.trim()
  if (pk) {
    return {
      value: pk,
      short: `pk:${pk.slice(0, 10)}…`,
      label: '节点公钥',
    }
  }
  return {
    value: node.id,
    short: `id:${node.id.slice(0, 10)}`,
    label: '设备 ID',
  }
}

function matchesNodeQuery(node: NodeInfo, q: string): boolean {
  if (!q) return true
  const endpointHit = (node.endpoints ?? []).some((ep) => ep.addr.toLowerCase().includes(q))
  const subnetHit = (node.lanSubnets ?? []).some((sn) => sn.toLowerCase().includes(q))
  const ruleHit = (node.subnetPolicy?.allowedRules ?? []).some((r) => r.toLowerCase().includes(q))
  const fpHit = (node.keyFingerprint ?? '').toLowerCase().includes(q)
  return (
    node.name.toLowerCase().includes(q) ||
    node.id.toLowerCase().includes(q) ||
    node.hostname.toLowerCase().includes(q) ||
    node.ownerUsername.toLowerCase().includes(q) ||
    node.osType.toLowerCase().includes(q) ||
    fpHit ||
    endpointHit ||
    subnetHit ||
    ruleHit
  )
}

const filteredNodes = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return allNodes.value.filter((n) => matchesNodeQuery(n, q))
})

const filteredShares = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return [...allShares.value]
    .filter((s) => {
      if (!q) return true
      const ruleHit = (s.subnetPolicy?.allowedRules ?? []).some((r) =>
        r.toLowerCase().includes(q),
      )
      return (
        s.code.toLowerCase().includes(q) ||
        s.ownerUsername.toLowerCase().includes(q) ||
        s.nodeName.toLowerCase().includes(q) ||
        s.note.toLowerCase().includes(q) ||
        ruleHit
      )
    })
    .sort((a, b) => Number(isShareActive(b)) - Number(isShareActive(a)))
})

const filteredGrants = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return [...allGrants.value]
    .filter((g) => {
      if (!q) return true
      const ruleHit = (g.subnetPolicy?.allowedRules ?? []).some((r) =>
        r.toLowerCase().includes(q),
      )
      return (
        g.code.toLowerCase().includes(q) ||
        g.ownerUsername.toLowerCase().includes(q) ||
        g.granteeUsername.toLowerCase().includes(q) ||
        g.nodeName.toLowerCase().includes(q) ||
        ruleHit
      )
    })
    .sort((a, b) => Number(isGrantActive(b)) - Number(isGrantActive(a)))
})

function getSubnetTagDetail(policy?: SubnetPolicy | null, actAsConnector = true): string {
  const info = formatSubnetPolicyLabel(policy, actAsConnector)
  return `${info.label}：${info.detail}`
}

function getSubnetTagText(policy?: SubnetPolicy | null): string {
  if (!policy || policy.mode === 'none') return 'CIDR 子网'
  if (policy.mode === 'lan_auto') return 'CIDR 局域网'
  const first = policy.allowedRules?.[0]
  if (first) {
    const extra =
      (policy.allowedRules?.length ?? 0) > 1
        ? ` +${(policy.allowedRules?.length ?? 1) - 1}`
        : ''
    return `CIDR ${first}${extra}`
  }
  return 'CIDR 子网'
}

function openForceDeleteNode(node: NodeInfo) {
  forceDeleteNodeTarget.value = node
  forceDeleteOpen.value = true
}

async function confirmForceDeleteNode() {
  if (!forceDeleteNodeTarget.value) return
  const target = forceDeleteNodeTarget.value
  actionBusyId.value = target.id
  try {
    await api.admin.deleteNode(target.id)
    allNodes.value = allNodes.value.filter((n) => n.id !== target.id)
    toast({
      title: '设备已强制清退',
      description: `@${target.ownerUsername} 名下节点「${target.name}」已断开信令并移除`,
      variant: 'success',
    })
    forceDeleteOpen.value = false
  } catch (err) {
    toast({
      title: '强制清退设备失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    actionBusyId.value = null
  }
}

function openForceRevokeShare(share: ShareCodeInfo) {
  forceRevokeTarget.value = {
    shareId: share.id,
    code: share.code,
    ownerUsername: share.ownerUsername,
    nodeName: share.nodeName,
  }
  forceRevokeOpen.value = true
}

function openForceRevokeFromGrant(grant: ShareGrantInfo) {
  if (!grant.shareCodeId) return
  forceRevokeTarget.value = {
    shareId: grant.shareCodeId,
    code: grant.code,
    ownerUsername: grant.ownerUsername,
    nodeName: grant.nodeName,
    fromGrantGrantee: grant.granteeUsername,
  }
  forceRevokeOpen.value = true
}

async function confirmForceRevokeShare() {
  if (!forceRevokeTarget.value) return
  const target = forceRevokeTarget.value
  actionBusyId.value = target.shareId
  try {
    await api.admin.revokeShare(target.shareId)
    await loadAuditData()
    toast({
      title: '共享码与级联票据已强制吊销',
      description: `${target.code} (@${target.ownerUsername}) 已立即广播失效`,
      variant: 'success',
    })
    forceRevokeOpen.value = false
  } catch (err) {
    toast({
      title: '强制吊销失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    actionBusyId.value = null
  }
}
</script>

<template>
  <div class="space-y-6">
    <!-- Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="space-y-1">
        <h1 class="text-2xl font-semibold tracking-tight text-foreground">
          安全审计日志
        </h1>
        <p class="text-sm text-muted-foreground">
          跨租户审阅全网注册设备、Ed25519 密钥指纹、子网暴露边界、跨号共享码及已签发授权票据。
        </p>
      </div>

      <Button variant="outline" size="sm" :disabled="loading" @click="loadAuditData">
        <RefreshCw class="size-3.5" :class="loading ? 'animate-spin' : ''" />
        刷新审计快照
      </Button>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Compact 4-Stat Summary Strip -->
    <section class="grid grid-cols-1 gap-3.5 sm:grid-cols-2 xl:grid-cols-4">
      <!-- 1. Registered Nodes & Online Count -->
      <Card
        class="cursor-pointer gap-1.5 border-t-2 border-t-emerald-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25"
        @click="activeTab = 'nodes'"
      >
        <div class="flex items-center justify-between text-xs text-muted-foreground">
          <span class="font-medium">全网注册设备</span>
          <Server class="size-3.5 text-emerald-500" />
        </div>
        <div class="flex items-baseline gap-2 tabular-nums">
          <span class="text-xl font-semibold tracking-tight text-foreground">
            {{ auditSummary.totalNodes }}
          </span>
          <span class="font-mono text-xs text-emerald-600 dark:text-emerald-400">
            在线 {{ auditSummary.onlineNodes }} 台 ({{ auditSummary.onlinePct }}%)
          </span>
        </div>
      </Card>

      <!-- 2. Subnet Connector Gateways -->
      <Card
        class="cursor-pointer gap-1.5 border-t-2 border-t-sky-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25"
        @click="activeTab = 'nodes'"
      >
        <div class="flex items-center justify-between text-xs text-muted-foreground">
          <span class="font-medium">子网路由网关 (Connector)</span>
          <Network class="size-3.5 text-sky-500" />
        </div>
        <div class="flex items-baseline gap-2 tabular-nums">
          <span class="text-xl font-semibold tracking-tight text-foreground">
            {{ auditSummary.connectorCount }}
          </span>
          <span class="font-mono text-xs text-muted-foreground">
            当前在线 {{ auditSummary.onlineConnectors }} 台 · CIDR 转发
          </span>
        </div>
      </Card>

      <!-- 3. Active Share Codes -->
      <Card
        class="cursor-pointer gap-1.5 border-t-2 border-t-amber-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25"
        @click="activeTab = 'shares'"
      >
        <div class="flex items-center justify-between text-xs text-muted-foreground">
          <span class="font-medium">生效跨号共享码</span>
          <Share2 class="size-3.5 text-amber-500" />
        </div>
        <div class="flex items-baseline gap-2 tabular-nums">
          <span class="text-xl font-semibold tracking-tight text-foreground">
            {{ auditSummary.activeShares }}
          </span>
          <span class="font-mono text-xs text-muted-foreground">
            累计签发 {{ auditSummary.totalShares }} 个
          </span>
        </div>
      </Card>

      <!-- 4. Active Cross-Account Grants -->
      <Card
        class="cursor-pointer gap-1.5 border-t-2 border-t-indigo-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25"
        @click="activeTab = 'grants'"
      >
        <div class="flex items-center justify-between text-xs text-muted-foreground">
          <span class="font-medium">生效跨号授权票据</span>
          <Ticket class="size-3.5 text-indigo-500" />
        </div>
        <div class="flex items-baseline gap-2 tabular-nums">
          <span class="text-xl font-semibold tracking-tight text-foreground">
            {{ auditSummary.activeGrants }}
          </span>
          <span class="font-mono text-xs text-muted-foreground">
            活跃会话 {{ auditSummary.activeGrantSessions }} 路 / 共 {{ auditSummary.totalGrants }} 张
          </span>
        </div>
      </Card>
    </section>

    <!-- Unified Audit Card -->
    <Card class="gap-0 overflow-hidden py-0">
      <Tabs v-model="activeTab" class="gap-0">
        <!-- Toolbar -->
        <div
          class="flex flex-col gap-3 border-b px-6 py-4 lg:flex-row lg:items-center lg:justify-between"
        >
          <TabsList class="h-9">
            <TabsTrigger value="nodes" class="gap-1.5 text-xs">
              全网注册设备
              <span class="font-mono text-[11px] text-muted-foreground tabular-nums">
                {{ allNodes.length }}
              </span>
            </TabsTrigger>
            <TabsTrigger value="shares" class="gap-1.5 text-xs">
              跨号共享码
              <span class="font-mono text-[11px] text-muted-foreground tabular-nums">
                {{ allShares.length }}
              </span>
            </TabsTrigger>
            <TabsTrigger value="grants" class="gap-1.5 text-xs">
              已生效授权票据
              <span class="font-mono text-[11px] text-muted-foreground tabular-nums">
                {{ allGrants.length }}
              </span>
            </TabsTrigger>
          </TabsList>

          <div class="relative w-full lg:w-80">
            <Search
              class="pointer-events-none absolute left-2.5 top-1/2 size-3.5 -translate-y-1/2 text-muted-foreground"
            />
            <Input
              v-model="searchQuery"
              placeholder="检索租户、节点、密钥指纹、共享码或网段..."
              class="h-8 pl-8 text-sm"
            />
          </div>
        </div>

        <!-- Tab 1: Registered Devices -->
        <TabsContent value="nodes" class="mt-0">
          <ScrollArea class="w-full">
            <Table class="tabular-nums">
              <TableHeader>
                <TableRow class="hover:bg-transparent">
                  <TableHead class="pl-6 text-xs text-muted-foreground">
                    设备标识、密钥指纹与候选端点
                  </TableHead>
                  <TableHead class="text-xs text-muted-foreground">归属租户</TableHead>
                  <TableHead class="text-xs text-muted-foreground">系统与 NAT</TableHead>
                  <TableHead class="text-xs text-muted-foreground">暴露权限范围</TableHead>
                  <TableHead class="text-xs text-muted-foreground">活跃时间</TableHead>
                  <TableHead class="pr-6 text-right text-xs text-muted-foreground">
                    操作
                  </TableHead>
                </TableRow>
              </TableHeader>

              <TableBody>
                <template v-if="loading && allNodes.length === 0">
                  <TableRow v-for="idx in 4" :key="idx">
                    <TableCell class="pl-6 py-4"><Skeleton class="h-4 w-44" /></TableCell>
                    <TableCell class="py-4"><Skeleton class="h-4 w-20" /></TableCell>
                    <TableCell class="py-4"><Skeleton class="h-4 w-28" /></TableCell>
                    <TableCell class="py-4"><Skeleton class="h-4 w-32" /></TableCell>
                    <TableCell class="py-4"><Skeleton class="h-4 w-24" /></TableCell>
                    <TableCell class="pr-6 py-4 text-right">
                      <Skeleton class="ml-auto size-7 rounded-md" />
                    </TableCell>
                  </TableRow>
                </template>

                <TableRow v-else-if="filteredNodes.length === 0">
                  <TableCell
                    colspan="6"
                    class="h-32 text-center text-sm text-muted-foreground"
                  >
                    暂无符合筛选条件的注册设备记录
                  </TableCell>
                </TableRow>

                <TableRow
                  v-else
                  v-for="node in filteredNodes"
                  :key="node.id"
                  class="h-16"
                >
                  <TableCell class="pl-6 py-2.5">
                    <div class="flex items-start gap-2.5">
                      <span
                        class="mt-1.5 size-2 shrink-0 rounded-full"
                        :class="node.online ? 'bg-emerald-500' : 'bg-muted-foreground/35'"
                      />
                      <div class="min-w-0 space-y-1">
                        <div class="flex flex-wrap items-center gap-1.5">
                          <span class="truncate font-medium text-foreground">
                            {{ node.name }}
                          </span>
                          <span
                            v-if="node.hostname && node.hostname !== node.name"
                            class="font-mono text-xs text-muted-foreground"
                          >
                            ({{ node.hostname }})
                          </span>
                          <Badge
                            v-if="node.pendingApproval"
                            variant="outline"
                            class="border-amber-500/35 bg-amber-500/10 px-1.5 py-0 text-[10px] text-amber-700 dark:text-amber-400"
                          >
                            待审批隔离
                          </Badge>
                        </div>

                        <!-- Key Fingerprint & Endpoint with 1-Click Copy Tooltips -->
                        <div class="flex flex-wrap items-center gap-2 font-mono text-xs text-muted-foreground">
                          <Tooltip>
                            <TooltipTrigger as-child>
                              <button
                                type="button"
                                class="inline-flex items-center gap-1 rounded border bg-muted/40 px-1.5 py-0.5 text-[11px] text-muted-foreground transition-colors hover:border-foreground/25 hover:text-foreground"
                                @click="
                                  copyIdentifier(
                                    getNodeFingerprintMeta(node).value,
                                    `fp-${node.id}`,
                                    getNodeFingerprintMeta(node).label,
                                  )
                                "
                              >
                                <KeyRound class="size-2.5 shrink-0 opacity-70" />
                                <span>{{ getNodeFingerprintMeta(node).short }}</span>
                                <Check
                                  v-if="copiedKey === `fp-${node.id}`"
                                  class="size-2.5 shrink-0 text-emerald-500"
                                />
                                <Copy v-else class="size-2.5 shrink-0 opacity-65" />
                              </button>
                            </TooltipTrigger>
                            <TooltipContent class="font-mono text-xs">
                              点击复制{{ getNodeFingerprintMeta(node).label }}：{{ getNodeFingerprintMeta(node).value }}
                            </TooltipContent>
                          </Tooltip>

                          <template v-if="getCopyableEndpoint(node)">
                            <Tooltip>
                              <TooltipTrigger as-child>
                                <button
                                  type="button"
                                  class="inline-flex items-center gap-1 rounded px-1 py-0.5 text-[11px] text-muted-foreground transition-colors hover:bg-muted/60 hover:text-foreground"
                                  @click="
                                    copyIdentifier(
                                      getCopyableEndpoint(node)!,
                                      `ep-${node.id}`,
                                      '候选端点地址',
                                    )
                                  "
                                >
                                  <span class="max-w-44 truncate">{{ getPrimaryEndpoint(node) }}</span>
                                  <Check
                                    v-if="copiedKey === `ep-${node.id}`"
                                    class="size-2.5 shrink-0 text-emerald-500"
                                  />
                                  <Copy v-else class="size-2.5 shrink-0 opacity-65" />
                                </button>
                              </TooltipTrigger>
                              <TooltipContent class="font-mono text-xs">
                                点击复制候选端点：{{ getCopyableEndpoint(node) }}
                              </TooltipContent>
                            </Tooltip>
                          </template>
                          <span v-else class="text-[11px] text-muted-foreground/75">
                            {{ getPrimaryEndpoint(node) }}
                          </span>
                        </div>
                      </div>
                    </div>
                  </TableCell>

                  <TableCell>
                    <Badge variant="secondary" class="font-mono text-xs font-normal">
                      @{{ node.ownerUsername }}
                    </Badge>
                  </TableCell>

                  <TableCell>
                    <div class="flex items-center gap-1.5">
                      <Badge variant="outline" class="text-[11px] font-normal">
                        {{ formatOSLabel(node.osType) }}
                      </Badge>
                      <Badge
                        variant="outline"
                        class="text-[11px] font-normal text-muted-foreground"
                      >
                        {{ getNATMeta(node.natType).shortLabel }}
                      </Badge>
                    </div>
                  </TableCell>

                  <TableCell>
                    <div class="flex flex-wrap items-center gap-1.5">
                      <Badge
                        v-if="node.allowHostMetrics"
                        variant="outline"
                        class="text-[11px] font-normal"
                      >
                        实时监控
                      </Badge>

                      <Tooltip v-if="hasSubnetAccess(node.subnetPolicy, node.actAsConnector)">
                        <TooltipTrigger as-child>
                          <Badge
                            variant="outline"
                            class="font-mono text-[11px] font-normal"
                          >
                            {{ getSubnetTagText(node.subnetPolicy) }}
                          </Badge>
                        </TooltipTrigger>
                        <TooltipContent>
                          {{ getSubnetTagDetail(node.subnetPolicy, node.actAsConnector) }}
                        </TooltipContent>
                      </Tooltip>

                      <Badge
                        v-if="node.allowHostPTY"
                        variant="outline"
                        class="text-[11px] font-normal"
                      >
                        PTY 终端
                      </Badge>

                      <span
                        v-if="
                          !node.allowHostMetrics &&
                          !hasSubnetAccess(node.subnetPolicy, node.actAsConnector) &&
                          !node.allowHostPTY
                        "
                        class="text-xs text-muted-foreground"
                      >
                        仅信令在线
                      </span>
                    </div>
                  </TableCell>

                  <TableCell>
                    <div
                      class="text-xs font-medium"
                      :class="node.online ? 'text-foreground' : 'text-muted-foreground'"
                    >
                      {{ node.online ? '当前在线' : formatRelativeTime(node.lastSeenAt) }}
                    </div>
                    <div class="font-mono text-[11px] text-muted-foreground">
                      {{ formatDateTime(node.lastSeenAt || node.createdAt) }}
                    </div>
                  </TableCell>

                  <TableCell class="pr-6 text-right">
                    <DropdownMenu :modal="false">
                      <DropdownMenuTrigger as-child>
                        <Button variant="ghost" size="icon-sm">
                          <MoreHorizontal class="size-4" />
                          <span class="sr-only">设备管控菜单</span>
                        </Button>
                      </DropdownMenuTrigger>
                      <DropdownMenuContent align="end" class="w-44">
                        <DropdownMenuItem
                          @select="
                            copyIdentifier(
                              getNodeFingerprintMeta(node).value,
                              `fp-menu-${node.id}`,
                              getNodeFingerprintMeta(node).label,
                            )
                          "
                        >
                          <Copy class="size-4" />
                          复制{{ getNodeFingerprintMeta(node).label }}
                        </DropdownMenuItem>
                        <DropdownMenuSeparator />
                        <DropdownMenuItem
                          variant="destructive"
                          @select="openForceDeleteNode(node)"
                        >
                          <Trash2 class="size-4" />
                          强制清退设备
                        </DropdownMenuItem>
                      </DropdownMenuContent>
                    </DropdownMenu>
                  </TableCell>
                </TableRow>
              </TableBody>
            </Table>
            <ScrollBar orientation="horizontal" />
          </ScrollArea>
        </TabsContent>

        <!-- Tab 2: Cross-Account Share Codes -->
        <TabsContent value="shares" class="mt-0">
          <ScrollArea class="w-full">
            <Table class="tabular-nums">
              <TableHeader>
                <TableRow class="hover:bg-transparent">
                  <TableHead class="pl-6 text-xs text-muted-foreground">
                    共享码与备注
                  </TableHead>
                  <TableHead class="text-xs text-muted-foreground">
                    签发租户与设备
                  </TableHead>
                  <TableHead class="text-xs text-muted-foreground">
                    授权权限范围
                  </TableHead>
                  <TableHead class="text-xs text-muted-foreground">兑换进度</TableHead>
                  <TableHead class="text-xs text-muted-foreground">状态与到期</TableHead>
                  <TableHead class="pr-6 text-right text-xs text-muted-foreground">
                    操作
                  </TableHead>
                </TableRow>
              </TableHeader>

              <TableBody>
                <TableRow v-if="filteredShares.length === 0">
                  <TableCell
                    colspan="6"
                    class="h-32 text-center text-sm text-muted-foreground"
                  >
                    {{ loading ? '正在读取跨号共享码记录...' : '暂无符合筛选条件的跨号共享码' }}
                  </TableCell>
                </TableRow>

                <TableRow
                  v-else
                  v-for="s in filteredShares"
                  :key="s.id"
                  class="h-14"
                  :class="!isShareActive(s) ? 'opacity-60' : ''"
                >
                  <TableCell class="pl-6">
                    <div class="flex items-center gap-1.5">
                      <Badge variant="outline" class="font-mono text-xs">
                        {{ s.code }}
                      </Badge>

                      <Tooltip>
                        <TooltipTrigger as-child>
                          <Button
                            type="button"
                            variant="ghost"
                            size="icon-xs"
                            class="size-6 text-muted-foreground hover:text-foreground"
                            @click="copyIdentifier(s.code, `share-code-${s.id}`, '共享码')"
                          >
                            <Check
                              v-if="copiedKey === `share-code-${s.id}`"
                              class="size-3 text-emerald-500"
                            />
                            <Copy v-else class="size-3" />
                            <span class="sr-only">复制共享码</span>
                          </Button>
                        </TooltipTrigger>
                        <TooltipContent class="font-mono text-xs">
                          复制共享码 {{ s.code }}
                        </TooltipContent>
                      </Tooltip>

                      <Tooltip v-if="s.shareUrl">
                        <TooltipTrigger as-child>
                          <Button
                            type="button"
                            variant="ghost"
                            size="icon-xs"
                            class="size-6 text-muted-foreground hover:text-foreground"
                            @click="copyIdentifier(s.shareUrl, `share-url-${s.id}`, '共享深链接')"
                          >
                            <Check
                              v-if="copiedKey === `share-url-${s.id}`"
                              class="size-3 text-emerald-500"
                            />
                            <Link2 v-else class="size-3" />
                            <span class="sr-only">复制共享深链接</span>
                          </Button>
                        </TooltipTrigger>
                        <TooltipContent class="text-xs">
                          复制 sshmon:// 共享深链接
                        </TooltipContent>
                      </Tooltip>
                    </div>
                    <div
                      v-if="s.note"
                      class="mt-1 max-w-52 truncate text-xs text-muted-foreground"
                    >
                      {{ s.note }}
                    </div>
                  </TableCell>

                  <TableCell>
                    <div class="font-mono text-xs font-medium text-foreground">
                      @{{ s.ownerUsername }}
                    </div>
                    <div class="text-xs text-muted-foreground">
                      节点：{{ s.nodeName }}
                    </div>
                  </TableCell>

                  <TableCell>
                    <div class="flex flex-wrap items-center gap-1.5">
                      <Badge
                        v-if="s.allowHostMetrics"
                        variant="outline"
                        class="text-[11px] font-normal"
                      >
                        实时监控
                      </Badge>
                      <Tooltip v-if="hasSubnetAccess(s.subnetPolicy)">
                        <TooltipTrigger as-child>
                          <Badge
                            variant="outline"
                            class="font-mono text-[11px] font-normal"
                          >
                            {{ getSubnetTagText(s.subnetPolicy) }}
                          </Badge>
                        </TooltipTrigger>
                        <TooltipContent>
                          {{ getSubnetTagDetail(s.subnetPolicy) }}
                        </TooltipContent>
                      </Tooltip>
                      <Badge
                        v-if="s.allowHostPTY"
                        variant="outline"
                        class="text-[11px] font-normal"
                      >
                        PTY 终端
                      </Badge>
                    </div>
                  </TableCell>

                  <TableCell class="font-mono text-xs">
                    <span class="font-medium text-foreground">{{ s.usedCount }}</span>
                    <span class="text-muted-foreground">
                      / {{ s.maxUses === 0 ? '∞' : s.maxUses }}
                    </span>
                  </TableCell>

                  <TableCell>
                    <div class="inline-flex items-center gap-1.5 text-xs">
                      <span
                        class="size-2 rounded-full"
                        :class="isShareActive(s) ? 'bg-emerald-500' : 'bg-muted-foreground/35'"
                      />
                      <span :class="isShareActive(s) ? 'text-foreground' : 'text-muted-foreground'">
                        {{
                          s.revokedAt
                            ? '已吊销'
                            : isExpired(s.expiresAt)
                              ? '已过期'
                              : '生效中'
                        }}
                      </span>
                    </div>
                    <div class="font-mono text-[11px] text-muted-foreground">
                      {{ s.expiresAt ? `到期 ${formatDateTime(s.expiresAt)}` : '长期有效' }}
                    </div>
                  </TableCell>

                  <TableCell class="pr-6 text-right">
                    <DropdownMenu :modal="false">
                      <DropdownMenuTrigger as-child>
                        <Button variant="ghost" size="icon-sm">
                          <MoreHorizontal class="size-4" />
                          <span class="sr-only">共享码管控菜单</span>
                        </Button>
                      </DropdownMenuTrigger>
                      <DropdownMenuContent align="end" class="w-44">
                        <DropdownMenuItem
                          @select="copyIdentifier(s.code, `share-menu-${s.id}`, '共享码')"
                        >
                          <Copy class="size-4" />
                          复制共享码
                        </DropdownMenuItem>
                        <DropdownMenuSeparator />
                        <DropdownMenuItem
                          variant="destructive"
                          :disabled="Boolean(s.revokedAt)"
                          @select="openForceRevokeShare(s)"
                        >
                          <Ban class="size-4" />
                          {{ s.revokedAt ? '共享码已封禁' : '强制吊销共享码' }}
                        </DropdownMenuItem>
                      </DropdownMenuContent>
                    </DropdownMenu>
                  </TableCell>
                </TableRow>
              </TableBody>
            </Table>
            <ScrollBar orientation="horizontal" />
          </ScrollArea>
        </TabsContent>

        <!-- Tab 3: Active & Issued Grants -->
        <TabsContent value="grants" class="mt-0">
          <ScrollArea class="w-full">
            <Table class="tabular-nums">
              <TableHeader>
                <TableRow class="hover:bg-transparent">
                  <TableHead class="pl-6 text-xs text-muted-foreground">
                    授权双方归属
                  </TableHead>
                  <TableHead class="text-xs text-muted-foreground">
                    目标设备与来源码
                  </TableHead>
                  <TableHead class="text-xs text-muted-foreground">
                    票据权限范围
                  </TableHead>
                  <TableHead class="text-xs text-muted-foreground">并发会话</TableHead>
                  <TableHead class="text-xs text-muted-foreground">状态与到期</TableHead>
                  <TableHead class="pr-6 text-right text-xs text-muted-foreground">
                    操作
                  </TableHead>
                </TableRow>
              </TableHeader>

              <TableBody>
                <TableRow v-if="filteredGrants.length === 0">
                  <TableCell
                    colspan="6"
                    class="h-32 text-center text-sm text-muted-foreground"
                  >
                    {{ loading ? '正在读取授权票据链路...' : '暂无符合筛选条件的跨号授权票据' }}
                  </TableCell>
                </TableRow>

                <TableRow
                  v-else
                  v-for="g in filteredGrants"
                  :key="g.id"
                  class="h-14"
                  :class="!isGrantActive(g) ? 'opacity-60' : ''"
                >
                  <TableCell class="pl-6">
                    <div class="inline-flex items-center gap-1.5 font-mono text-xs">
                      <span class="font-medium text-foreground">@{{ g.ownerUsername }}</span>
                      <span class="text-muted-foreground">→</span>
                      <Badge variant="secondary" class="font-mono text-xs font-normal">
                        @{{ g.granteeUsername }}
                      </Badge>
                    </div>
                  </TableCell>

                  <TableCell>
                    <div class="font-medium text-foreground">{{ g.nodeName }}</div>
                    <div class="mt-0.5 flex items-center gap-1 font-mono text-xs text-muted-foreground">
                      <span>{{ g.code }}</span>
                      <Tooltip v-if="g.code">
                        <TooltipTrigger as-child>
                          <Button
                            type="button"
                            variant="ghost"
                            size="icon-xs"
                            class="size-5 text-muted-foreground hover:text-foreground"
                            @click="copyIdentifier(g.code, `grant-code-${g.id}`, '来源共享码')"
                          >
                            <Check
                              v-if="copiedKey === `grant-code-${g.id}`"
                              class="size-2.5 text-emerald-500"
                            />
                            <Copy v-else class="size-2.5" />
                            <span class="sr-only">复制来源共享码</span>
                          </Button>
                        </TooltipTrigger>
                        <TooltipContent class="font-mono text-xs">
                          复制来源共享码 {{ g.code }}
                        </TooltipContent>
                      </Tooltip>
                    </div>
                  </TableCell>

                  <TableCell>
                    <div class="flex flex-wrap items-center gap-1.5">
                      <Badge
                        v-if="g.allowHostMetrics"
                        variant="outline"
                        class="text-[11px] font-normal"
                      >
                        实时监控
                      </Badge>
                      <Tooltip v-if="hasSubnetAccess(g.subnetPolicy)">
                        <TooltipTrigger as-child>
                          <Badge
                            variant="outline"
                            class="font-mono text-[11px] font-normal"
                          >
                            {{ getSubnetTagText(g.subnetPolicy) }}
                          </Badge>
                        </TooltipTrigger>
                        <TooltipContent>
                          {{ getSubnetTagDetail(g.subnetPolicy) }}
                        </TooltipContent>
                      </Tooltip>
                      <Badge
                        v-if="g.allowHostPTY"
                        variant="outline"
                        class="text-[11px] font-normal"
                      >
                        PTY 终端
                      </Badge>
                    </div>
                  </TableCell>

                  <TableCell class="font-mono text-xs">
                    <span class="font-medium text-foreground">{{ g.usedSessions }}</span>
                    <span class="text-muted-foreground">
                      / {{ g.maxSessions === 0 ? '∞' : g.maxSessions }}
                    </span>
                  </TableCell>

                  <TableCell>
                    <div class="inline-flex items-center gap-1.5 text-xs">
                      <span
                        class="size-2 rounded-full"
                        :class="isGrantActive(g) ? 'bg-emerald-500' : 'bg-muted-foreground/35'"
                      />
                      <span :class="isGrantActive(g) ? 'text-foreground' : 'text-muted-foreground'">
                        {{
                          g.revokedAt
                            ? '已吊销'
                            : isExpired(g.expiresAt)
                              ? '已过期'
                              : '生效中'
                        }}
                      </span>
                    </div>
                    <div class="font-mono text-[11px] text-muted-foreground">
                      {{ g.expiresAt ? `到期 ${formatDateTime(g.expiresAt)}` : '长期有效' }}
                    </div>
                  </TableCell>

                  <TableCell class="pr-6 text-right">
                    <DropdownMenu :modal="false">
                      <DropdownMenuTrigger as-child>
                        <Button variant="ghost" size="icon-sm">
                          <MoreHorizontal class="size-4" />
                          <span class="sr-only">授权票据管控菜单</span>
                        </Button>
                      </DropdownMenuTrigger>
                      <DropdownMenuContent align="end" class="w-48">
                        <DropdownMenuItem
                          v-if="g.code"
                          @select="copyIdentifier(g.code, `grant-menu-${g.id}`, '来源共享码')"
                        >
                          <Copy class="size-4" />
                          复制来源共享码
                        </DropdownMenuItem>
                        <DropdownMenuSeparator v-if="g.code" />
                        <DropdownMenuItem
                          variant="destructive"
                          :disabled="Boolean(g.revokedAt) || !g.shareCodeId"
                          @select="openForceRevokeFromGrant(g)"
                        >
                          <Ban class="size-4" />
                          {{ g.revokedAt ? '票据已失效' : '级联吊销源共享码' }}
                        </DropdownMenuItem>
                      </DropdownMenuContent>
                    </DropdownMenu>
                  </TableCell>
                </TableRow>
              </TableBody>
            </Table>
            <ScrollBar orientation="horizontal" />
          </ScrollArea>
        </TabsContent>

        <!-- Footer -->
        <div
          class="flex flex-wrap items-center justify-between gap-2 border-t px-6 py-3 text-xs text-muted-foreground tabular-nums"
        >
          <span>
            全网共计 {{ allNodes.length }} 台设备 · {{ auditSummary.activeShares }}/{{ allShares.length }} 个生效共享码 · {{ auditSummary.activeGrants }}/{{ allGrants.length }} 张生效票据
          </span>
          <span>强制清退或吊销将由控制面即时下发阻断通知</span>
        </div>
      </Tabs>
    </Card>

    <!-- Force-Delete Node AlertDialog -->
    <AlertDialog v-model:open="forceDeleteOpen">
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>
            确认强制清退设备「{{ forceDeleteNodeTarget?.name }}」？
          </AlertDialogTitle>
          <AlertDialogDescription>
            该设备归属于租户 @{{ forceDeleteNodeTarget?.ownerUsername }}。强制清退将立即切断控制面信令与密文中继会话，并同步作废关联的跨号共享授权。
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel :disabled="Boolean(actionBusyId)">取消</AlertDialogCancel>
          <AlertDialogAction
            class="bg-destructive text-white hover:bg-destructive/90"
            :disabled="Boolean(actionBusyId)"
            @click.prevent="confirmForceDeleteNode"
          >
            {{ actionBusyId ? '清退中...' : '确认强制清退' }}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>

    <!-- Force-Revoke Share / Cascade Grants AlertDialog -->
    <AlertDialog v-model:open="forceRevokeOpen">
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>
            确认强制吊销共享码 {{ forceRevokeTarget?.code }}？
          </AlertDialogTitle>
          <AlertDialogDescription>
            该共享码由 @{{ forceRevokeTarget?.ownerUsername }} 为设备「{{ forceRevokeTarget?.nodeName }}」签发<template
              v-if="forceRevokeTarget?.fromGrantGrantee"
            >（关联被授权人 @{{ forceRevokeTarget?.fromGrantGrantee }}）</template>。强制吊销将同步作废该共享码派生的所有跨号票据并立即中断活跃连接。
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel :disabled="Boolean(actionBusyId)">取消</AlertDialogCancel>
          <AlertDialogAction
            class="bg-destructive text-white hover:bg-destructive/90"
            :disabled="Boolean(actionBusyId)"
            @click.prevent="confirmForceRevokeShare"
          >
            {{ actionBusyId ? '吊销中...' : '确认强制吊销' }}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  </div>
</template>
