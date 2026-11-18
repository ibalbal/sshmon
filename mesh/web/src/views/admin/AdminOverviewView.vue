<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Activity,
  ArrowUpDown,
  Network,
  RefreshCw,
  Share2,
  ShieldCheck,
  Users,
  Zap,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { DashboardStats } from '@/types/api'
import { formatBytes } from '@/lib/utils'
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card'
import { Button } from '@/components/ui/button'
import { Badge } from '@/components/ui/badge'
import { Alert, AlertDescription } from '@/components/ui/alert'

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

const loading = ref(false)
const errorMsg = ref('')

async function loadStats() {
  loading.value = true
  errorMsg.value = ''
  try {
    stats.value = await api.admin.stats()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '获取运营统计数据失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadStats)

const natRows = computed(() => {
  const dist = stats.value.natDistribution ?? {}
  const items = [
    {
      key: 'public_or_ipv6',
      label: '公网 IP / 原生 IPv6',
      sublabel: '零开销端到端 QUIC 直连',
      barClass: 'bg-emerald-500',
      badgeVariant: 'success' as const,
      p2p: true,
    },
    {
      key: 'easy_cone',
      label: '锥型 Easy NAT · 可直连',
      sublabel: '标准双端 UDP 打洞穿透直连',
      barClass: 'bg-teal-400',
      badgeVariant: 'success' as const,
      p2p: true,
    },
    {
      key: 'sequential_symmetric',
      label: '顺序对称 NAT',
      sublabel: '端口步长 (Stride) 预测并发打洞穿透',
      barClass: 'bg-amber-400',
      badgeVariant: 'warning' as const,
      p2p: true,
    },
    {
      key: 'hard_symmetric',
      label: '严格对称 NAT · 走中继',
      sublabel: '随机端口分配，自动回退零知识加密中继',
      barClass: 'bg-rose-500',
      badgeVariant: 'destructive' as const,
      p2p: false,
    },
    {
      key: 'unknown',
      label: '待探测 / 离线未知',
      sublabel: '尚未上报双端口 STUN 映射特征',
      barClass: 'bg-slate-400 dark:bg-slate-600',
      badgeVariant: 'secondary' as const,
      p2p: false,
    },
  ]

  const totalCount = items.reduce((acc, item) => acc + (dist[item.key] ?? 0), 0)
  const denominator = Math.max(totalCount, stats.value.totalNodes, 1)

  return items.map((item) => {
    const count = dist[item.key] ?? 0
    const pct = totalCount === 0 && stats.value.totalNodes === 0 ? 0 : Math.round((count / denominator) * 100)
    return {
      ...item,
      count,
      pct,
    }
  })
})

const p2pPenetrability = computed(() => {
  const dist = stats.value.natDistribution ?? {}
  const direct =
    (dist.public_or_ipv6 ?? 0) + (dist.easy_cone ?? 0) + (dist.sequential_symmetric ?? 0)
  const known = direct + (dist.hard_symmetric ?? 0)
  if (known <= 0) return { pct: 0, direct, known: 0 }
  return {
    pct: Math.round((direct / known) * 100),
    direct,
    known,
  }
})

const onlineRate = computed(() => {
  if (stats.value.totalNodes <= 0) return 0
  return Math.round((stats.value.onlineNodes / stats.value.totalNodes) * 100)
})
</script>

<template>
  <div class="space-y-6">
    <!-- Header Bar -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div>
        <h2 class="text-lg font-semibold tracking-tight">全网组网与中继运行态势</h2>
        <p class="text-xs text-muted-foreground mt-0.5">
          实时监控全平台注册用户、设备在线率、跨账号授权规模与 STUN/Relay 穿透效率
        </p>
      </div>
      <Button variant="outline" size="sm" :disabled="loading" @click="loadStats">
        <RefreshCw class="h-3.5 w-3.5" :class="loading ? 'animate-spin' : ''" />
        刷新实时指标
      </Button>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Primary 4 KPI Cards -->
    <div class="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">注册用户总数</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight">{{ stats.totalUsers }}</p>
            <p class="mt-1 text-xs text-muted-foreground">包含管理员与独立租户账号</p>
          </div>
          <div class="flex h-11 w-11 items-center justify-center rounded-xl bg-primary/12 text-primary">
            <Users class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>

      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">在线 / 总注册节点</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight text-emerald-500">
              {{ stats.onlineNodes }}
              <span class="text-sm font-normal text-muted-foreground">/ {{ stats.totalNodes }}</span>
            </p>
            <p class="mt-1 text-xs text-muted-foreground">全网设备实时在线率 {{ onlineRate }}%</p>
          </div>
          <div class="flex h-11 w-11 items-center justify-center rounded-xl bg-emerald-500/12 text-emerald-500">
            <Activity class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>

      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">活跃共享码 / 有效授权</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight">
              {{ stats.activeShareCodes }}
              <span class="text-sm font-normal text-muted-foreground">码 · {{ stats.activeGrants }} 授权</span>
            </p>
            <p class="mt-1 text-xs text-muted-foreground">跨账号 Ed25519 票据授权统计</p>
          </div>
          <div class="flex h-11 w-11 items-center justify-center rounded-xl bg-amber-500/12 text-amber-500">
            <Share2 class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>

      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">活跃中继会话 / 累计转发</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight">
              {{ formatBytes(stats.relayBytesForwarded) }}
            </p>
            <p class="mt-1 text-xs text-muted-foreground">
              当前中继通道：<span class="font-semibold text-foreground">{{ stats.activeRelaySessions }}</span> 个
            </p>
          </div>
          <div class="flex h-11 w-11 items-center justify-center rounded-xl bg-sky-500/12 text-sky-500">
            <ArrowUpDown class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>
    </div>

    <!-- NAT Distribution & Penetrability Visualization -->
    <div class="grid gap-6 lg:grid-cols-12">
      <Card class="lg:col-span-8">
        <CardHeader class="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
          <div>
            <CardTitle class="flex items-center gap-2">
              <Network class="h-4 w-4 text-primary" />
              全网节点 NAT 拓扑分布与 P2P 穿透性
            </CardTitle>
            <CardDescription class="mt-1">
              基于双端口 STUN (RFC 5389) 自动识别各节点公网映射特征，评估直连打洞成功率
            </CardDescription>
          </div>
          <Badge variant="success" class="self-start sm:self-auto px-2.5 py-1">
            <Zap class="h-3.5 w-3.5" />
            已探测节点 P2P 可穿透率 {{ p2pPenetrability.pct }}%
          </Badge>
        </CardHeader>

        <CardContent class="space-y-4">
          <div v-for="row in natRows" :key="row.key" class="space-y-1.5">
            <div class="flex items-center justify-between text-xs">
              <div class="flex items-center gap-2">
                <span class="font-medium text-foreground">{{ row.label }}</span>
                <span class="hidden sm:inline text-muted-foreground">— {{ row.sublabel }}</span>
              </div>
              <div class="flex items-center gap-2 font-mono">
                <span class="font-semibold text-foreground">{{ row.count }} 台</span>
                <span class="w-10 text-right text-muted-foreground">{{ row.pct }}%</span>
              </div>
            </div>
            <div class="h-2.5 w-full overflow-hidden rounded-full bg-muted">
              <div
                class="h-full rounded-full transition-all duration-500"
                :class="row.barClass"
                :style="{ width: `${Math.max(row.count > 0 ? 4 : 0, row.pct)}%` }"
              />
            </div>
          </div>
        </CardContent>
      </Card>

      <!-- Security & Architecture Status Side Card -->
      <Card class="lg:col-span-4 flex flex-col justify-between">
        <CardHeader>
          <CardTitle class="flex items-center gap-2">
            <ShieldCheck class="h-4 w-4 text-primary" />
            零知识中继与安全架构摘要
          </CardTitle>
          <CardDescription>
            服务端仅负责信令撮合、票据签发与密文数据报转发
          </CardDescription>
        </CardHeader>

        <CardContent class="space-y-3.5 text-xs">
          <div class="rounded-lg border border-border bg-muted/40 p-3.5 space-y-1">
            <div class="font-semibold text-foreground">P2P 直连优先，中继零解密兜底</div>
            <p class="text-muted-foreground leading-relaxed">
              已探测 {{ p2pPenetrability.known }} 台节点中有
              <span class="font-semibold text-emerald-500">{{ p2pPenetrability.direct }} 台</span>
              具备端到端 UDP/QUIC 打洞直连条件，不消耗服务器带宽。
            </p>
          </div>

          <div class="rounded-lg border border-border bg-muted/40 p-3.5 space-y-1">
            <div class="font-semibold text-foreground">租户级令牌桶带宽限速</div>
            <p class="text-muted-foreground leading-relaxed">
              回退至 <code class="font-mono">/relay</code> 的加密 QUIC 数据报严格按用户
              <code class="font-mono">relayKbpsCap</code> 配额限流，保障多租户公平调度。
            </p>
          </div>

          <div class="rounded-lg border border-border bg-muted/40 p-3.5 space-y-1">
            <div class="font-semibold text-foreground">实时信令吊销广播</div>
            <p class="text-muted-foreground leading-relaxed">
              管理员或节点所有者撤销共享码后，服务端立即向相关在线节点推送
              <code class="font-mono">grant_revoked</code> 强制切断会话。
            </p>
          </div>
        </CardContent>
      </Card>
    </div>
  </div>
</template>
