<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import { ArrowRight, RefreshCw, Settings2, Users } from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { DashboardStats, NodeInfo, ServerSettings, UserInfo } from '@/types/api'
import { formatBytes, formatDateTime } from '@/lib/utils'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from '@/components/ui/card'
import { Progress } from '@/components/ui/progress'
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
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from '@/components/ui/tooltip'

const router = useRouter()

const stats = ref<DashboardStats>({
  totalUsers: 0,
  totalNodes: 0,
  onlineNodes: 0,
  activeShareCodes: 0,
  activeGrants: 0,
  activeRelaySessions: 0,
  relayBytesForwarded: 0,
  natDistribution: {},
})

const settings = ref<ServerSettings | null>(null)
const users = ref<UserInfo[]>([])
const nodes = ref<NodeInfo[]>([])
const nodesLoaded = ref(false)

const loading = ref(false)
const errorMsg = ref('')

async function loadOverview() {
  loading.value = true
  errorMsg.value = ''
  try {
    const [statsRes, settingsRes, usersRes, nodesRes] = await Promise.all([
      api.admin.stats(),
      api.admin.getSettings().catch(() => null),
      api.admin.listUsers().catch(() => [] as UserInfo[]),
      api.admin
        .listNodes()
        .then((list) => {
          nodesLoaded.value = true
          return list
        })
        .catch(() => {
          nodesLoaded.value = false
          return [] as NodeInfo[]
        }),
    ])
    stats.value = statsRes
    settings.value = settingsRes
    users.value = usersRes
    nodes.value = nodesRes
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '获取全网穿透态势数据失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadOverview)

const onlineRate = computed(() => {
  if (stats.value.totalNodes <= 0) return 0
  return Math.round((stats.value.onlineNodes / stats.value.totalNodes) * 100)
})

const natSegments = computed(() => {
  const dist = stats.value.natDistribution ?? {}
  const defs = [
    {
      key: 'public_or_ipv6',
      label: '公网 / IPv6',
      detail: '原生双栈或公网端点直连',
      dotClass: 'bg-emerald-500',
      barClass: 'bg-emerald-500',
      direct: true,
    },
    {
      key: 'easy_cone',
      label: '锥型 NAT (Easy Cone)',
      detail: '标准 UDP 打洞免中继直连',
      dotClass: 'bg-foreground',
      barClass: 'bg-foreground/80',
      direct: true,
    },
    {
      key: 'sequential_symmetric',
      label: '顺序对称 NAT',
      detail: '端口步长预测穿透直连',
      dotClass: 'bg-amber-500',
      barClass: 'bg-amber-500/85',
      direct: true,
    },
    {
      key: 'hard_symmetric',
      label: '严格对称 NAT',
      detail: '随机端口映射，回退 /relay 密文中继',
      dotClass: 'bg-muted-foreground/70',
      barClass: 'bg-muted-foreground/55',
      direct: false,
    },
    {
      key: 'unknown',
      label: '待探测节点',
      detail: '离线或尚未上报双端口 STUN 特征',
      dotClass: 'bg-muted-foreground/30',
      barClass: 'bg-muted-foreground/25',
      direct: false,
    },
  ]

  const sumDist = defs.reduce((acc, item) => acc + (dist[item.key] ?? 0), 0)
  const denom = Math.max(sumDist, stats.value.totalNodes, 1)

  return defs.map((item) => {
    const count = dist[item.key] ?? 0
    const pct =
      sumDist === 0 && stats.value.totalNodes === 0
        ? 0
        : Math.round((count / denom) * 100)
    const widthPct = count > 0 ? Math.max(4, (count / denom) * 100) : 0
    return {
      ...item,
      count,
      pct,
      widthPct,
    }
  })
})

const hasAnyNatData = computed(() => natSegments.value.some((s) => s.count > 0))

const p2pPenetrability = computed(() => {
  const dist = stats.value.natDistribution ?? {}
  const direct =
    (dist.public_or_ipv6 ?? 0) +
    (dist.easy_cone ?? 0) +
    (dist.sequential_symmetric ?? 0)
  const known = direct + (dist.hard_symmetric ?? 0)
  if (known <= 0) return { pct: 0, direct: 0, known: 0 }
  return {
    pct: Math.round((direct / known) * 100),
    direct,
    known,
  }
})

const directPct = computed(() => p2pPenetrability.value.pct)

const stunLabel = computed(() => {
  const p1 = settings.value?.stunPort1 ?? 3478
  const p2 = settings.value?.stunPort2 ?? 3479
  return `:${p1}/:${p2}`
})

const apnsStatus = computed(() => {
  if (!settings.value) {
    return {
      p8Label: '状态同步中',
      summary: '正在读取网关配置',
    }
  }
  const envLabel = settings.value.apnsEnvironment === 'sandbox' ? '沙盒' : '生产'
  if (settings.value.apnsEnabled && settings.value.apnsKeyConfigured) {
    return {
      p8Label: `.p8 已就绪 (${envLabel})`,
      summary: 'APNs 已启用',
    }
  }
  if (settings.value.apnsKeyConfigured) {
    return {
      p8Label: '.p8 已托管 (待启用)',
      summary: 'APNs 待启用',
    }
  }
  return {
    p8Label: '未导入 .p8 密钥',
    summary: 'APNs 未配置',
  }
})

const registrationLabel = computed(() => {
  if (!settings.value) return '策略同步中'
  return settings.value.allowOpenRegistration ? '开放自助注册' : '仅管理员开通'
})

const allGatewaysReady = computed(() => {
  if (!settings.value) return true
  if (settings.value.apnsEnabled && !settings.value.apnsKeyConfigured) return false
  return true
})

const nodeCountByOwner = computed(() => {
  const map: Record<string, { total: number; online: number }> = {}
  for (const n of nodes.value) {
    const entry = map[n.ownerUserId] ?? { total: 0, online: 0 }
    entry.total += 1
    if (n.online) entry.online += 1
    map[n.ownerUserId] = entry
  }
  return map
})

function formatShortCap(kbps: number): string {
  if (!kbps || kbps <= 0) return '不限速'
  if (kbps >= 1024) {
    const mbps = kbps / 1024
    return `${Number.isInteger(mbps) ? mbps : mbps.toFixed(1)} Mbps`
  }
  return `${kbps} Kbps`
}

const topTenants = computed(() => {
  const maxQuotaInFleet = Math.max(
    ...users.value.map((u) => (u.maxNodes > 0 ? u.maxNodes : 20)),
    20,
  )

  return [...users.value]
    .map((u) => {
      const counts = nodeCountByOwner.value[u.id]
      const usedNodes = counts?.total ?? 0
      const onlineNodesCount = counts?.online ?? 0
      const hasLiveCount = nodesLoaded.value && nodes.value.length > 0

      let barPercent = 0
      if (hasLiveCount) {
        barPercent =
          u.maxNodes > 0
            ? Math.min(100, Math.round((usedNodes / u.maxNodes) * 100))
            : Math.min(100, Math.round((usedNodes / maxQuotaInFleet) * 100))
      } else {
        barPercent =
          u.maxNodes > 0
            ? Math.min(100, Math.max(12, Math.round((u.maxNodes / maxQuotaInFleet) * 100)))
            : 100
      }

      const nearCap = hasLiveCount && u.maxNodes > 0 && usedNodes / u.maxNodes >= 0.85

      return {
        user: u,
        usedNodes,
        onlineNodesCount,
        hasLiveCount,
        barPercent,
        nearCap,
        sortScore: hasLiveCount ? usedNodes * 1000 + u.maxNodes : u.maxNodes,
      }
    })
    .sort((a, b) => {
      if (a.user.disabled !== b.user.disabled) return a.user.disabled ? 1 : -1
      return b.sortScore - a.sortScore
    })
    .slice(0, 6)
})
</script>

<template>
  <div class="space-y-6">
    <!-- Tier 1: Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="space-y-1">
        <h1 class="text-2xl font-semibold tracking-tight text-foreground">
          全网穿透态势
        </h1>
        <p class="text-sm text-muted-foreground">
          实时监控多租户组网规模、双端口 STUN 直连打洞效率、密文中继负载与核心网关状态。
        </p>
      </div>

      <div class="flex items-center gap-2">
        <Button variant="outline" size="sm" @click="router.push('/admin/settings')">
          <Settings2 class="size-3.5" />
          网关配置
        </Button>
        <Button size="sm" @click="router.push('/admin/users')">
          <Users class="size-3.5" />
          管理租户配额
        </Button>
      </div>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Tier 2: 4 Uniform SectionCards -->
    <section class="grid grid-cols-1 gap-4 sm:grid-cols-2 xl:grid-cols-4">
      <!-- Card 1: Registered Tenants -->
      <Card class="justify-between gap-2 py-4">
        <CardHeader class="px-5 pb-0">
          <CardDescription class="text-xs font-medium">注册租户总数</CardDescription>
          <CardAction>
            <Badge variant="outline" class="text-[11px] font-normal text-muted-foreground">
              {{ registrationLabel }}
            </Badge>
          </CardAction>
          <CardTitle class="text-2xl font-semibold tracking-tight tabular-nums">
            {{ stats.totalUsers }}
          </CardTitle>
        </CardHeader>
        <CardFooter class="px-5 pt-1 text-xs text-muted-foreground tabular-nums">
          准入模式：{{ registrationLabel }} · 生效票据 {{ stats.activeGrants }} 张
        </CardFooter>
      </Card>

      <!-- Card 2: Online Nodes -->
      <Card class="justify-between gap-2 py-4">
        <CardHeader class="px-5 pb-0">
          <CardDescription class="text-xs font-medium">全网在线节点</CardDescription>
          <CardAction>
            <Badge variant="outline" class="gap-1.5 font-mono text-[11px] tabular-nums">
              <span
                class="size-1.5 rounded-full"
                :class="stats.onlineNodes > 0 ? 'bg-emerald-500' : 'bg-muted-foreground/40'"
              />
              {{ onlineRate }}%
            </Badge>
          </CardAction>
          <CardTitle class="text-2xl font-semibold tracking-tight tabular-nums">
            {{ stats.onlineNodes }}
            <span class="text-base font-normal text-muted-foreground">
              / {{ stats.totalNodes }}
            </span>
          </CardTitle>
        </CardHeader>
        <CardFooter class="px-5 pt-1 text-xs text-muted-foreground tabular-nums">
          设备在线率 {{ onlineRate }}% · 活跃共享码 {{ stats.activeShareCodes }} 个
        </CardFooter>
      </Card>

      <!-- Card 3: Direct P2P Rate -->
      <Card class="justify-between gap-2 py-4">
        <CardHeader class="px-5 pb-0">
          <CardDescription class="text-xs font-medium">免中继 P2P 直连率</CardDescription>
          <CardAction>
            <Badge variant="outline" class="font-mono text-[11px] tabular-nums">
              {{ p2pPenetrability.direct }}/{{ p2pPenetrability.known }} 直连
            </Badge>
          </CardAction>
          <CardTitle class="text-2xl font-semibold tracking-tight tabular-nums">
            {{ directPct }}%
          </CardTitle>
        </CardHeader>
        <CardFooter class="px-5 pt-1 text-xs text-muted-foreground tabular-nums">
          活跃 /relay {{ stats.activeRelaySessions }} 条 · 累计 {{ formatBytes(stats.relayBytesForwarded) }}
        </CardFooter>
      </Card>

      <!-- Card 4: Core Gateway Status -->
      <Card class="justify-between gap-2 py-4">
        <CardHeader class="px-5 pb-0">
          <CardDescription class="text-xs font-medium">核心网关状态</CardDescription>
          <CardAction>
            <Badge variant="outline" class="gap-1.5 text-[11px]">
              <span
                class="size-1.5 rounded-full"
                :class="allGatewaysReady ? 'bg-emerald-500' : 'bg-amber-500'"
              />
              {{ allGatewaysReady ? '正常' : '需关注' }}
            </Badge>
          </CardAction>
          <CardTitle class="text-xl font-semibold tracking-tight">
            WSS / STUN / APNs
          </CardTitle>
        </CardHeader>
        <CardFooter class="px-5 pt-1 text-xs text-muted-foreground tabular-nums">
          STUN {{ stunLabel }} · {{ apnsStatus.p8Label }}
        </CardFooter>
      </Card>
    </section>

    <!-- Tier 3: 2-Column Governance Grid -->
    <section class="grid grid-cols-1 gap-5 lg:grid-cols-12">
      <!-- Left (5 cols): NAT Penetration Distribution -->
      <Card class="lg:col-span-5 flex flex-col justify-between">
        <CardHeader>
          <CardTitle class="text-base font-semibold">NAT 穿透类型分布</CardTitle>
          <CardDescription class="text-xs">
            双端口 STUN 映射特征与端到端打洞直连占比
          </CardDescription>
          <CardAction>
            <Tooltip>
              <TooltipTrigger as-child>
                <Button
                  variant="ghost"
                  size="icon-sm"
                  :disabled="loading"
                  @click="loadOverview"
                >
                  <RefreshCw class="size-3.5" :class="loading ? 'animate-spin' : ''" />
                  <span class="sr-only">刷新态势数据</span>
                </Button>
              </TooltipTrigger>
              <TooltipContent>刷新实时态势</TooltipContent>
            </Tooltip>
          </CardAction>
        </CardHeader>

        <CardContent class="space-y-4">
          <!-- Segmented Spectrum Bar -->
          <div
            v-if="hasAnyNatData"
            class="flex h-2 w-full gap-1 overflow-hidden rounded-full bg-muted/60"
          >
            <template v-for="seg in natSegments" :key="seg.key">
              <div
                v-if="seg.count > 0"
                class="h-full rounded-full transition-all duration-300"
                :class="seg.barClass"
                :style="{ width: `${seg.widthPct}%` }"
                :title="`${seg.label}: ${seg.count} 台 (${seg.pct}%)`"
              />
            </template>
          </div>
          <div v-else class="h-2 w-full rounded-full bg-muted" />

          <!-- Clean Divide-Y NAT Breakdown -->
          <div class="divide-y divide-border">
            <div
              v-for="seg in natSegments"
              :key="seg.key"
              class="flex items-center justify-between gap-3 py-2.5 first:pt-0 last:pb-0"
            >
              <div class="min-w-0 space-y-0.5">
                <div class="flex items-center gap-2">
                  <span class="size-2 shrink-0 rounded-full" :class="seg.dotClass" />
                  <span class="truncate text-sm font-medium text-foreground">
                    {{ seg.label }}
                  </span>
                </div>
                <p class="truncate pl-4 text-xs text-muted-foreground">
                  {{ seg.detail }}
                </p>
              </div>

              <div class="flex shrink-0 items-center gap-2 tabular-nums">
                <span class="w-9 text-right font-mono text-xs text-muted-foreground">
                  {{ seg.pct }}%
                </span>
                <Badge variant="outline" class="min-w-14 justify-center font-mono text-xs tabular-nums">
                  {{ seg.count }} 台
                </Badge>
              </div>
            </div>
          </div>
        </CardContent>

        <CardFooter class="justify-between border-t pt-4 text-xs text-muted-foreground">
          <span class="tabular-nums">
            全网共计 {{ stats.totalNodes }} 台受管设备
          </span>
          <Button variant="ghost" size="xs" @click="router.push('/admin/audit')">
            安全审计日志
            <ArrowRight class="size-3" />
          </Button>
        </CardFooter>
      </Card>

      <!-- Right (7 cols): Top Tenant Quotas Overview -->
      <Card class="lg:col-span-7 flex flex-col justify-between gap-0 py-0 overflow-hidden">
        <CardHeader class="border-b py-5">
          <CardTitle class="text-base font-semibold">重点租户配额概览</CardTitle>
          <CardDescription class="text-xs">
            按节点接入规模与中继令牌桶带宽上限排序的前置租户账号
          </CardDescription>
          <CardAction>
            <Button variant="outline" size="xs" @click="router.push('/admin/users')">
              全部租户
              <ArrowRight class="size-3" />
            </Button>
          </CardAction>
        </CardHeader>

        <CardContent class="flex-1 p-0">
          <ScrollArea class="w-full">
            <Table class="tabular-nums">
              <TableHeader>
                <TableRow class="hover:bg-transparent">
                  <TableHead class="pl-6 text-xs text-muted-foreground">租户账号</TableHead>
                  <TableHead class="text-xs text-muted-foreground">节点配额</TableHead>
                  <TableHead class="text-xs text-muted-foreground">中继带宽上限</TableHead>
                  <TableHead class="pr-6 text-right text-xs text-muted-foreground">状态</TableHead>
                </TableRow>
              </TableHeader>

              <TableBody>
                <template v-if="loading && topTenants.length === 0">
                  <TableRow v-for="idx in 4" :key="idx">
                    <TableCell class="pl-6 py-3.5">
                      <Skeleton class="h-4 w-28" />
                    </TableCell>
                    <TableCell class="py-3.5">
                      <Skeleton class="h-3 w-32" />
                    </TableCell>
                    <TableCell class="py-3.5">
                      <Skeleton class="h-4 w-16" />
                    </TableCell>
                    <TableCell class="pr-6 py-3.5 text-right">
                      <Skeleton class="ml-auto h-4 w-12" />
                    </TableCell>
                  </TableRow>
                </template>

                <TableRow v-else-if="topTenants.length === 0">
                  <TableCell
                    colspan="4"
                    class="h-32 text-center text-sm text-muted-foreground"
                  >
                    暂无租户记录，可前往租户与带宽配额页面创建账号
                  </TableCell>
                </TableRow>

                <TableRow
                  v-else
                  v-for="row in topTenants"
                  :key="row.user.id"
                  class="h-14 cursor-pointer"
                  :class="row.user.disabled ? 'opacity-60' : ''"
                  @click="router.push('/admin/users')"
                >
                  <TableCell class="pl-6">
                    <div class="flex items-center gap-2">
                      <span class="font-medium text-foreground">
                        {{ row.user.username }}
                      </span>
                      <Badge variant="secondary" class="text-[11px] font-normal">
                        {{ row.user.role === 'admin' ? '管理员' : '普通租户' }}
                      </Badge>
                    </div>
                    <div class="mt-0.5 text-xs text-muted-foreground">
                      创建于 {{ formatDateTime(row.user.createdAt) }}
                    </div>
                  </TableCell>

                  <TableCell>
                    <div class="flex items-center gap-2.5">
                      <Progress :model-value="row.barPercent" class="h-1.5 w-20" />
                      <span class="font-mono text-xs text-muted-foreground">
                        <template v-if="row.hasLiveCount">
                          <span class="font-medium text-foreground">{{ row.usedNodes }}</span>
                          <span>
                            / {{ row.user.maxNodes === 0 ? '不限' : `${row.user.maxNodes} 台` }}
                          </span>
                        </template>
                        <template v-else>
                          <span class="font-medium text-foreground">
                            {{ row.user.maxNodes === 0 ? '不限节点' : `${row.user.maxNodes} 台` }}
                          </span>
                        </template>
                      </span>
                    </div>
                  </TableCell>

                  <TableCell class="font-mono text-xs font-medium text-foreground">
                    {{ formatShortCap(row.user.relayKbpsCap) }}
                  </TableCell>

                  <TableCell class="pr-6 text-right">
                    <span class="inline-flex items-center justify-end gap-1.5 text-xs">
                      <span
                        class="size-2 rounded-full"
                        :class="
                          row.user.disabled
                            ? 'bg-muted-foreground/35'
                            : row.nearCap
                              ? 'bg-amber-500'
                              : 'bg-emerald-500'
                        "
                      />
                      <span :class="row.user.disabled ? 'text-muted-foreground' : 'text-foreground'">
                        {{ row.user.disabled ? '已禁用' : '正常' }}
                      </span>
                    </span>
                  </TableCell>
                </TableRow>
              </TableBody>
            </Table>
            <ScrollBar orientation="horizontal" />
          </ScrollArea>
        </CardContent>

        <CardFooter class="justify-between border-t py-3.5 text-xs text-muted-foreground">
          <span>P2P 直连流量不计入中继带宽限速配额</span>
          <Button
            variant="link"
            size="xs"
            class="h-auto px-0"
            @click="router.push('/admin/users')"
          >
            管理全部租户与带宽配额
            <ArrowRight class="size-3" />
          </Button>
        </CardFooter>
      </Card>
    </section>
  </div>
</template>
