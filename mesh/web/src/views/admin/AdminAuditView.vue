<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Ban,
  MoreHorizontal,
  RefreshCw,
  Search,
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

function getPrimaryEndpoint(node: NodeInfo): string {
  const first = node.endpoints?.[0]?.addr
  if (first) return first
  const lan = node.lanSubnets?.[0]
  if (lan) return lan
  return '无上报端点'
}

function matchesNodeQuery(node: NodeInfo, q: string): boolean {
  if (!q) return true
  const endpointHit = (node.endpoints ?? []).some((ep) => ep.addr.toLowerCase().includes(q))
  const subnetHit = (node.lanSubnets ?? []).some((sn) => sn.toLowerCase().includes(q))
  const ruleHit = (node.subnetPolicy?.allowedRules ?? []).some((r) => r.toLowerCase().includes(q))
  return (
    node.name.toLowerCase().includes(q) ||
    node.hostname.toLowerCase().includes(q) ||
    node.ownerUsername.toLowerCase().includes(q) ||
    node.osType.toLowerCase().includes(q) ||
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

function hasSubnetAccess(policy?: SubnetPolicy | null, actAsConnector = true): boolean {
  return Boolean(actAsConnector && policy && policy.mode !== 'none')
}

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
          跨租户审阅全网注册设备、子网与终端暴露边界、跨号共享码及已签发的 Ed25519 授权票据。
        </p>
      </div>

      <Button variant="outline" size="sm" :disabled="loading" @click="loadAuditData">
        <RefreshCw class="size-3.5" :class="loading ? 'animate-spin' : ''" />
        刷新
      </Button>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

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

          <div class="relative w-full lg:w-72">
            <Search
              class="pointer-events-none absolute left-2.5 top-1/2 size-3.5 -translate-y-1/2 text-muted-foreground"
            />
            <Input
              v-model="searchQuery"
              placeholder="检索租户、节点、共享码或网段..."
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
                    设备标识与候选端点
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
                    <TableCell class="pl-6 py-4"><Skeleton class="h-4 w-40" /></TableCell>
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
                  class="h-14"
                >
                  <TableCell class="pl-6">
                    <div class="flex items-center gap-2.5">
                      <span
                        class="size-2 shrink-0 rounded-full"
                        :class="node.online ? 'bg-emerald-500' : 'bg-muted-foreground/35'"
                      />
                      <div class="min-w-0">
                        <div class="truncate font-medium text-foreground">
                          {{ node.name }}
                        </div>
                        <div class="truncate font-mono text-xs text-muted-foreground">
                          {{ node.hostname || node.id.slice(0, 10) }} · {{ getPrimaryEndpoint(node) }}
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
                      <DropdownMenuContent align="end" class="w-40">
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
                    <Badge variant="outline" class="font-mono text-xs">
                      {{ s.code }}
                    </Badge>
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
                    <div class="font-mono text-xs text-muted-foreground">{{ g.code }}</div>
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
            全网共计 {{ allNodes.length }} 台设备 · {{ allShares.length }} 个共享码 · {{ allGrants.length }} 张授权票据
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
