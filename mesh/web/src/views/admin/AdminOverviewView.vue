<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import {
  ArrowRight,
  CheckCircle2,
  RefreshCw,
  Settings2,
  ShieldCheck,
  Users,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { DashboardStats, NodeInfo, ServerSettings, UserInfo } from '@/types/api'
import { formatBytes, formatDateTime } from '@/lib/utils'
import { Alert, AlertDescription } from '@/components/ui/alert'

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
const bottomTab = ref<'tenants' | 'nat'>('tenants')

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
    errorMsg.value = err instanceof Error ? err.message : '获取全网运营态势数据失败'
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
      label: '公网 IPv6',
      detail: '原生双栈或公网端点直连',
      swatchClass: 'bg-emerald-500',
      barClass: 'bg-emerald-500',
      direct: true,
    },
    {
      key: 'easy_cone',
      label: 'Easy Cone',
      detail: '锥型 NAT 标准 UDP 打洞直连',
      swatchClass: 'bg-teal-500 dark:bg-teal-400',
      barClass: 'bg-teal-500 dark:bg-teal-400',
      direct: true,
    },
    {
      key: 'sequential_symmetric',
      label: '步长预测',
      detail: '顺序对称 NAT 端口步长预测穿透',
      swatchClass: 'bg-amber-500 dark:bg-amber-400',
      barClass: 'bg-amber-500 dark:bg-amber-400',
      direct: true,
    },
    {
      key: 'hard_symmetric',
      label: '对称型 NAT',
      detail: '随机端口映射，回退 /relay 密文中继',
      swatchClass: 'bg-rose-500 dark:bg-rose-400',
      barClass: 'bg-rose-500 dark:bg-rose-400',
      direct: false,
    },
    {
      key: 'unknown',
      label: '未探测',
      detail: '离线或尚未上报双端口 STUN 特征',
      swatchClass: 'bg-slate-300 dark:bg-slate-600',
      barClass: 'bg-slate-300 dark:bg-slate-600',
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

const stunLabel = computed(() => {
  const p1 = settings.value?.stunPort1 ?? 3478
  const p2 = settings.value?.stunPort2 ?? 3479
  return `:${p1} / :${p2}`
})

const apnsStatus = computed(() => {
  if (!settings.value) {
    return {
      text: '读取中',
      sub: '同步网关状态',
      healthy: true,
    }
  }
  const envLabel = settings.value.apnsEnvironment === 'sandbox' ? 'Sandbox' : 'Production'
  if (settings.value.apnsEnabled && settings.value.apnsKeyConfigured) {
    return {
      text: `${envLabel} · .p8 已就绪`,
      sub: '7×24 实时告警推送',
      healthy: true,
    }
  }
  if (settings.value.apnsKeyConfigured) {
    return {
      text: `${envLabel} · 待启用`,
      sub: '已托管 .p8 密钥',
      healthy: true,
    }
  }
  return {
    text: '未配置 .p8',
    sub: '仅本地与轮询通知',
    healthy: !settings.value.apnsEnabled,
  }
})

const registrationLabel = computed(() => {
  if (!settings.value) return '策略同步中'
  return settings.value.allowOpenRegistration ? '允许自助注册' : '仅管理员开通'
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
    .slice(0, 5)
})
</script>

<template>
  <div class="space-y-4">
    <!-- Editorial Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
      <div>
        <h1 class="text-[21px] font-bold tracking-[-0.025em] text-slate-900 dark:text-slate-50">
          全网穿透态势与运营总览
        </h1>
        <p class="mt-0.5 text-[12.5px] text-slate-500 dark:text-slate-400">
          实时监控多租户组网规模、双端口 STUN 打洞直连效率、加密中继转发负载与核心网关健康度。
        </p>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          :disabled="loading"
          @click="loadOverview"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#141820] px-3 text-[12.5px] font-medium text-slate-700 dark:text-slate-200 transition-colors hover:bg-slate-50 dark:hover:bg-[#1A202C] disabled:opacity-50 whitespace-nowrap"
          title="刷新实时运营指标"
        >
          <RefreshCw class="h-3.5 w-3.5" :class="loading ? 'animate-spin' : ''" />
          <span>刷新</span>
        </button>

        <button
          type="button"
          @click="router.push('/admin/settings')"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#141820] px-3.5 text-[12.5px] font-semibold text-slate-900 dark:text-slate-100 shadow-[0_1px_2px_rgba(15,23,42,0.03)] dark:shadow-none transition-colors hover:bg-slate-50 dark:hover:bg-[#1A202C] whitespace-nowrap"
        >
          <Settings2 class="h-3.5 w-3.5 text-slate-500 dark:text-slate-400" />
          <span>系统网关设置</span>
        </button>

        <button
          type="button"
          @click="router.push('/admin/users')"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900 dark:border-slate-100 bg-slate-900 dark:bg-slate-100 px-3.5 text-[12.5px] font-semibold text-white dark:text-[#090B0E] shadow-[0_1px_2px_rgba(15,23,42,0.14)] dark:shadow-none transition-colors hover:bg-slate-800 dark:hover:bg-white whitespace-nowrap"
        >
          <Users class="h-3.5 w-3.5" />
          <span>管理租户配额</span>
        </button>
      </div>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- 12-Column Asymmetric Bento Grid (4 + 5 + 3) -->
    <section class="grid grid-cols-1 gap-3.5 lg:grid-cols-12">
      <!-- Span 4: Multi-Tenant Scale Overview -->
      <div
        class="lg:col-span-4 flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] p-4 shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
      >
        <div>
          <div class="flex items-center justify-between gap-2">
            <span class="text-[12.5px] font-semibold text-slate-600 dark:text-slate-300">
              多租户规模概览
            </span>
            <span
              class="inline-flex items-center gap-1 rounded-full border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-2 py-0.5 text-[11px] font-semibold text-emerald-700 dark:text-emerald-400 tabular-nums"
            >
              设备在线 {{ onlineRate }}%
            </span>
          </div>

          <div class="mt-3.5 grid grid-cols-3 gap-2.5 py-1 tabular-nums">
            <div>
              <div class="text-[24px] font-bold leading-none tracking-[-0.03em] text-slate-900 dark:text-slate-50">
                {{ stats.totalUsers }}
              </div>
              <div class="mt-1.5 text-[11px] text-slate-500 dark:text-slate-400">注册租户</div>
            </div>

            <div class="border-l border-[#EEF1F5] dark:border-white/[0.06] pl-2.5">
              <div class="text-[24px] font-bold leading-none tracking-[-0.03em] text-slate-900 dark:text-slate-50">
                <span>{{ stats.onlineNodes }}</span>
                <span class="ml-0.5 text-[13px] font-medium text-slate-400 dark:text-slate-500">
                  /{{ stats.totalNodes }}
                </span>
              </div>
              <div class="mt-1.5 text-[11px] text-slate-500 dark:text-slate-400">在线/总组网设备</div>
            </div>

            <div class="border-l border-[#EEF1F5] dark:border-white/[0.06] pl-2.5">
              <div class="text-[24px] font-bold leading-none tracking-[-0.03em] text-slate-900 dark:text-slate-50">
                {{ stats.activeGrants }}
              </div>
              <div class="mt-1.5 text-[11px] text-slate-500 dark:text-slate-400">活跃共享票据</div>
            </div>
          </div>
        </div>

        <div
          class="mt-3.5 flex items-center justify-between gap-2 border-t border-[#EEF1F5] dark:border-white/[0.06] pt-2.5 text-[11.5px] text-slate-500 dark:text-slate-400 tabular-nums"
        >
          <span>
            活跃共享码:
            <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
              {{ stats.activeShareCodes }}
            </strong>
            个
          </span>
          <span class="truncate">
            准入策略:
            <strong class="font-semibold text-slate-800 dark:text-slate-200">
              {{ registrationLabel }}
            </strong>
          </span>
        </div>
      </div>

      <!-- Span 5: NAT Penetrability Spectrum & Relay Load -->
      <div
        class="lg:col-span-5 flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] p-4 shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
      >
        <div>
          <div class="flex items-center justify-between gap-2">
            <span class="text-[12.5px] font-semibold text-slate-600 dark:text-slate-300">
              NAT 穿透光谱与中继负载
            </span>
            <span
              class="inline-flex items-center gap-1 rounded-full border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-2 py-0.5 font-mono text-[11px] font-semibold text-emerald-700 dark:text-emerald-400 tabular-nums"
            >
              {{ p2pPenetrability.pct }}% 免中继 P2P
            </span>
          </div>

          <!-- Multi-Segment Horizontal NAT Spectrum Bar -->
          <div
            v-if="hasAnyNatData"
            class="mt-3 flex h-[9px] w-full gap-[3px] overflow-hidden rounded-[4px]"
          >
            <template v-for="seg in natSegments" :key="seg.key">
              <div
                v-if="seg.count > 0"
                class="h-full rounded-[2.5px] transition-all duration-300"
                :class="seg.barClass"
                :style="{ width: `${seg.widthPct}%` }"
                :title="`${seg.label}: ${seg.count} 台 (${seg.pct}%)`"
              />
            </template>
          </div>
          <div
            v-else
            class="mt-3 flex h-[9px] w-full overflow-hidden rounded-[4px] bg-slate-100 dark:bg-white/[0.06]"
          />

          <!-- 2-Row Tabular Legend -->
          <div class="mt-3 grid grid-cols-2 gap-x-4 gap-y-1.5 text-[11.5px] sm:grid-cols-3 tabular-nums">
            <div
              v-for="seg in natSegments"
              :key="seg.key"
              class="flex items-center justify-between gap-1.5"
            >
              <span class="flex items-center gap-1.5 truncate text-slate-600 dark:text-slate-300">
                <span class="h-2 w-2 shrink-0 rounded-[2px]" :class="seg.swatchClass" />
                <span class="truncate">{{ seg.label }}</span>
              </span>
              <span class="font-mono text-[11px] font-semibold text-slate-900 dark:text-slate-100">
                {{ seg.count }}
              </span>
            </div>
          </div>
        </div>

        <div
          class="mt-3.5 flex flex-wrap items-center justify-between gap-2 border-t border-[#EEF1F5] dark:border-white/[0.06] pt-2.5 text-[11.5px] text-slate-500 dark:text-slate-400 tabular-nums"
        >
          <span>
            活跃 <code class="font-mono text-[11px]">/relay</code> 会话:
            <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
              {{ stats.activeRelaySessions }}
            </strong>
            条
          </span>
          <span>
            累计密文转发:
            <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
              {{ formatBytes(stats.relayBytesForwarded) }}
            </strong>
          </span>
        </div>
      </div>

      <!-- Span 3: Core Gateway Health -->
      <div
        class="lg:col-span-3 flex flex-col justify-between rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] p-4 shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
      >
        <div class="flex items-center justify-between gap-2">
          <span class="text-[12.5px] font-semibold text-slate-600 dark:text-slate-300">
            核心服务健康度
          </span>
          <span
            class="inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[11px] font-semibold"
            :class="
              allGatewaysReady
                ? 'border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 text-emerald-700 dark:text-emerald-400'
                : 'border border-amber-500/25 bg-amber-50 dark:bg-amber-500/12 text-amber-700 dark:text-amber-400'
            "
          >
            {{ allGatewaysReady ? '全部就绪' : '需关注' }}
          </span>
        </div>

        <div class="mt-2.5 space-y-1.5 tabular-nums">
          <div
            class="flex items-center justify-between gap-2 rounded-[7px] bg-slate-50 dark:bg-[#0B0E13] border border-slate-900/[0.04] dark:border-white/[0.05] px-2.5 py-1.5 text-[11.5px]"
          >
            <span class="text-slate-600 dark:text-slate-300 truncate">WSS 控制面信令</span>
            <strong class="font-mono text-[11px] font-semibold text-emerald-600 dark:text-emerald-400 shrink-0">
              ● 正常
            </strong>
          </div>

          <div
            class="flex items-center justify-between gap-2 rounded-[7px] bg-slate-50 dark:bg-[#0B0E13] border border-slate-900/[0.04] dark:border-white/[0.05] px-2.5 py-1.5 text-[11.5px]"
          >
            <span class="text-slate-600 dark:text-slate-300 truncate">STUN 双端口探测</span>
            <strong class="font-mono text-[11px] font-semibold text-emerald-600 dark:text-emerald-400 shrink-0">
              {{ stunLabel }}
            </strong>
          </div>

          <div
            class="flex items-center justify-between gap-2 rounded-[7px] bg-slate-50 dark:bg-[#0B0E13] border border-slate-900/[0.04] dark:border-white/[0.05] px-2.5 py-1.5 text-[11.5px]"
          >
            <span class="text-slate-600 dark:text-slate-300 truncate">APNs 推送</span>
            <strong
              class="font-mono text-[11px] font-semibold shrink-0"
              :class="
                settings?.apnsKeyConfigured
                  ? 'text-emerald-600 dark:text-emerald-400'
                  : 'text-slate-500 dark:text-slate-400'
              "
            >
              {{ apnsStatus.text }}
            </strong>
          </div>

          <div
            class="flex items-center justify-between gap-2 rounded-[7px] bg-slate-50 dark:bg-[#0B0E13] border border-slate-900/[0.04] dark:border-white/[0.05] px-2.5 py-1.5 text-[11.5px]"
          >
            <span class="text-slate-600 dark:text-slate-300 truncate">开放注册策略</span>
            <strong
              class="text-[11px] font-semibold shrink-0"
              :class="
                settings?.allowOpenRegistration
                  ? 'text-amber-600 dark:text-amber-400'
                  : 'text-slate-800 dark:text-slate-200'
              "
            >
              {{ registrationLabel }}
            </strong>
          </div>
        </div>
      </div>
    </section>

    <!-- Bottom Quick-Governance Summary Table -->
    <section
      class="overflow-hidden rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
    >
      <!-- Integrated Concentric Toolbar -->
      <div
        class="flex flex-col gap-2.5 border-b border-[#EEF1F5] dark:border-white/[0.06] px-4 py-2.5 sm:flex-row sm:items-center sm:justify-between"
      >
        <div
          class="inline-flex self-start items-center gap-0.5 rounded-[8px] bg-slate-100 dark:bg-[#0B0E13] border border-transparent dark:border-white/[0.06] p-[3px] tabular-nums"
        >
          <button
            type="button"
            @click="bottomTab = 'tenants'"
            class="inline-flex items-center gap-1.5 rounded-[5px] px-2.5 py-[4.5px] text-[12px] transition-all whitespace-nowrap"
            :class="
              bottomTab === 'tenants'
                ? 'bg-white dark:bg-[#1E2430] font-semibold text-slate-900 dark:text-slate-50 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:shadow-none'
                : 'font-medium text-slate-600 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-200'
            "
          >
            <span>重点租户配额概览</span>
            <span class="font-mono text-[10.5px] text-slate-400 dark:text-slate-500">
              {{ topTenants.length }}
            </span>
          </button>

          <button
            type="button"
            @click="bottomTab = 'nat'"
            class="inline-flex items-center gap-1.5 rounded-[5px] px-2.5 py-[4.5px] text-[12px] transition-all whitespace-nowrap"
            :class="
              bottomTab === 'nat'
                ? 'bg-white dark:bg-[#1E2430] font-semibold text-slate-900 dark:text-slate-50 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:shadow-none'
                : 'font-medium text-slate-600 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-200'
            "
          >
            <span>NAT 穿透光谱明细</span>
            <span class="font-mono text-[10.5px] text-slate-400 dark:text-slate-500">5</span>
          </button>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <button
            type="button"
            @click="router.push('/admin/audit')"
            class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-slate-900/[0.11] dark:border-white/[0.11] bg-white dark:bg-[#181E29] px-2.5 text-[12px] font-medium text-slate-700 dark:text-slate-200 transition-colors hover:bg-slate-50 dark:hover:bg-[#202736] whitespace-nowrap"
          >
            <ShieldCheck class="h-3.5 w-3.5 text-slate-500 dark:text-slate-400" />
            <span>全网设备与共享审计</span>
            <ArrowRight class="h-3 w-3 text-slate-400" />
          </button>

          <button
            type="button"
            @click="router.push('/admin/users')"
            class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-slate-900/[0.11] dark:border-white/[0.11] bg-white dark:bg-[#181E29] px-2.5 text-[12px] font-medium text-slate-700 dark:text-slate-200 transition-colors hover:bg-slate-50 dark:hover:bg-[#202736] whitespace-nowrap"
          >
            <span>全部租户目录</span>
            <ArrowRight class="h-3 w-3 text-slate-400" />
          </button>
        </div>
      </div>

      <!-- Tab 1: Top 5 Tenants by Node Usage / Quota -->
      <div v-if="bottomTab === 'tenants'" class="overflow-x-auto">
        <table class="w-full border-collapse tabular-nums">
          <thead>
            <tr class="h-9 border-b border-[#EEF1F5] dark:border-white/[0.06] bg-[#FAFBFD] dark:bg-white/[0.02]">
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                租户账号与角色
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                节点配额容量
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                中继令牌桶限速
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                账号状态
              </th>
              <th class="px-4 text-right text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                治理操作
              </th>
            </tr>
          </thead>

          <tbody>
            <tr v-if="topTenants.length === 0">
              <td
                colspan="5"
                class="px-4 py-10 text-center text-[12.5px] text-slate-500 dark:text-slate-400"
              >
                {{ loading ? '正在同步租户配额快照...' : '暂无租户记录，可前往租户与带宽配额页面创建账号' }}
              </td>
            </tr>

            <tr
              v-for="row in topTenants"
              :key="row.user.id"
              class="h-[56px] border-b border-[#EEF1F5] dark:border-white/[0.06] last:border-b-0 transition-colors hover:bg-slate-50/70 dark:hover:bg-white/[0.015]"
              :class="row.user.disabled ? 'opacity-65' : ''"
            >
              <td class="px-4 py-2.5 align-middle">
                <div class="flex items-center gap-2">
                  <strong class="text-[13.5px] font-semibold text-slate-900 dark:text-slate-100">
                    {{ row.user.username }}
                  </strong>
                  <span
                    v-if="row.user.role === 'admin'"
                    class="rounded-[5px] bg-slate-900 dark:bg-emerald-500/18 dark:border dark:border-emerald-400/30 px-1.5 py-0.5 text-[10.5px] font-semibold text-white dark:text-emerald-300"
                  >
                    管理员
                  </span>
                  <span
                    v-else
                    class="rounded-[5px] bg-slate-100 dark:bg-white/[0.07] px-1.5 py-0.5 text-[10.5px] font-medium text-slate-600 dark:text-slate-300"
                  >
                    普通租户
                  </span>
                </div>
                <div class="mt-0.5 text-[11.5px] text-slate-500 dark:text-slate-400">
                  创建于 {{ formatDateTime(row.user.createdAt) }}
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="flex items-center gap-2.5">
                  <span
                    class="inline-block h-1.5 w-24 shrink-0 overflow-hidden rounded-full bg-slate-100 dark:bg-white/[0.08]"
                  >
                    <span
                      class="block h-full rounded-full transition-all"
                      :class="
                        row.nearCap
                          ? 'bg-amber-500 dark:bg-amber-400'
                          : 'bg-slate-900 dark:bg-emerald-400'
                      "
                      :style="{ width: `${row.barPercent}%` }"
                    />
                  </span>

                  <span class="font-mono text-[12.5px] text-slate-700 dark:text-slate-200 whitespace-nowrap">
                    <template v-if="row.hasLiveCount">
                      <strong
                        :class="
                          row.nearCap
                            ? 'text-amber-600 dark:text-amber-400'
                            : 'text-slate-900 dark:text-slate-50'
                        "
                      >
                        {{ row.usedNodes }}
                      </strong>
                      <span class="text-slate-400 dark:text-slate-500">
                        / {{ row.user.maxNodes === 0 ? '∞' : `${row.user.maxNodes} 台` }}
                      </span>
                    </template>
                    <template v-else>
                      <strong class="text-slate-900 dark:text-slate-50">
                        {{ row.user.maxNodes === 0 ? '不限节点' : `${row.user.maxNodes} 台` }}
                      </strong>
                    </template>
                  </span>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle font-mono text-[12.5px] font-semibold text-slate-900 dark:text-slate-100 whitespace-nowrap">
                {{ formatShortCap(row.user.relayKbpsCap) }}
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <span
                  v-if="!row.user.disabled"
                  class="text-[12.5px] font-semibold text-emerald-600 dark:text-emerald-400"
                >
                  ● 正常
                </span>
                <span v-else class="text-[12.5px] font-medium text-slate-400 dark:text-slate-500">
                  ○ 已禁用
                </span>
              </td>

              <td class="px-4 py-2.5 text-right align-middle whitespace-nowrap">
                <button
                  type="button"
                  @click="router.push('/admin/users')"
                  class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#181E29] px-2.5 text-[12px] font-medium text-slate-900 dark:text-slate-100 transition-colors hover:bg-slate-50 dark:hover:bg-[#202736] whitespace-nowrap"
                >
                  <span>调整配额</span>
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <!-- Tab 2: NAT Breakdown Details -->
      <div v-else class="overflow-x-auto">
        <table class="w-full border-collapse tabular-nums">
          <thead>
            <tr class="h-9 border-b border-[#EEF1F5] dark:border-white/[0.06] bg-[#FAFBFD] dark:bg-white/[0.02]">
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                STUN 映射分类
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                传输机制说明
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                链路归类
              </th>
              <th class="px-4 text-right text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                节点规模与占比
              </th>
            </tr>
          </thead>

          <tbody>
            <tr
              v-for="seg in natSegments"
              :key="seg.key"
              class="h-[52px] border-b border-[#EEF1F5] dark:border-white/[0.06] last:border-b-0 transition-colors hover:bg-slate-50/70 dark:hover:bg-white/[0.015]"
            >
              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="flex items-center gap-2">
                  <span class="h-2.5 w-2.5 rounded-[3px] shrink-0" :class="seg.swatchClass" />
                  <strong class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                    {{ seg.label }}
                  </strong>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle text-[12.5px] text-slate-600 dark:text-slate-400">
                {{ seg.detail }}
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <span
                  v-if="seg.direct"
                  class="inline-flex items-center gap-1 rounded-full border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-2 py-0.5 text-[11px] font-semibold text-emerald-700 dark:text-emerald-400"
                >
                  <CheckCircle2 class="h-3 w-3" />
                  P2P 端到端直连
                </span>
                <span
                  v-else-if="seg.key === 'hard_symmetric'"
                  class="inline-flex items-center gap-1 rounded-full border border-amber-500/25 bg-amber-50 dark:bg-amber-500/12 px-2 py-0.5 text-[11px] font-semibold text-amber-700 dark:text-amber-400"
                >
                  零知识中继兜底
                </span>
                <span
                  v-else
                  class="inline-flex items-center gap-1 rounded-full border border-slate-200 dark:border-white/10 bg-slate-100 dark:bg-white/[0.06] px-2 py-0.5 text-[11px] font-medium text-slate-600 dark:text-slate-400"
                >
                  待上报映射
                </span>
              </td>

              <td class="px-4 py-2.5 text-right align-middle whitespace-nowrap">
                <div class="inline-flex items-center justify-end gap-2.5">
                  <span class="inline-block h-1.5 w-20 overflow-hidden rounded-full bg-slate-100 dark:bg-white/[0.08]">
                    <span
                      class="block h-full rounded-full"
                      :class="seg.barClass"
                      :style="{ width: `${seg.pct}%` }"
                    />
                  </span>
                  <span class="font-mono text-[12.5px] font-semibold text-slate-900 dark:text-slate-100 w-12 text-right">
                    {{ seg.count }} 台
                  </span>
                  <span class="font-mono text-[11.5px] text-slate-500 dark:text-slate-400 w-10 text-right">
                    {{ seg.pct }}%
                  </span>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <!-- Table Footer -->
      <div
        class="flex flex-wrap items-center justify-between gap-2 border-t border-[#EEF1F5] dark:border-white/[0.06] bg-[#FAFBFD] dark:bg-white/[0.015] px-4 py-2 text-[11.5px] text-slate-500 dark:text-slate-400 tabular-nums"
      >
        <span>
          已探测直连可用节点 {{ p2pPenetrability.direct }} / {{ p2pPenetrability.known }} 台 ·
          默认新租户上限 {{ settings?.defaultMaxNodes ?? 20 }} 台
        </span>
        <button
          type="button"
          @click="router.push('/admin/audit')"
          class="font-medium text-slate-700 dark:text-slate-300 hover:text-slate-900 dark:hover:text-white transition-colors"
        >
          查看全网安全审计台账 →
        </button>
      </div>
    </section>
  </div>
</template>
