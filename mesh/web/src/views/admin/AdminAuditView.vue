<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Ban,
  Filter,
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
import { Button } from '@/components/ui/button'
import { Alert, AlertDescription } from '@/components/ui/alert'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'

const { toast } = useToast()

type AuditTab = 'nodes' | 'shares' | 'grants'

interface ForceRevokeTarget {
  shareId: string
  code: string
  ownerUsername: string
  nodeName: string
  fromGrantGrantee?: string
}

const activeTab = ref<AuditTab>('nodes')
const loading = ref(false)
const errorMsg = ref('')
const searchQuery = ref('')
const onlyActiveOrOnline = ref(false)

const allNodes = ref<NodeInfo[]>([])
const allShares = ref<ShareCodeInfo[]>([])
const allGrants = ref<ShareGrantInfo[]>([])

// Admin Force-Delete Node Confirmation Dialog
const forceDeleteNodeTarget = ref<NodeInfo | null>(null)
const forceDeleteOpen = ref(false)

// Admin Force-Revoke Share/Grant Confirmation Dialog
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
  return allNodes.value.filter((n) => {
    if (onlyActiveOrOnline.value && !n.online) return false
    return matchesNodeQuery(n, q)
  })
})

const filteredShares = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return allShares.value.filter((s) => {
    if (onlyActiveOrOnline.value && !isShareActive(s)) return false
    if (!q) return true
    const ruleHit = (s.subnetPolicy?.allowedRules ?? []).some((r) => r.toLowerCase().includes(q))
    return (
      s.code.toLowerCase().includes(q) ||
      s.ownerUsername.toLowerCase().includes(q) ||
      s.nodeName.toLowerCase().includes(q) ||
      s.note.toLowerCase().includes(q) ||
      ruleHit
    )
  })
})

const filteredGrants = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return allGrants.value.filter((g) => {
    if (onlyActiveOrOnline.value && !isGrantActive(g)) return false
    if (!q) return true
    const ruleHit = (g.subnetPolicy?.allowedRules ?? []).some((r) => r.toLowerCase().includes(q))
    return (
      g.code.toLowerCase().includes(q) ||
      g.ownerUsername.toLowerCase().includes(q) ||
      g.granteeUsername.toLowerCase().includes(q) ||
      g.nodeName.toLowerCase().includes(q) ||
      ruleHit
    )
  })
})

const tabs = computed(() => [
  { key: 'nodes' as AuditTab, label: '全网注册节点', count: allNodes.value.length },
  { key: 'shares' as AuditTab, label: '跨号共享码', count: allShares.value.length },
  { key: 'grants' as AuditTab, label: '已签发授权票据', count: allGrants.value.length },
])

const activeFilterButtonLabel = computed(() => {
  if (activeTab.value === 'nodes') {
    return onlyActiveOrOnline.value ? '仅在线节点' : '仅看在线'
  }
  return onlyActiveOrOnline.value ? '仅生效记录' : '仅看生效中'
})

function hasSubnetAccess(policy?: SubnetPolicy | null, actAsConnector = true): boolean {
  return Boolean(actAsConnector && policy && policy.mode !== 'none')
}

function getSubnetTagDetail(policy?: SubnetPolicy | null, actAsConnector = true): string {
  const info = formatSubnetPolicyLabel(policy, actAsConnector)
  return `${info.label}: ${info.detail}`
}

function getSubnetTagText(policy?: SubnetPolicy | null): string {
  if (!policy || policy.mode === 'none') return 'CIDR 子网'
  if (policy.mode === 'lan_auto') return 'CIDR 子网 · LAN'
  const first = policy.allowedRules?.[0]
  if (first) {
    const extra = (policy.allowedRules?.length ?? 0) > 1 ? ` +${(policy.allowedRules?.length ?? 1) - 1}` : ''
    return `CIDR ${first}${extra}`
  }
  return 'CIDR 子网'
}

function getNatBadgeClass(natType?: string): string {
  const tone = getNATMeta(natType).tone
  if (tone === 'success') {
    return 'border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 text-emerald-700 dark:text-emerald-400'
  }
  if (tone === 'warning') {
    return 'border-amber-500/25 bg-amber-50 dark:bg-amber-500/12 text-amber-700 dark:text-amber-400'
  }
  if (tone === 'destructive') {
    return 'border-rose-500/25 bg-rose-50 dark:bg-rose-500/12 text-rose-600 dark:text-rose-400'
  }
  return 'border-slate-200 dark:border-white/10 bg-slate-100 dark:bg-white/[0.06] text-slate-600 dark:text-slate-400'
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
      title: '节点已强制清退',
      description: `@${target.ownerUsername} 名下节点「${target.name}」已断开信令并移除`,
      variant: 'success',
    })
    forceDeleteOpen.value = false
  } catch (err) {
    toast({
      title: '强制清退节点失败',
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
  <div class="space-y-4">
    <!-- Editorial Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
      <div>
        <h1 class="text-[21px] font-bold tracking-[-0.025em] text-slate-900 dark:text-slate-50">
          全网设备与共享审计
        </h1>
        <p class="mt-0.5 text-[12.5px] text-slate-500 dark:text-slate-400">
          跨租户审阅全网注册设备、子网与终端暴露边界、跨号共享码及已签发的 Ed25519 授权票据。
        </p>
      </div>

      <button
        type="button"
        :disabled="loading"
        @click="loadAuditData"
        class="inline-flex h-[33px] self-start sm:self-auto items-center gap-1.5 rounded-[8px] border border-slate-900 dark:border-slate-100 bg-slate-900 dark:bg-slate-100 px-3.5 text-[12.5px] font-semibold text-white dark:text-[#090B0E] shadow-[0_1px_2px_rgba(15,23,42,0.14)] dark:shadow-none transition-colors hover:bg-slate-800 dark:hover:bg-white disabled:opacity-50 whitespace-nowrap"
      >
        <RefreshCw class="h-3.5 w-3.5" :class="loading ? 'animate-spin' : ''" />
        <span>刷新审计快照</span>
      </button>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Unified Audit Table Card -->
    <section
      class="overflow-hidden rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
    >
      <!-- Integrated Concentric Segmented Tabs + Active Filter + Search -->
      <div
        class="flex flex-col gap-2.5 border-b border-[#EEF1F5] dark:border-white/[0.06] px-4 py-2.5 lg:flex-row lg:items-center lg:justify-between"
      >
        <div
          class="inline-flex flex-wrap items-center gap-0.5 rounded-[8px] bg-slate-100 dark:bg-[#0B0E13] border border-transparent dark:border-white/[0.06] p-[3px] tabular-nums"
        >
          <button
            v-for="tab in tabs"
            :key="tab.key"
            type="button"
            @click="activeTab = tab.key"
            class="inline-flex items-center gap-1.5 rounded-[5px] px-2.5 py-[4.5px] text-[12px] transition-all whitespace-nowrap"
            :class="
              activeTab === tab.key
                ? 'bg-white dark:bg-[#1E2430] font-semibold text-slate-900 dark:text-slate-50 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:shadow-none'
                : 'font-medium text-slate-600 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-200'
            "
          >
            <span>{{ tab.label }}</span>
            <span
              class="font-mono text-[10.5px]"
              :class="
                activeTab === tab.key
                  ? 'text-slate-600 dark:text-slate-300'
                  : 'text-slate-400 dark:text-slate-500'
              "
            >
              {{ tab.count }}
            </span>
          </button>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <button
            type="button"
            @click="onlyActiveOrOnline = !onlyActiveOrOnline"
            class="inline-flex h-8 items-center gap-1.5 rounded-[7px] border px-2.5 text-[12px] font-medium transition-colors whitespace-nowrap"
            :class="
              onlyActiveOrOnline
                ? 'border-emerald-500/35 bg-emerald-50 dark:bg-emerald-500/15 text-emerald-700 dark:text-emerald-300 font-semibold'
                : 'border-slate-900/[0.09] dark:border-white/[0.09] bg-white dark:bg-[#0B0E13] text-slate-600 dark:text-slate-300 hover:bg-slate-50 dark:hover:bg-[#161B24]'
            "
          >
            <Filter class="h-3.5 w-3.5" />
            <span>{{ activeFilterButtonLabel }}</span>
          </button>

          <div class="relative w-full sm:w-72">
            <Search
              class="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-slate-400 dark:text-slate-500"
            />
            <input
              v-model="searchQuery"
              type="text"
              placeholder="检索租户、被授权人、节点、共享码或端点..."
              class="h-8 w-full rounded-[7px] border border-slate-900/[0.09] dark:border-white/[0.09] bg-slate-50/80 dark:bg-[#0B0E13] pl-8 pr-3 text-[12.5px] text-slate-900 dark:text-slate-100 placeholder:text-slate-400 dark:placeholder:text-slate-500 focus:border-emerald-500 focus:bg-white dark:focus:bg-[#0E1219] focus:outline-none"
            />
          </div>
        </div>
      </div>

      <!-- Tab 1: All Registered Nodes -->
      <div v-if="activeTab === 'nodes'" class="overflow-x-auto">
        <table class="w-full border-collapse tabular-nums">
          <thead>
            <tr class="h-9 border-b border-[#EEF1F5] dark:border-white/[0.06] bg-[#FAFBFD] dark:bg-white/[0.02]">
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                节点标识与候选端点
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                归属租户
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                运行系统 · NAT 特征
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                暴露权限范围
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                活跃时间
              </th>
              <th class="px-4 text-right text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                安全管控
              </th>
            </tr>
          </thead>

          <tbody>
            <tr v-if="filteredNodes.length === 0">
              <td
                colspan="6"
                class="px-4 py-12 text-center text-[13px] text-slate-500 dark:text-slate-400"
              >
                {{ loading ? '正在同步全网注册节点台账...' : '暂无符合筛选条件的注册节点记录' }}
              </td>
            </tr>

            <tr
              v-for="node in filteredNodes"
              :key="node.id"
              class="h-[58px] border-b border-[#EEF1F5] dark:border-white/[0.06] last:border-b-0 transition-colors hover:bg-slate-50/70 dark:hover:bg-white/[0.015]"
            >
              <td class="px-4 py-2.5 align-middle">
                <div class="flex items-center gap-2.5">
                  <span
                    class="h-2 w-2 shrink-0 rounded-full"
                    :class="node.online ? 'bg-emerald-500' : 'bg-slate-400 dark:bg-slate-600'"
                  />
                  <div class="min-w-0">
                    <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100 truncate">
                      {{ node.name }}
                    </div>
                    <div class="font-mono text-[11px] text-slate-500 dark:text-slate-400 truncate">
                      {{ node.hostname || node.id.slice(0, 10) }} · {{ getPrimaryEndpoint(node) }}
                    </div>
                  </div>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <span
                  class="inline-flex items-center rounded-[5px] bg-slate-100 dark:bg-white/[0.06] px-2 py-0.5 font-mono text-[12px] font-medium text-slate-800 dark:text-slate-200"
                >
                  @{{ node.ownerUsername }}
                </span>
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="flex items-center gap-1.5">
                  <span
                    class="rounded-[5px] border border-slate-200/80 dark:border-white/10 bg-slate-50 dark:bg-white/[0.04] px-1.5 py-0.5 text-[11px] font-medium text-slate-700 dark:text-slate-300"
                  >
                    {{ formatOSLabel(node.osType) }}
                  </span>
                  <span
                    class="rounded-[5px] border px-1.5 py-0.5 text-[11px] font-semibold"
                    :class="getNatBadgeClass(node.natType)"
                  >
                    {{ getNATMeta(node.natType).shortLabel }}
                  </span>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-1">
                  <span
                    v-if="node.allowHostMetrics"
                    class="rounded-[5px] border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-1.5 py-0.5 text-[11px] font-medium text-emerald-700 dark:text-emerald-400 whitespace-nowrap"
                  >
                    实时监控
                  </span>

                  <span
                    v-if="hasSubnetAccess(node.subnetPolicy, node.actAsConnector)"
                    :title="getSubnetTagDetail(node.subnetPolicy, node.actAsConnector)"
                    class="rounded-[5px] border border-indigo-500/20 bg-indigo-50 dark:bg-indigo-500/12 px-1.5 py-0.5 font-mono text-[11px] font-medium text-indigo-700 dark:text-indigo-300 whitespace-nowrap"
                  >
                    {{ getSubnetTagText(node.subnetPolicy) }}
                  </span>

                  <span
                    v-if="node.allowHostPTY"
                    class="rounded-[5px] border border-amber-500/25 bg-amber-50 dark:bg-amber-500/12 px-1.5 py-0.5 text-[11px] font-medium text-amber-700 dark:text-amber-400 whitespace-nowrap"
                  >
                    PTY 终端
                  </span>

                  <span
                    v-if="
                      !node.allowHostMetrics &&
                      !hasSubnetAccess(node.subnetPolicy, node.actAsConnector) &&
                      !node.allowHostPTY
                    "
                    class="text-[11.5px] text-slate-400 dark:text-slate-500"
                  >
                    仅信令在线
                  </span>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div
                  class="text-[12px] font-medium"
                  :class="
                    node.online
                      ? 'text-emerald-600 dark:text-emerald-400'
                      : 'text-slate-600 dark:text-slate-300'
                  "
                >
                  {{ node.online ? '● 当前在线' : formatRelativeTime(node.lastSeenAt) }}
                </div>
                <div class="font-mono text-[10.5px] text-slate-400 dark:text-slate-500">
                  {{ formatDateTime(node.lastSeenAt || node.createdAt) }}
                </div>
              </td>

              <td class="px-4 py-2.5 text-right align-middle whitespace-nowrap">
                <button
                  type="button"
                  @click="openForceDeleteNode(node)"
                  class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-rose-500/25 bg-rose-500/[0.06] px-2.5 text-[12px] font-medium text-rose-600 dark:text-rose-400 transition-colors hover:bg-rose-500/14 whitespace-nowrap"
                >
                  <Trash2 class="h-3.5 w-3.5" />
                  <span>强制清退</span>
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <!-- Tab 2: Cross-Account Share Codes -->
      <div v-else-if="activeTab === 'shares'" class="overflow-x-auto">
        <table class="w-full border-collapse tabular-nums">
          <thead>
            <tr class="h-9 border-b border-[#EEF1F5] dark:border-white/[0.06] bg-[#FAFBFD] dark:bg-white/[0.02]">
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                共享码与审计备注
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                签发租户 · 目标设备
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                授权权限范围
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                兑换进度
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                签发与到期状态
              </th>
              <th class="px-4 text-right text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                安全管控
              </th>
            </tr>
          </thead>

          <tbody>
            <tr v-if="filteredShares.length === 0">
              <td
                colspan="6"
                class="px-4 py-12 text-center text-[13px] text-slate-500 dark:text-slate-400"
              >
                {{ loading ? '正在读取跨号共享码记录...' : '暂无符合筛选条件的跨号共享码' }}
              </td>
            </tr>

            <tr
              v-for="s in filteredShares"
              :key="s.id"
              class="h-[58px] border-b border-[#EEF1F5] dark:border-white/[0.06] last:border-b-0 transition-colors hover:bg-slate-50/70 dark:hover:bg-white/[0.015]"
              :class="!isShareActive(s) ? 'opacity-70' : ''"
            >
              <td class="px-4 py-2.5 align-middle">
                <code
                  class="inline-block rounded-[5px] border border-slate-900/[0.08] dark:border-white/10 bg-slate-100 dark:bg-[#0B0E13] px-2 py-0.5 font-mono text-[12px] font-semibold text-slate-900 dark:text-emerald-300"
                >
                  {{ s.code }}
                </code>
                <div v-if="s.note" class="mt-0.5 text-[11.5px] text-slate-500 dark:text-slate-400 truncate max-w-[220px]">
                  {{ s.note }}
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="font-mono text-[12.5px] font-semibold text-slate-900 dark:text-slate-100">
                  @{{ s.ownerUsername }}
                </div>
                <div class="text-[11.5px] text-slate-500 dark:text-slate-400">
                  节点: {{ s.nodeName }}
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-1">
                  <span
                    v-if="s.allowHostMetrics"
                    class="rounded-[5px] border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-1.5 py-0.5 text-[11px] font-medium text-emerald-700 dark:text-emerald-400 whitespace-nowrap"
                  >
                    实时监控
                  </span>

                  <span
                    v-if="hasSubnetAccess(s.subnetPolicy)"
                    :title="getSubnetTagDetail(s.subnetPolicy)"
                    class="rounded-[5px] border border-indigo-500/20 bg-indigo-50 dark:bg-indigo-500/12 px-1.5 py-0.5 font-mono text-[11px] font-medium text-indigo-700 dark:text-indigo-300 whitespace-nowrap"
                  >
                    {{ getSubnetTagText(s.subnetPolicy) }}
                  </span>

                  <span
                    v-if="s.allowHostPTY"
                    class="rounded-[5px] border border-amber-500/25 bg-amber-50 dark:bg-amber-500/12 px-1.5 py-0.5 text-[11px] font-medium text-amber-700 dark:text-amber-400 whitespace-nowrap"
                  >
                    PTY 终端
                  </span>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle font-mono text-[12.5px] text-slate-800 dark:text-slate-200 whitespace-nowrap">
                <strong>{{ s.usedCount }}</strong>
                <span class="text-slate-400 dark:text-slate-500">
                  / {{ s.maxUses === 0 ? '∞' : s.maxUses }}
                </span>
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div>
                  <span
                    v-if="s.revokedAt"
                    class="text-[12px] font-semibold text-rose-600 dark:text-rose-400"
                  >
                    ✕ 已吊销
                  </span>
                  <span
                    v-else-if="isExpired(s.expiresAt)"
                    class="text-[12px] font-medium text-slate-500 dark:text-slate-400"
                  >
                    ○ 已过期
                  </span>
                  <span
                    v-else
                    class="text-[12px] font-semibold text-emerald-600 dark:text-emerald-400"
                  >
                    ● 生效中
                  </span>
                </div>
                <div class="font-mono text-[10.5px] text-slate-400 dark:text-slate-500">
                  {{ s.expiresAt ? `到期 ${formatDateTime(s.expiresAt)}` : '长期有效' }}
                </div>
              </td>

              <td class="px-4 py-2.5 text-right align-middle whitespace-nowrap">
                <button
                  v-if="!s.revokedAt"
                  type="button"
                  :disabled="actionBusyId === s.id"
                  @click="openForceRevokeShare(s)"
                  class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-rose-500/25 bg-rose-500/[0.06] px-2.5 text-[12px] font-medium text-rose-600 dark:text-rose-400 transition-colors hover:bg-rose-500/14 disabled:opacity-50 whitespace-nowrap"
                >
                  <Ban class="h-3.5 w-3.5" />
                  <span>强制吊销</span>
                </button>
                <span v-else class="text-[11.5px] text-slate-400 dark:text-slate-500">
                  已封禁
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <!-- Tab 3: Issued Cross-Account Grants -->
      <div v-else class="overflow-x-auto">
        <table class="w-full border-collapse tabular-nums">
          <thead>
            <tr class="h-9 border-b border-[#EEF1F5] dark:border-white/[0.06] bg-[#FAFBFD] dark:bg-white/[0.02]">
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                授权双方归属
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                目标节点 · 来源共享码
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                票据权限范围
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                并发会话量
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                签发与到期时间
              </th>
              <th class="px-4 text-right text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                票据状态与管控
              </th>
            </tr>
          </thead>

          <tbody>
            <tr v-if="filteredGrants.length === 0">
              <td
                colspan="6"
                class="px-4 py-12 text-center text-[13px] text-slate-500 dark:text-slate-400"
              >
                {{ loading ? '正在读取授权票据链路...' : '暂无符合筛选条件的已签发授权票据' }}
              </td>
            </tr>

            <tr
              v-for="g in filteredGrants"
              :key="g.id"
              class="h-[58px] border-b border-[#EEF1F5] dark:border-white/[0.06] last:border-b-0 transition-colors hover:bg-slate-50/70 dark:hover:bg-white/[0.015]"
              :class="!isGrantActive(g) ? 'opacity-70' : ''"
            >
              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="inline-flex items-center gap-1.5 font-mono text-[12.5px]">
                  <span class="font-semibold text-slate-900 dark:text-slate-100">
                    @{{ g.ownerUsername }}
                  </span>
                  <span class="text-slate-400 dark:text-slate-500">→</span>
                  <span
                    class="rounded-[5px] border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-1.5 py-0.5 font-semibold text-emerald-700 dark:text-emerald-300"
                  >
                    @{{ g.granteeUsername }}
                  </span>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                  {{ g.nodeName }}
                </div>
                <div class="font-mono text-[11px] text-slate-500 dark:text-slate-400">
                  {{ g.code }}
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-1">
                  <span
                    v-if="g.allowHostMetrics"
                    class="rounded-[5px] border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-1.5 py-0.5 text-[11px] font-medium text-emerald-700 dark:text-emerald-400 whitespace-nowrap"
                  >
                    实时监控
                  </span>

                  <span
                    v-if="hasSubnetAccess(g.subnetPolicy)"
                    :title="getSubnetTagDetail(g.subnetPolicy)"
                    class="rounded-[5px] border border-indigo-500/20 bg-indigo-50 dark:bg-indigo-500/12 px-1.5 py-0.5 font-mono text-[11px] font-medium text-indigo-700 dark:text-indigo-300 whitespace-nowrap"
                  >
                    {{ getSubnetTagText(g.subnetPolicy) }}
                  </span>

                  <span
                    v-if="g.allowHostPTY"
                    class="rounded-[5px] border border-amber-500/25 bg-amber-50 dark:bg-amber-500/12 px-1.5 py-0.5 text-[11px] font-medium text-amber-700 dark:text-amber-400 whitespace-nowrap"
                  >
                    PTY 终端
                  </span>
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle font-mono text-[12.5px] text-slate-800 dark:text-slate-200 whitespace-nowrap">
                <strong>{{ g.usedSessions }}</strong>
                <span class="text-slate-400 dark:text-slate-500">
                  / {{ g.maxSessions === 0 ? '∞' : g.maxSessions }}
                </span>
              </td>

              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="font-mono text-[11.5px] text-slate-700 dark:text-slate-200">
                  签发 {{ formatDateTime(g.createdAt) }}
                </div>
                <div class="font-mono text-[10.5px] text-slate-400 dark:text-slate-500">
                  {{ g.expiresAt ? `到期 ${formatDateTime(g.expiresAt)}` : '长期有效' }}
                </div>
              </td>

              <td class="px-4 py-2.5 text-right align-middle whitespace-nowrap">
                <div class="inline-flex items-center justify-end gap-2">
                  <span
                    v-if="g.revokedAt"
                    class="rounded-full border border-rose-500/25 bg-rose-50 dark:bg-rose-500/12 px-2 py-0.5 text-[11px] font-semibold text-rose-600 dark:text-rose-400"
                  >
                    ✕ 已吊销
                  </span>
                  <span
                    v-else-if="isExpired(g.expiresAt)"
                    class="rounded-full border border-slate-200 dark:border-white/10 bg-slate-100 dark:bg-white/[0.06] px-2 py-0.5 text-[11px] font-medium text-slate-600 dark:text-slate-400"
                  >
                    ○ 已过期
                  </span>
                  <template v-else>
                    <span
                      class="rounded-full border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-2 py-0.5 text-[11px] font-semibold text-emerald-700 dark:text-emerald-400"
                    >
                      ● 生效中
                    </span>
                    <button
                      v-if="g.shareCodeId"
                      type="button"
                      :disabled="actionBusyId === g.shareCodeId"
                      @click="openForceRevokeFromGrant(g)"
                      class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-rose-500/25 bg-rose-500/[0.06] px-2 text-[11.5px] font-medium text-rose-600 dark:text-rose-400 transition-colors hover:bg-rose-500/14 disabled:opacity-50 whitespace-nowrap"
                      title="吊销源共享码并级联切断此授权票据"
                    >
                      <Ban class="h-3 w-3" />
                      <span>级联吊销</span>
                    </button>
                  </template>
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
          全网共计 {{ allNodes.length }} 台节点 · {{ allShares.length }} 个共享码 · {{ allGrants.length }} 张跨号票据
        </span>
        <span>强制吊销或清退操作将通过控制面即时下发阻断通知</span>
      </div>
    </section>

    <!-- Force-Delete Node Confirmation Dialog -->
    <Dialog v-model:open="forceDeleteOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>确认强制清退节点「{{ forceDeleteNodeTarget?.name }}」</DialogTitle>
          <DialogDescription>
            该节点归属于租户 @{{ forceDeleteNodeTarget?.ownerUsername }}。强制清退将立即切断其控制面信令与中继会话，并同步作废关联的跨号共享授权。
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" @click="forceDeleteOpen = false">取消</Button>
          <Button
            type="button"
            variant="destructive"
            :disabled="Boolean(actionBusyId)"
            @click="confirmForceDeleteNode"
          >
            {{ actionBusyId ? '清退中...' : '确认强制清退' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>

    <!-- Force-Revoke Share Code & Cascade Grants Confirmation Dialog -->
    <Dialog v-model:open="forceRevokeOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>确认强制吊销共享码 {{ forceRevokeTarget?.code }}</DialogTitle>
          <DialogDescription>
            该共享码由 @{{ forceRevokeTarget?.ownerUsername }} 为节点「{{ forceRevokeTarget?.nodeName }}」签发
            <template v-if="forceRevokeTarget?.fromGrantGrantee">
              （当前关联被授权方 @{{ forceRevokeTarget?.fromGrantGrantee }}）
            </template>
            。执行强制吊销将同步作废该共享码签发的所有跨号票据并立即中断活跃连接。
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" @click="forceRevokeOpen = false">取消</Button>
          <Button
            type="button"
            variant="destructive"
            :disabled="Boolean(actionBusyId)"
            @click="confirmForceRevokeShare"
          >
            {{ actionBusyId ? '吊销中...' : '确认强制吊销' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
