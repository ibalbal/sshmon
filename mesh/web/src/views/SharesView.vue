<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import {
  AlertTriangle,
  Ban,
  Check,
  Copy,
  KeyRound,
  Link2,
  Plus,
  RefreshCw,
  Search,
  Share2,
  ShieldCheck,
  Sparkles,
  Ticket,
  UserMinus,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type {
  NodeInfo,
  ShareCodeInfo,
  ShareGrantInfo,
  SubnetMode,
  SubnetPolicy,
} from '@/types/api'
import {
  formatDateTime,
  isExpired,
  parseShareInput,
} from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import { NativeSelect } from '@/components/ui/select'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import SubnetRulesEditor from '@/components/SubnetRulesEditor.vue'

type ShareTab = 'created' | 'given' | 'received'

interface RevokeConfirmState {
  kind: 'code' | 'grant-given' | 'grant-received'
  id: string
  title: string
  description: string
  confirmLabel: string
  code?: ShareCodeInfo
  grant?: ShareGrantInfo
}

const route = useRoute()
const router = useRouter()
const { toast } = useToast()

const activeTab = ref<ShareTab>('created')
const searchQuery = ref('')
const onlyActive = ref(false)

const loading = ref(false)
const errorMsg = ref('')

const ownedNodes = ref<NodeInfo[]>([])
const createdCodes = ref<ShareCodeInfo[]>([])
const grantsGiven = ref<ShareGrantInfo[]>([])
const grantsReceived = ref<ShareGrantInfo[]>([])

// Live clock for expiry countdowns
const nowMs = ref(Date.now())
let countdownTimer: number | null = null

// Inline Redeem Bar State
const redeemRawInput = ref('')
const redeeming = ref(false)
const parsedRedeemCode = computed(() => parseShareInput(redeemRawInput.value))
const isLinkInput = computed(
  () => /^sshmon:\/\//i.test(redeemRawInput.value.trim()) || redeemRawInput.value.includes('/share/'),
)

// Create Share Ticket Dialog State
const createOpen = ref(false)
const selectedNodeId = ref('')
const shareNote = ref('')
const shareAllowMetrics = ref(true)
const shareAllowPTY = ref(false)
const shareSubnetMode = ref<SubnetMode>('none')
const shareSubnetRules = ref<string[]>([])

const maxUsesPreset = ref<'1' | '5' | '10' | '0' | 'custom'>('1')
const customMaxUses = ref(3)

const maxSessionsPreset = ref<'0' | 'custom'>('0')
const customMaxSessions = ref(20)

const expiresPreset = ref<number>(86400)
const creating = ref(false)
const newlyCreatedShare = ref<ShareCodeInfo | null>(null)

// Copy & Revoke Confirmation State
const copiedKey = ref<string | null>(null)
const revokeDialogOpen = ref(false)
const revokeState = ref<RevokeConfirmState | null>(null)
const revoking = ref(false)

const selectedNodeObj = computed(
  () => ownedNodes.value.find((n) => n.id === selectedNodeId.value) ?? null,
)

async function loadAll() {
  loading.value = true
  errorMsg.value = ''
  try {
    const [allNodes, shareData] = await Promise.all([api.nodes.list(), api.shares.list()])
    ownedNodes.value = allNodes.filter((n) => !n.isSharedWithMe)
    createdCodes.value = shareData.created
    grantsGiven.value = shareData.grantsGiven
    grantsReceived.value = shareData.grantsReceived

    if (!selectedNodeId.value && ownedNodes.value[0]) {
      selectedNodeId.value = ownedNodes.value[0].id
    }
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '加载共享票据数据失败'
  } finally {
    loading.value = false
  }
}

function checkQueryOpenCreate() {
  const preselectNode = typeof route.query.createForNode === 'string' ? route.query.createForNode : ''
  const genericCreate = typeof route.query.create === 'string' ? route.query.create : ''

  if (preselectNode && ownedNodes.value.some((n) => n.id === preselectNode)) {
    openCreateDialog(preselectNode)
    void router.replace({ path: '/shares', query: {} })
  } else if (genericCreate) {
    openCreateDialog()
    void router.replace({ path: '/shares', query: {} })
  }
}

onMounted(async () => {
  countdownTimer = window.setInterval(() => {
    nowMs.value = Date.now()
  }, 30000)
  await loadAll()
  checkQueryOpenCreate()
})

onUnmounted(() => {
  if (countdownTimer !== null) {
    window.clearInterval(countdownTimer)
    countdownTimer = null
  }
})

watch(
  () => [route.query.createForNode, route.query.create],
  () => {
    checkQueryOpenCreate()
  },
)

function openCreateDialog(preselectId?: string) {
  newlyCreatedShare.value = null
  if (preselectId) {
    selectedNodeId.value = preselectId
  } else if (!selectedNodeId.value && ownedNodes.value[0]) {
    selectedNodeId.value = ownedNodes.value[0].id
  }
  shareNote.value = ''
  shareAllowMetrics.value = true
  shareAllowPTY.value = false
  shareSubnetMode.value = 'none'
  shareSubnetRules.value = []
  maxUsesPreset.value = '1'
  customMaxUses.value = 3
  maxSessionsPreset.value = '0'
  customMaxSessions.value = 20
  expiresPreset.value = 86400
  createOpen.value = true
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

async function handleRedeem() {
  const code = parsedRedeemCode.value
  if (!code) {
    toast({
      title: '请输入共享码或共享链接',
      description: '支持 SM-XXXX-XXXX 格式共享码或 sshmon://share/... 完整邀请链接',
      variant: 'destructive',
    })
    return
  }

  redeeming.value = true
  try {
    const grant = await api.shares.redeem({ code })
    redeemRawInput.value = ''
    activeTab.value = 'received'
    await loadAll()
    toast({
      title: '共享码兑换成功',
      description: `已接入 @${grant.ownerUsername} 的节点「${grant.nodeName}」`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '兑换失败',
      description: err instanceof Error ? err.message : '共享码无效、已过期或已达最大兑换人数',
      variant: 'destructive',
    })
  } finally {
    redeeming.value = false
  }
}

async function handleCreateShare() {
  if (!selectedNodeId.value) {
    toast({
      title: '请选择要共享的自有节点',
      variant: 'destructive',
    })
    return
  }
  if (!shareAllowMetrics.value && !shareAllowPTY.value && shareSubnetMode.value === 'none') {
    toast({
      title: '请至少开启一项访问权限',
      description: '实时监控、PTY 终端或内网 CIDR 路由至少需勾选其中一项',
      variant: 'destructive',
    })
    return
  }
  if (shareSubnetMode.value === 'custom_list' && shareSubnetRules.value.length === 0) {
    toast({
      title: '请添加至少一条内网白名单规则',
      description: '例如 10.24.0.0/24 或 192.168.1.50:22',
      variant: 'destructive',
    })
    return
  }

  const maxUses =
    maxUsesPreset.value === 'custom'
      ? Math.max(1, Math.floor(Number(customMaxUses.value) || 1))
      : Number(maxUsesPreset.value)

  const maxSessions =
    maxSessionsPreset.value === 'custom'
      ? Math.max(1, Math.floor(Number(customMaxSessions.value) || 1))
      : 0

  creating.value = true
  try {
    const created = await api.shares.create({
      nodeId: selectedNodeId.value,
      note: shareNote.value.trim(),
      allowHostMetrics: shareAllowMetrics.value,
      allowHostPTY: shareAllowPTY.value,
      subnetPolicy: {
        mode: shareSubnetMode.value,
        allowedRules: shareSubnetMode.value === 'custom_list' ? shareSubnetRules.value : [],
      },
      maxUses,
      maxSessions,
      expiresInSeconds: expiresPreset.value,
    })
    newlyCreatedShare.value = created
    createdCodes.value = [created, ...createdCodes.value]
    activeTab.value = 'created'
    toast({
      title: '共享票据码已签发',
      description: `${created.code} · 可复制共享码或唤醒链接发送给协作方`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '签发共享票据失败',
      description: err instanceof Error ? err.message : '请检查节点状态后重试',
      variant: 'destructive',
    })
  } finally {
    creating.value = false
  }
}

// Revoke Confirmation Workflows
function askRevokeCode(item: ShareCodeInfo) {
  revokeState.value = {
    kind: 'code',
    id: item.id,
    title: '确认吊销共享码',
    description: `吊销后共享码「${item.code}」将立即作废，且通过该码产生的关联连接会话将经由 WSS 实时断开。`,
    confirmLabel: '确认吊销共享码',
    code: item,
  }
  revokeDialogOpen.value = true
}

function askRevokeGrant(grant: ShareGrantInfo, isReceived: boolean) {
  revokeState.value = isReceived
    ? {
        kind: 'grant-received',
        id: grant.id,
        title: '确认退出共享授权',
        description: `退出后您将立即放弃对 @${grant.ownerUsername} 共享节点「${grant.nodeName}」的访问票据。`,
        confirmLabel: '确认退出共享',
        grant,
      }
    : {
        kind: 'grant-given',
        id: grant.id,
        title: '确认吊销协作方访问票据',
        description: `吊销后 @${grant.granteeUsername} 对节点「${grant.nodeName}」的 Ed25519 授权票据与活跃会话将立即终止。`,
        confirmLabel: '确认踢出并吊销',
        grant,
      }
  revokeDialogOpen.value = true
}

async function confirmRevokeAction() {
  const target = revokeState.value
  if (!target) return
  revoking.value = true
  try {
    if (target.kind === 'code') {
      await api.shares.revokeCode(target.id)
      toast({
        title: '共享码已吊销',
        description: `${target.code?.code ?? ''} 已通过 WSS 广播作废`,
        variant: 'success',
      })
    } else if (target.kind === 'grant-received') {
      await api.shares.revokeGrant(target.id)
      toast({
        title: '已退出共享设备',
        description: `已移除节点「${target.grant?.nodeName ?? ''}」的授权票据`,
        variant: 'success',
      })
    } else {
      await api.shares.revokeGrant(target.id)
      toast({
        title: '已吊销对方授权票据',
        description: `已终止 @${target.grant?.granteeUsername ?? ''} 对「${target.grant?.nodeName ?? ''}」的访问`,
        variant: 'success',
      })
    }
    revokeDialogOpen.value = false
    await loadAll()
  } catch (err) {
    toast({
      title: '吊销操作失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    revoking.value = false
  }
}

// Status, Scope & Expiry Countdown Helpers
function getShareStatus(item: ShareCodeInfo): {
  label: string
  tone: 'emerald' | 'amber' | 'rose' | 'slate'
  active: boolean
} {
  if (item.revokedAt) return { label: '已吊销', tone: 'rose', active: false }
  if (isExpired(item.expiresAt)) return { label: '已过期', tone: 'slate', active: false }
  if (item.maxUses > 0 && item.usedCount >= item.maxUses) {
    return { label: '已兑满', tone: 'amber', active: true }
  }
  return { label: '生效中', tone: 'emerald', active: true }
}

function getGrantStatus(grant: ShareGrantInfo): {
  label: string
  tone: 'emerald' | 'rose' | 'slate'
  active: boolean
} {
  if (grant.revokedAt) return { label: '已吊销', tone: 'rose', active: false }
  if (isExpired(grant.expiresAt)) return { label: '已过期', tone: 'slate', active: false }
  return { label: '有效票据', tone: 'emerald', active: true }
}

function formatExpiryCountdown(expiresAt?: string | null, revokedAt?: string | null): string {
  if (revokedAt) return `已于 ${formatDateTime(revokedAt)} 终止`
  if (!expiresAt) return '长期有效 · 永不过期'

  const date = new Date(expiresAt)
  if (Number.isNaN(date.getTime()) || date.getFullYear() <= 1971) {
    return '长期有效 · 永不过期'
  }

  const diffMs = date.getTime() - nowMs.value
  if (diffMs <= 0) {
    return `已于 ${formatDateTime(expiresAt)} 到期`
  }

  const totalMinutes = Math.floor(diffMs / 60000)
  if (totalMinutes < 1) return '即将到期 (< 1 分钟)'
  if (totalMinutes < 60) return `剩余 ${totalMinutes} 分钟`

  const hours = Math.floor(totalMinutes / 60)
  const mins = totalMinutes % 60
  if (hours < 24) return `剩余 ${hours} 小时 ${mins} 分`

  const days = Math.floor(hours / 24)
  const remHours = hours % 24
  return `剩余 ${days} 天 ${remHours} 小时`
}

function getScopePills(
  allowMetrics: boolean,
  allowPTY: boolean,
  subnetPolicy?: SubnetPolicy | null,
): Array<{ label: string; tone: 'emerald' | 'cidr' | 'amber' | 'muted' }> {
  const pills: Array<{ label: string; tone: 'emerald' | 'cidr' | 'amber' | 'muted' }> = []
  if (allowMetrics) {
    pills.push({ label: '实时监控', tone: 'emerald' })
  }
  if (subnetPolicy && subnetPolicy.mode !== 'none') {
    if (subnetPolicy.mode === 'lan_auto') {
      pills.push({ label: 'LAN 自动路由', tone: 'cidr' })
    } else {
      const count = subnetPolicy.allowedRules?.length ?? 0
      pills.push({ label: count > 0 ? `CIDR 路由 (${count})` : 'CIDR 路由', tone: 'cidr' })
    }
  }
  if (allowPTY) {
    pills.push({ label: 'PTY 终端', tone: 'amber' })
  }
  if (pills.length === 0) {
    pills.push({ label: '无授权项', tone: 'muted' })
  }
  return pills
}

// Summary KPIs & Filtered Lists
const summaryStats = computed(() => ({
  activeCodes: createdCodes.value.filter((c) => getShareStatus(c).active).length,
  activeGiven: grantsGiven.value.filter((g) => getGrantStatus(g).active).length,
  activeReceived: grantsReceived.value.filter((g) => getGrantStatus(g).active).length,
}))

const filteredCreatedCodes = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return createdCodes.value.filter((item) => {
    if (onlyActive.value && !getShareStatus(item).active) return false
    if (!q) return true
    return (
      item.code.toLowerCase().includes(q) ||
      item.nodeName.toLowerCase().includes(q) ||
      item.note.toLowerCase().includes(q) ||
      (item.subnetPolicy?.allowedRules ?? []).some((r) => r.toLowerCase().includes(q))
    )
  })
})

const filteredGrantsGiven = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return grantsGiven.value.filter((grant) => {
    if (onlyActive.value && !getGrantStatus(grant).active) return false
    if (!q) return true
    return (
      grant.granteeUsername.toLowerCase().includes(q) ||
      grant.nodeName.toLowerCase().includes(q) ||
      grant.code.toLowerCase().includes(q)
    )
  })
})

const filteredGrantsReceived = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return grantsReceived.value.filter((grant) => {
    if (onlyActive.value && !getGrantStatus(grant).active) return false
    if (!q) return true
    return (
      grant.ownerUsername.toLowerCase().includes(q) ||
      grant.nodeName.toLowerCase().includes(q) ||
      grant.code.toLowerCase().includes(q)
    )
  })
})

const segmentedTabs = computed<Array<{ key: ShareTab; label: string; count: number }>>(() => [
  { key: 'created', label: '我签发的共享码', count: createdCodes.value.length },
  { key: 'given', label: '已生效授权票据', count: grantsGiven.value.length },
  { key: 'received', label: '他人共享给我', count: grantsReceived.value.length },
])
</script>

<template>
  <div class="space-y-4">
    <!-- Editorial Web Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
      <div>
        <h1 class="text-[21px] font-bold tracking-[-0.025em] text-slate-900 dark:text-slate-50">
          跨号共享票据
        </h1>
        <p class="mt-0.5 text-[12.5px] text-slate-500 dark:text-slate-400">
          基于服务端 Ed25519 签名签发最小权限跨账号访问凭证，颗粒度管控实时监控、LAN/CIDR 路由与 PTY 终端授权，支持秒级吊销。
        </p>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] bg-white px-3.5 text-[12.5px] font-semibold text-slate-900 whitespace-nowrap shadow-[0_1px_2px_rgba(15,23,42,0.03)] transition-colors hover:bg-slate-50 disabled:opacity-50 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-100 dark:shadow-none dark:hover:bg-white/[0.05]"
          :disabled="loading"
          @click="loadAll"
        >
          <RefreshCw class="h-3.5 w-3.5" :class="loading ? 'animate-spin' : ''" />
          刷新记录
        </button>

        <button
          type="button"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-[#0F172A] bg-[#0F172A] px-3.5 text-[12.5px] font-semibold text-white whitespace-nowrap shadow-[0_1px_2px_rgba(15,23,42,0.14)] transition-colors hover:bg-slate-800 dark:border-[#F8FAFC] dark:bg-[#F8FAFC] dark:text-[#090B0E] dark:shadow-none dark:hover:bg-slate-200"
          @click="openCreateDialog()"
        >
          <Plus class="h-3.5 w-3.5 stroke-[2.2]" />
          签发共享票据
        </button>
      </div>
    </div>

    <!-- Clean Inline SM-XXXX-XXXX / sshmon:// Redeem Bar -->
    <section
      class="rounded-[12px] border border-slate-900/[0.075] bg-white px-[17px] py-3.5 shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
    >
      <div class="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
        <div class="min-w-0">
          <div class="flex flex-wrap items-center gap-2">
            <KeyRound class="h-4 w-4 shrink-0 text-emerald-600 dark:text-emerald-400" />
            <span class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
              兑换共享码或唤醒链接
            </span>
            <span
              v-if="isLinkInput && parsedRedeemCode"
              class="inline-flex items-center gap-1 rounded-full border border-emerald-600/20 bg-emerald-50 px-2 py-0.5 font-mono text-[11px] font-semibold text-emerald-700 dark:border-emerald-400/25 dark:bg-emerald-500/12 dark:text-emerald-300"
            >
              <Sparkles class="h-3 w-3" />
              已识别 {{ parsedRedeemCode }}
            </span>
          </div>
          <p class="mt-0.5 text-[12px] text-slate-500 dark:text-slate-400">
            粘贴协作方提供的
            <code class="rounded bg-slate-100 px-1 py-0.5 font-mono text-[11px] text-slate-700 dark:bg-white/[0.07] dark:text-slate-300">
              SM-XXXX-XXXX
            </code>
            共享码或完整
            <code class="rounded bg-slate-100 px-1 py-0.5 font-mono text-[11px] text-slate-700 dark:bg-white/[0.07] dark:text-slate-300">
              sshmon://share/...
            </code>
            邀请链接即可立即接入节点。
          </p>
        </div>

        <form
          class="flex w-full flex-col gap-2 sm:flex-row lg:w-auto lg:min-w-[460px]"
          @submit.prevent="handleRedeem"
        >
          <input
            v-model="redeemRawInput"
            type="text"
            placeholder="输入 SM-8K2P-9X4A 或粘贴 sshmon://share/..."
            class="h-[34px] flex-1 rounded-[8px] border border-slate-900/[0.12] bg-[#F8FAFC] px-3 font-mono text-[12.5px] tabular-nums text-slate-900 placeholder:font-sans placeholder:text-slate-400 focus:border-slate-900/35 focus:bg-white focus:outline-none dark:border-white/[0.12] dark:bg-[#0B0E13] dark:text-slate-100 dark:placeholder:text-slate-500 dark:focus:border-emerald-400/50"
          />
          <button
            type="submit"
            :disabled="redeeming || !parsedRedeemCode"
            class="inline-flex h-[34px] shrink-0 items-center justify-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] bg-white px-3.5 text-[12.5px] font-semibold text-slate-900 whitespace-nowrap transition-colors hover:bg-slate-50 disabled:cursor-not-allowed disabled:opacity-45 dark:border-white/[0.15] dark:bg-[#1E2430] dark:text-slate-100 dark:hover:bg-white/[0.1]"
          >
            <Ticket class="h-3.5 w-3.5 text-emerald-600 dark:text-emerald-400" />
            {{ redeeming ? '正在兑换...' : '立即兑换接入' }}
          </button>
        </form>
      </div>

      <!-- Subtle Tabular Summary Strip -->
      <div
        class="mt-3 flex flex-wrap items-center justify-between gap-3 border-t border-[#EEF1F5] pt-2.5 text-[11.5px] tabular-nums text-slate-500 dark:border-white/[0.06] dark:text-slate-400"
      >
        <div class="flex flex-wrap items-center gap-x-5 gap-y-1">
          <span>
            可共享自有节点:
            <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
              {{ ownedNodes.length }}
            </strong>
            台
          </span>
          <span>
            生效中共享码:
            <strong class="font-mono font-semibold text-emerald-600 dark:text-emerald-400">
              {{ summaryStats.activeCodes }}
            </strong>
            个
          </span>
          <span>
            已签发有效票据:
            <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
              {{ summaryStats.activeGiven }}
            </strong>
            份
          </span>
          <span>
            他人共享接入:
            <strong class="font-mono font-semibold text-slate-900 dark:text-slate-100">
              {{ summaryStats.activeReceived }}
            </strong>
            台
          </span>
        </div>
        <span class="font-mono text-[11px] text-slate-400 dark:text-slate-500">
          Ed25519 零信任票据鉴权 · 吊销经 WSS 秒级生效
        </span>
      </div>
    </section>

    <!-- Error Alert -->
    <div
      v-if="errorMsg"
      class="flex items-center justify-between gap-3 rounded-[10px] border border-rose-500/25 bg-rose-50/80 px-4 py-2.5 text-[12.5px] text-rose-700 dark:border-rose-400/25 dark:bg-rose-500/10 dark:text-rose-300"
    >
      <span>{{ errorMsg }}</span>
      <button
        type="button"
        class="rounded border border-rose-500/30 px-2.5 py-1 text-[11.5px] font-semibold whitespace-nowrap hover:bg-rose-100 dark:hover:bg-rose-500/20"
        @click="loadAll"
      >
        重新加载
      </button>
    </div>

    <!-- Unified Crisp Table Card -->
    <section
      class="overflow-hidden rounded-[12px] border border-slate-900/[0.075] bg-white shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:border-white/[0.075] dark:bg-[#141820] dark:shadow-none"
    >
      <!-- Integrated Toolbar: Concentric Segmented Tabs + Search -->
      <div
        class="flex flex-col gap-2.5 border-b border-[#EEF1F5] px-4 py-2.5 lg:flex-row lg:items-center lg:justify-between dark:border-white/[0.06]"
      >
        <div
          class="inline-flex flex-wrap items-center gap-[2px] rounded-[8px] bg-[#F1F5F9] p-[3px] tabular-nums dark:border dark:border-white/[0.06] dark:bg-[#0B0E13]"
        >
          <button
            v-for="tab in segmentedTabs"
            :key="tab.key"
            type="button"
            class="inline-flex items-center gap-1.5 rounded-[5px] px-2.5 py-[4.5px] text-[12px] whitespace-nowrap transition-colors"
            :class="
              activeTab === tab.key
                ? 'bg-white font-semibold text-slate-900 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:bg-[#1E2430] dark:text-slate-50 dark:shadow-none'
                : 'font-medium text-slate-600 hover:text-slate-900 dark:text-slate-400 dark:hover:text-slate-200'
            "
            @click="activeTab = tab.key"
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
          <div class="relative min-w-[200px] flex-1 sm:w-56 sm:flex-initial">
            <Search
              class="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-slate-400 dark:text-slate-500"
            />
            <input
              v-model="searchQuery"
              type="text"
              placeholder="搜索共享码、节点或协作账号..."
              class="h-[30px] w-full rounded-[7px] border border-slate-900/[0.09] bg-[#F8FAFC] pr-3 pl-8 text-[12px] text-slate-900 placeholder:text-slate-400 focus:border-slate-900/30 focus:bg-white focus:outline-none dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-100 dark:placeholder:text-slate-500 dark:focus:border-emerald-400/40"
            />
          </div>

          <button
            type="button"
            class="inline-flex h-[30px] items-center gap-1.5 rounded-[7px] border px-2.5 text-[12px] font-medium whitespace-nowrap transition-colors"
            :class="
              onlyActive
                ? 'border-emerald-600/30 bg-emerald-50 text-emerald-700 dark:border-emerald-400/30 dark:bg-emerald-500/12 dark:text-emerald-300'
                : 'border-slate-900/[0.09] bg-white text-slate-600 hover:bg-slate-50 dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-400 dark:hover:bg-white/[0.05]'
            "
            @click="onlyActive = !onlyActive"
          >
            <span
              class="h-1.5 w-1.5 rounded-full"
              :class="onlyActive ? 'bg-emerald-500' : 'bg-slate-300 dark:bg-slate-600'"
            />
            仅看有效
          </button>
        </div>
      </div>

      <!-- TAB 1: Created Share Codes -->
      <div v-if="activeTab === 'created'" class="overflow-x-auto">
        <table class="w-full min-w-[920px] border-collapse text-left tabular-nums">
          <thead>
            <tr
              class="h-[36px] border-b border-[#EEF1F5] bg-[#FAFBFD] text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:border-white/[0.06] dark:bg-white/[0.02] dark:text-slate-400"
            >
              <th class="w-[24%] px-4 whitespace-nowrap">共享码与一键唤醒链接</th>
              <th class="w-[16%] px-4 whitespace-nowrap">目标组网节点</th>
              <th class="w-[21%] px-4 whitespace-nowrap">颗粒度权限范围</th>
              <th class="w-[14%] px-4 whitespace-nowrap">兑换用量 · 会话</th>
              <th class="w-[15%] px-4 whitespace-nowrap">状态与到期倒计时</th>
              <th class="w-[10%] px-4 text-right whitespace-nowrap">操作</th>
            </tr>
          </thead>

          <tbody>
            <tr v-if="loading && createdCodes.length === 0">
              <td colspan="6" class="px-4 py-12 text-center text-[13px] text-slate-500 dark:text-slate-400">
                正在读取已签发的共享码列表...
              </td>
            </tr>

            <tr v-else-if="filteredCreatedCodes.length === 0">
              <td colspan="6" class="px-4 py-12 text-center">
                <div class="mx-auto max-w-md space-y-1.5">
                  <Share2 class="mx-auto h-6 w-6 text-slate-400 dark:text-slate-500" />
                  <p class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                    {{ searchQuery || onlyActive ? '没有匹配筛选条件的共享码' : '暂未签发任何跨号共享码' }}
                  </p>
                  <p class="text-[12px] text-slate-500 dark:text-slate-400">
                    点击右上角「+ 签发共享票据」可为任意自有节点生成限时、限次数的安全访问码。
                  </p>
                </div>
              </td>
            </tr>

            <tr
              v-for="item in filteredCreatedCodes"
              :key="item.id"
              class="h-[58px] border-b border-[#EEF1F5] transition-colors last:border-b-0 hover:bg-slate-50/70 dark:border-white/[0.06] dark:hover:bg-white/[0.02]"
              :class="!getShareStatus(item).active ? 'opacity-70' : ''"
            >
              <!-- Code + Copy Code + Copy sshmon:// URL + Note -->
              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-1.5">
                  <code
                    class="rounded-[5px] border border-slate-900/[0.09] bg-[#F8FAFC] px-2 py-0.5 font-mono text-[12px] font-semibold text-slate-900 dark:border-white/[0.1] dark:bg-[#0B0E13] dark:text-emerald-300"
                  >
                    {{ item.code }}
                  </code>

                  <button
                    type="button"
                    class="inline-flex h-[24px] items-center gap-1 rounded-[5px] border border-slate-900/[0.08] bg-white px-1.5 text-[11px] font-medium text-slate-600 whitespace-nowrap transition-colors hover:bg-slate-50 hover:text-slate-900 dark:border-white/[0.08] dark:bg-[#141820] dark:text-slate-300 dark:hover:bg-white/[0.06]"
                    title="复制共享码"
                    @click="copyText(item.code, `code-${item.id}`, '共享码')"
                  >
                    <Check v-if="copiedKey === `code-${item.id}`" class="h-3 w-3 text-emerald-500" />
                    <Copy v-else class="h-3 w-3" />
                    <span>复制码</span>
                  </button>

                  <button
                    v-if="item.shareUrl"
                    type="button"
                    class="inline-flex h-[24px] items-center gap-1 rounded-[5px] border border-slate-900/[0.08] bg-white px-1.5 text-[11px] font-medium text-slate-600 whitespace-nowrap transition-colors hover:bg-slate-50 hover:text-slate-900 dark:border-white/[0.08] dark:bg-[#141820] dark:text-slate-300 dark:hover:bg-white/[0.06]"
                    title="复制 sshmon:// 客户端唤醒链接"
                    @click="copyText(item.shareUrl, `url-${item.id}`, '唤醒链接')"
                  >
                    <Check v-if="copiedKey === `url-${item.id}`" class="h-3 w-3 text-emerald-500" />
                    <Link2 v-else class="h-3 w-3" />
                    <span>链接</span>
                  </button>
                </div>

                <div
                  v-if="item.note"
                  class="mt-1 max-w-[260px] truncate text-[11.5px] text-slate-500 dark:text-slate-400"
                  :title="item.note"
                >
                  {{ item.note }}
                </div>
              </td>

              <!-- Target Node -->
              <td class="px-4 py-2.5 align-middle">
                <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                  {{ item.nodeName || item.nodeId.slice(0, 8) }}
                </div>
                <div class="font-mono text-[11px] text-slate-400 dark:text-slate-500">
                  签发于 {{ formatDateTime(item.createdAt) }}
                </div>
              </td>

              <!-- Granular Scope Pills -->
              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-1">
                  <span
                    v-for="(pill, idx) in getScopePills(
                      item.allowHostMetrics,
                      item.allowHostPTY,
                      item.subnetPolicy,
                    )"
                    :key="idx"
                    class="rounded-[4px] px-1.5 py-0.5 text-[10.5px] font-medium whitespace-nowrap"
                    :class="
                      pill.tone === 'emerald'
                        ? 'bg-emerald-50 text-emerald-700 dark:bg-emerald-500/15 dark:text-emerald-300'
                        : pill.tone === 'amber'
                          ? 'bg-amber-100/80 font-semibold text-amber-800 dark:bg-amber-500/15 dark:text-amber-300'
                          : pill.tone === 'cidr'
                            ? 'border border-slate-900/[0.08] bg-[#F1F5F9] font-mono text-slate-700 dark:border-white/[0.09] dark:bg-white/[0.06] dark:text-slate-200'
                            : 'bg-slate-100 text-slate-500 dark:bg-white/[0.05] dark:text-slate-400'
                    "
                  >
                    {{ pill.label }}
                  </span>
                </div>
                <div
                  v-if="
                    item.subnetPolicy?.mode === 'custom_list' &&
                    (item.subnetPolicy.allowedRules?.length ?? 0) > 0
                  "
                  class="mt-1 max-w-[220px] truncate font-mono text-[11px] text-slate-500 dark:text-slate-400"
                  :title="(item.subnetPolicy.allowedRules ?? []).join(', ')"
                >
                  {{ (item.subnetPolicy.allowedRules ?? []).join(', ') }}
                </div>
              </td>

              <!-- Usage Ratio & Session Cap -->
              <td class="px-4 py-2.5 align-middle">
                <div class="space-y-1">
                  <div class="flex items-center gap-2 font-mono text-[12px]">
                    <span class="font-semibold text-slate-900 dark:text-slate-100">
                      {{ item.usedCount }}
                    </span>
                    <span class="text-slate-400">/</span>
                    <span class="text-slate-600 dark:text-slate-300">
                      {{ item.maxUses === 0 ? '不限人数' : `${item.maxUses} 人` }}
                    </span>
                  </div>
                  <div
                    v-if="item.maxUses > 0"
                    class="h-[4px] w-24 overflow-hidden rounded-full bg-[#EEF2F6] dark:bg-white/[0.08]"
                  >
                    <div
                      class="h-full rounded-full"
                      :class="
                        item.usedCount >= item.maxUses
                          ? 'bg-amber-500'
                          : 'bg-slate-900 dark:bg-emerald-400'
                      "
                      :style="{
                        width: `${Math.min(100, Math.round((item.usedCount / item.maxUses) * 100))}%`,
                      }"
                    />
                  </div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400">
                    单票据会话: {{ item.maxSessions === 0 ? '不限次' : `上限 ${item.maxSessions} 次` }}
                  </div>
                </div>
              </td>

              <!-- Status & Expiry Countdown -->
              <td class="px-4 py-2.5 align-middle">
                <div class="space-y-1">
                  <span
                    class="inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[11px] font-semibold whitespace-nowrap"
                    :class="
                      getShareStatus(item).tone === 'emerald'
                        ? 'border border-emerald-600/20 bg-emerald-50 text-emerald-700 dark:border-emerald-400/25 dark:bg-emerald-500/12 dark:text-emerald-300'
                        : getShareStatus(item).tone === 'amber'
                          ? 'border border-amber-500/25 bg-amber-50 text-amber-700 dark:border-amber-400/25 dark:bg-amber-500/12 dark:text-amber-300'
                          : getShareStatus(item).tone === 'rose'
                            ? 'border border-rose-500/25 bg-rose-50 text-rose-700 dark:border-rose-400/25 dark:bg-rose-500/12 dark:text-rose-300'
                            : 'bg-slate-100 text-slate-500 dark:bg-white/[0.06] dark:text-slate-400'
                    "
                  >
                    <span
                      class="h-1.5 w-1.5 rounded-full"
                      :class="
                        getShareStatus(item).tone === 'emerald'
                          ? 'bg-emerald-500'
                          : getShareStatus(item).tone === 'amber'
                            ? 'bg-amber-500'
                            : getShareStatus(item).tone === 'rose'
                              ? 'bg-rose-500'
                              : 'bg-slate-400'
                      "
                    />
                    {{ getShareStatus(item).label }}
                  </span>

                  <div class="font-mono text-[11px] text-slate-500 dark:text-slate-400">
                    {{ formatExpiryCountdown(item.expiresAt, item.revokedAt) }}
                  </div>
                </div>
              </td>

              <!-- Actions -->
              <td class="px-4 py-2.5 text-right align-middle">
                <button
                  v-if="!item.revokedAt"
                  type="button"
                  class="inline-flex h-[28px] items-center gap-1 rounded-[6px] border border-slate-900/[0.13] bg-white px-2.5 text-[12px] font-medium text-slate-700 whitespace-nowrap transition-colors hover:border-rose-500/35 hover:bg-rose-50 hover:text-rose-600 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-200 dark:hover:border-rose-400/35 dark:hover:bg-rose-500/15 dark:hover:text-rose-400"
                  @click="askRevokeCode(item)"
                >
                  <Ban class="h-3 w-3" />
                  吊销共享码
                </button>
                <span v-else class="text-[11.5px] text-slate-400 whitespace-nowrap dark:text-slate-500">
                  已终止
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <!-- TAB 2: Grants Given -->
      <div v-else-if="activeTab === 'given'" class="overflow-x-auto">
        <table class="w-full min-w-[900px] border-collapse text-left tabular-nums">
          <thead>
            <tr
              class="h-[36px] border-b border-[#EEF1F5] bg-[#FAFBFD] text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:border-white/[0.06] dark:bg-white/[0.02] dark:text-slate-400"
            >
              <th class="w-[20%] px-4 whitespace-nowrap">被授权协作方</th>
              <th class="w-[20%] px-4 whitespace-nowrap">关联节点与来源码</th>
              <th class="w-[22%] px-4 whitespace-nowrap">颗粒度权限范围</th>
              <th class="w-[13%] px-4 whitespace-nowrap">累计会话用量</th>
              <th class="w-[15%] px-4 whitespace-nowrap">状态与到期倒计时</th>
              <th class="w-[10%] px-4 text-right whitespace-nowrap">操作</th>
            </tr>
          </thead>

          <tbody>
            <tr v-if="filteredGrantsGiven.length === 0">
              <td colspan="6" class="px-4 py-12 text-center text-[12.5px] text-slate-500 dark:text-slate-400">
                {{ searchQuery || onlyActive ? '没有匹配筛选条件的已生效授权票据' : '暂无其他用户兑换您的共享码' }}
              </td>
            </tr>

            <tr
              v-for="grant in filteredGrantsGiven"
              :key="grant.id"
              class="h-[58px] border-b border-[#EEF1F5] transition-colors last:border-b-0 hover:bg-slate-50/70 dark:border-white/[0.06] dark:hover:bg-white/[0.02]"
              :class="!getGrantStatus(grant).active ? 'opacity-70' : ''"
            >
              <td class="px-4 py-2.5 align-middle">
                <div class="font-mono text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                  @{{ grant.granteeUsername }}
                </div>
                <div class="font-mono text-[11px] text-slate-400 dark:text-slate-500">
                  兑换于 {{ formatDateTime(grant.createdAt) }}
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                  {{ grant.nodeName }}
                </div>
                <code class="font-mono text-[11px] text-slate-500 dark:text-slate-400">
                  {{ grant.code }}
                </code>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-1">
                  <span
                    v-for="(pill, idx) in getScopePills(
                      grant.allowHostMetrics,
                      grant.allowHostPTY,
                      grant.subnetPolicy,
                    )"
                    :key="idx"
                    class="rounded-[4px] px-1.5 py-0.5 text-[10.5px] font-medium whitespace-nowrap"
                    :class="
                      pill.tone === 'emerald'
                        ? 'bg-emerald-50 text-emerald-700 dark:bg-emerald-500/15 dark:text-emerald-300'
                        : pill.tone === 'amber'
                          ? 'bg-amber-100/80 font-semibold text-amber-800 dark:bg-amber-500/15 dark:text-amber-300'
                          : pill.tone === 'cidr'
                            ? 'border border-slate-900/[0.08] bg-[#F1F5F9] font-mono text-slate-700 dark:border-white/[0.09] dark:bg-white/[0.06] dark:text-slate-200'
                            : 'bg-slate-100 text-slate-500 dark:bg-white/[0.05] dark:text-slate-400'
                    "
                  >
                    {{ pill.label }}
                  </span>
                </div>
                <div
                  v-if="
                    grant.subnetPolicy?.mode === 'custom_list' &&
                    (grant.subnetPolicy.allowedRules?.length ?? 0) > 0
                  "
                  class="mt-1 max-w-[220px] truncate font-mono text-[11px] text-slate-500 dark:text-slate-400"
                >
                  {{ (grant.subnetPolicy.allowedRules ?? []).join(', ') }}
                </div>
              </td>

              <td class="px-4 py-2.5 font-mono text-[12px] align-middle">
                <span class="font-semibold text-slate-900 dark:text-slate-100">
                  {{ grant.usedSessions }}
                </span>
                <span class="text-slate-400"> / </span>
                <span class="text-slate-600 dark:text-slate-300">
                  {{ grant.maxSessions === 0 ? '不限次' : `${grant.maxSessions} 次` }}
                </span>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="space-y-1">
                  <span
                    class="inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[11px] font-semibold whitespace-nowrap"
                    :class="
                      getGrantStatus(grant).tone === 'emerald'
                        ? 'border border-emerald-600/20 bg-emerald-50 text-emerald-700 dark:border-emerald-400/25 dark:bg-emerald-500/12 dark:text-emerald-300'
                        : getGrantStatus(grant).tone === 'rose'
                          ? 'border border-rose-500/25 bg-rose-50 text-rose-700 dark:border-rose-400/25 dark:bg-rose-500/12 dark:text-rose-300'
                          : 'bg-slate-100 text-slate-500 dark:bg-white/[0.06] dark:text-slate-400'
                    "
                  >
                    <span
                      class="h-1.5 w-1.5 rounded-full"
                      :class="
                        getGrantStatus(grant).tone === 'emerald'
                          ? 'bg-emerald-500'
                          : getGrantStatus(grant).tone === 'rose'
                            ? 'bg-rose-500'
                            : 'bg-slate-400'
                      "
                    />
                    {{ getGrantStatus(grant).label }}
                  </span>
                  <div class="font-mono text-[11px] text-slate-500 dark:text-slate-400">
                    {{ formatExpiryCountdown(grant.expiresAt, grant.revokedAt) }}
                  </div>
                </div>
              </td>

              <td class="px-4 py-2.5 text-right align-middle">
                <button
                  v-if="!grant.revokedAt"
                  type="button"
                  class="inline-flex h-[28px] items-center gap-1 rounded-[6px] border border-slate-900/[0.13] bg-white px-2.5 text-[12px] font-medium text-slate-700 whitespace-nowrap transition-colors hover:border-rose-500/35 hover:bg-rose-50 hover:text-rose-600 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-200 dark:hover:border-rose-400/35 dark:hover:bg-rose-500/15 dark:hover:text-rose-400"
                  @click="askRevokeGrant(grant, false)"
                >
                  <UserMinus class="h-3 w-3" />
                  吊销票据
                </button>
                <span v-else class="text-[11.5px] text-slate-400 whitespace-nowrap dark:text-slate-500">
                  已吊销
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <!-- TAB 3: Grants Received -->
      <div v-else class="overflow-x-auto">
        <table class="w-full min-w-[920px] border-collapse text-left tabular-nums">
          <thead>
            <tr
              class="h-[36px] border-b border-[#EEF1F5] bg-[#FAFBFD] text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:border-white/[0.06] dark:bg-white/[0.02] dark:text-slate-400"
            >
              <th class="w-[22%] px-4 whitespace-nowrap">共享节点与归属账号</th>
              <th class="w-[22%] px-4 whitespace-nowrap">获授权限范围</th>
              <th class="w-[16%] px-4 whitespace-nowrap">签名授权凭证</th>
              <th class="w-[12%] px-4 whitespace-nowrap">会话用量</th>
              <th class="w-[15%] px-4 whitespace-nowrap">状态与到期倒计时</th>
              <th class="w-[13%] px-4 text-right whitespace-nowrap">操作</th>
            </tr>
          </thead>

          <tbody>
            <tr v-if="filteredGrantsReceived.length === 0">
              <td colspan="6" class="px-4 py-12 text-center text-[12.5px] text-slate-500 dark:text-slate-400">
                {{
                  searchQuery || onlyActive
                    ? '没有匹配筛选条件的外部共享节点'
                    : '暂未接入外部共享设备，可在上方兑换栏输入 SM-XXXX-XXXX 共享码接入'
                }}
              </td>
            </tr>

            <tr
              v-for="grant in filteredGrantsReceived"
              :key="grant.id"
              class="h-[58px] border-b border-[#EEF1F5] transition-colors last:border-b-0 hover:bg-slate-50/70 dark:border-white/[0.06] dark:hover:bg-white/[0.02]"
              :class="!getGrantStatus(grant).active ? 'opacity-70' : ''"
            >
              <td class="px-4 py-2.5 align-middle">
                <div class="flex items-center gap-1.5">
                  <span class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                    {{ grant.nodeName }}
                  </span>
                  <span
                    class="rounded-[5px] bg-indigo-50 px-1.5 py-0.5 text-[10.5px] font-semibold text-indigo-600 whitespace-nowrap dark:bg-indigo-500/15 dark:text-indigo-300"
                  >
                    @{{ grant.ownerUsername }}
                  </span>
                </div>
                <div class="mt-0.5 font-mono text-[11px] text-slate-400 dark:text-slate-500">
                  来源码 {{ grant.code }}
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-1">
                  <span
                    v-for="(pill, idx) in getScopePills(
                      grant.allowHostMetrics,
                      grant.allowHostPTY,
                      grant.subnetPolicy,
                    )"
                    :key="idx"
                    class="rounded-[4px] px-1.5 py-0.5 text-[10.5px] font-medium whitespace-nowrap"
                    :class="
                      pill.tone === 'emerald'
                        ? 'bg-emerald-50 text-emerald-700 dark:bg-emerald-500/15 dark:text-emerald-300'
                        : pill.tone === 'amber'
                          ? 'bg-amber-100/80 font-semibold text-amber-800 dark:bg-amber-500/15 dark:text-amber-300'
                          : pill.tone === 'cidr'
                            ? 'border border-slate-900/[0.08] bg-[#F1F5F9] font-mono text-slate-700 dark:border-white/[0.09] dark:bg-white/[0.06] dark:text-slate-200'
                            : 'bg-slate-100 text-slate-500 dark:bg-white/[0.05] dark:text-slate-400'
                    "
                  >
                    {{ pill.label }}
                  </span>
                </div>
                <div
                  v-if="
                    grant.subnetPolicy?.mode === 'custom_list' &&
                    (grant.subnetPolicy.allowedRules?.length ?? 0) > 0
                  "
                  class="mt-1 max-w-[220px] truncate font-mono text-[11px] text-slate-500 dark:text-slate-400"
                >
                  {{ (grant.subnetPolicy.allowedRules ?? []).join(', ') }}
                </div>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <span
                  v-if="grant.grantTicket"
                  class="inline-flex items-center gap-1 rounded-[5px] border border-slate-900/[0.08] bg-[#F8FAFC] px-2 py-0.5 font-mono text-[11px] text-slate-700 whitespace-nowrap dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-300"
                >
                  <ShieldCheck class="h-3 w-3 text-emerald-500" />
                  Ed25519 已签发
                </span>
                <span v-else class="font-mono text-[11.5px] text-slate-400">—</span>
              </td>

              <td class="px-4 py-2.5 font-mono text-[12px] align-middle">
                <span class="font-semibold text-slate-900 dark:text-slate-100">
                  {{ grant.usedSessions }}
                </span>
                <span class="text-slate-400"> / </span>
                <span class="text-slate-600 dark:text-slate-300">
                  {{ grant.maxSessions === 0 ? '不限次' : `${grant.maxSessions} 次` }}
                </span>
              </td>

              <td class="px-4 py-2.5 align-middle">
                <div class="space-y-1">
                  <span
                    class="inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[11px] font-semibold whitespace-nowrap"
                    :class="
                      getGrantStatus(grant).tone === 'emerald'
                        ? 'border border-emerald-600/20 bg-emerald-50 text-emerald-700 dark:border-emerald-400/25 dark:bg-emerald-500/12 dark:text-emerald-300'
                        : getGrantStatus(grant).tone === 'rose'
                          ? 'border border-rose-500/25 bg-rose-50 text-rose-700 dark:border-rose-400/25 dark:bg-rose-500/12 dark:text-rose-300'
                          : 'bg-slate-100 text-slate-500 dark:bg-white/[0.06] dark:text-slate-400'
                    "
                  >
                    <span
                      class="h-1.5 w-1.5 rounded-full"
                      :class="
                        getGrantStatus(grant).tone === 'emerald'
                          ? 'bg-emerald-500'
                          : getGrantStatus(grant).tone === 'rose'
                            ? 'bg-rose-500'
                            : 'bg-slate-400'
                      "
                    />
                    {{ getGrantStatus(grant).label }}
                  </span>
                  <div class="font-mono text-[11px] text-slate-500 dark:text-slate-400">
                    {{ formatExpiryCountdown(grant.expiresAt, grant.revokedAt) }}
                  </div>
                </div>
              </td>

              <td class="px-4 py-2.5 text-right align-middle">
                <div class="inline-flex items-center justify-end gap-1.5 whitespace-nowrap">
                  <button
                    v-if="getGrantStatus(grant).active"
                    type="button"
                    class="inline-flex h-[28px] items-center rounded-[6px] border border-slate-900/[0.13] bg-white px-2.5 text-[12px] font-medium text-slate-900 whitespace-nowrap transition-colors hover:bg-slate-50 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-100 dark:hover:bg-white/[0.06]"
                    @click="router.push('/my-nodes')"
                  >
                    查看节点
                  </button>
                  <button
                    v-if="!grant.revokedAt"
                    type="button"
                    class="inline-flex h-[28px] items-center rounded-[6px] border border-slate-900/[0.09] bg-[#F8FAFC] px-2.5 text-[12px] font-medium text-slate-600 whitespace-nowrap transition-colors hover:border-rose-500/35 hover:bg-rose-50 hover:text-rose-600 dark:border-white/[0.09] dark:bg-[#0B0E13] dark:text-slate-300 dark:hover:border-rose-400/35 dark:hover:bg-rose-500/15 dark:hover:text-rose-400"
                    @click="askRevokeGrant(grant, true)"
                  >
                    退出共享
                  </button>
                  <span v-else class="text-[11.5px] text-slate-400 dark:text-slate-500">已失效</span>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>

    <!-- Create Share Ticket Modal -->
    <Dialog v-model:open="createOpen">
      <DialogContent class="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>签发跨号共享访问票据</DialogTitle>
          <DialogDescription>
            设定细粒度权限边界、兑换上限与到期时间，由服务端签发一次性或多人数可兑换的加密共享码。
          </DialogDescription>
        </DialogHeader>

        <!-- Success Result View inside Modal -->
        <div v-if="newlyCreatedShare" class="space-y-4 py-1">
          <div
            class="flex items-start gap-2.5 rounded-[9px] border border-emerald-600/25 bg-emerald-50/70 px-3.5 py-3 text-[12.5px] text-emerald-800 dark:border-emerald-400/25 dark:bg-emerald-500/12 dark:text-emerald-300"
          >
            <ShieldCheck class="mt-0.5 h-4 w-4 shrink-0" />
            <span>
              共享票据已签发成功！接收方可在 Web 控制台或客户端直接粘贴下方共享码或一键唤醒链接完成接入。
            </span>
          </div>

          <div
            class="space-y-3 rounded-[10px] border border-slate-900/[0.08] bg-[#F8FAFC] p-4 dark:border-white/[0.08] dark:bg-[#0B0E13]"
          >
            <div class="space-y-1.5">
              <Label class="text-xs text-slate-500 dark:text-slate-400">跨账号共享码</Label>
              <div class="flex items-center gap-2">
                <Input
                  :model-value="newlyCreatedShare.code"
                  readonly
                  class="font-mono font-bold text-emerald-700 dark:text-emerald-300"
                />
                <Button
                  type="button"
                  variant="secondary"
                  class="shrink-0 whitespace-nowrap"
                  @click="copyText(newlyCreatedShare.code, 'modal-code', '共享码')"
                >
                  <Copy class="h-4 w-4" />
                  复制共享码
                </Button>
              </div>
            </div>

            <div class="space-y-1.5">
              <Label class="text-xs text-slate-500 dark:text-slate-400">客户端一键唤醒链接</Label>
              <div class="flex items-center gap-2">
                <Input
                  :model-value="newlyCreatedShare.shareUrl"
                  readonly
                  class="font-mono text-xs"
                />
                <Button
                  type="button"
                  variant="secondary"
                  class="shrink-0 whitespace-nowrap"
                  @click="copyText(newlyCreatedShare.shareUrl, 'modal-url', '共享链接')"
                >
                  <Link2 class="h-4 w-4" />
                  复制链接
                </Button>
              </div>
            </div>
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" @click="newlyCreatedShare = null">
              继续签发另一个
            </Button>
            <Button type="button" @click="createOpen = false">完成</Button>
          </DialogFooter>
        </div>

        <!-- Creation Form -->
        <form v-else class="space-y-4" @submit.prevent="handleCreateShare">
          <div
            v-if="ownedNodes.length === 0"
            class="flex items-start gap-2 rounded-[8px] border border-amber-500/25 bg-amber-50/80 px-3.5 py-2.5 text-[12px] text-amber-800 dark:border-amber-400/25 dark:bg-amber-500/12 dark:text-amber-300"
          >
            <AlertTriangle class="mt-0.5 h-4 w-4 shrink-0" />
            <span>当前账号下暂无已注册的自有节点，请先在客户端登录并接入组网节点后再签发共享票据。</span>
          </div>

          <div class="grid gap-3.5 sm:grid-cols-2">
            <div class="space-y-1.5">
              <Label>选择要共享的自有节点</Label>
              <NativeSelect v-model="selectedNodeId" :disabled="ownedNodes.length === 0">
                <option v-if="ownedNodes.length === 0" value="">暂无可用节点</option>
                <option v-for="n in ownedNodes" :key="n.id" :value="n.id">
                  {{ n.name }} ({{ n.online ? '在线' : '离线' }})
                </option>
              </NativeSelect>
            </div>

            <div class="space-y-1.5">
              <Label for="share-note">协作备注说明</Label>
              <Input
                id="share-note"
                v-model="shareNote"
                placeholder="例如: 临时授权运维排查线上网关"
              />
            </div>
          </div>

          <!-- Independent Host Scope Switches -->
          <div class="space-y-2">
            <span class="text-[12px] font-semibold text-slate-800 dark:text-slate-200">
              本机能力授权边界
            </span>

            <div
              class="flex items-center justify-between gap-4 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3 dark:border-white/[0.08] dark:bg-[#0B0E13]"
            >
              <div>
                <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                  授予实时监控只读权限
                </div>
                <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
                  允许协作方查看该节点的 CPU、内存、磁盘、温度与网络吞吐指标
                </p>
              </div>
              <Switch v-model="shareAllowMetrics" />
            </div>

            <div
              class="space-y-2 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3 dark:border-white/[0.08] dark:bg-[#0B0E13]"
            >
              <div class="flex items-center justify-between gap-4">
                <div>
                  <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                    授予本机 PTY 交互终端权限
                  </div>
                  <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
                    默认关闭；仅在完全信任协作方时才开启本机交互式 Shell 访问
                  </p>
                </div>
                <Switch v-model="shareAllowPTY" />
              </div>

              <div
                class="flex items-start gap-2 rounded-[7px] border px-3 py-2 text-[11.5px]"
                :class="
                  shareAllowPTY
                    ? 'border-amber-500/30 bg-amber-50/90 text-amber-800 dark:border-amber-400/30 dark:bg-amber-500/15 dark:text-amber-300'
                    : 'border-slate-900/[0.06] bg-white text-slate-500 dark:border-white/[0.06] dark:bg-[#141820] dark:text-slate-400'
                "
              >
                <AlertTriangle class="mt-0.5 h-3.5 w-3.5 shrink-0" />
                <span>
                  {{
                    shareAllowPTY
                      ? '高危权限已开启：兑换此共享码的协作方将可直接打开该节点的本机交互式 Shell 终端。'
                      : '最小权限建议：保持关闭时，对方仅能使用实时监控或下方限定的内网 CIDR 转发，无法进入本机 Shell。'
                  }}
                </span>
              </div>
            </div>
          </div>

          <!-- Subnet Access Selector -->
          <SubnetRulesEditor
            :mode="shareSubnetMode"
            :rules="shareSubnetRules"
            :lan-subnets="selectedNodeObj?.lanSubnets ?? []"
            context="share"
            @update:mode="(m) => (shareSubnetMode = m)"
            @update:rules="(r) => (shareSubnetRules = r)"
          />

          <!-- Usage & Expiry Controls -->
          <div class="grid gap-3 sm:grid-cols-3 pt-0.5 tabular-nums">
            <div class="space-y-1.5">
              <Label>最大兑换人数</Label>
              <NativeSelect v-model="maxUsesPreset">
                <option value="1">1 人（单人专属）</option>
                <option value="5">5 人</option>
                <option value="10">10 人</option>
                <option value="0">不限兑换人数</option>
                <option value="custom">自定义人数...</option>
              </NativeSelect>
              <Input
                v-if="maxUsesPreset === 'custom'"
                v-model="customMaxUses"
                type="number"
                min="1"
                placeholder="输入人数上限"
              />
            </div>

            <div class="space-y-1.5">
              <Label>单票据会话上限</Label>
              <NativeSelect v-model="maxSessionsPreset">
                <option value="0">不限连接次数</option>
                <option value="custom">自定义次数上限...</option>
              </NativeSelect>
              <Input
                v-if="maxSessionsPreset === 'custom'"
                v-model="customMaxSessions"
                type="number"
                min="1"
                placeholder="输入最大会话数"
              />
            </div>

            <div class="space-y-1.5">
              <Label>票据有效期限</Label>
              <NativeSelect
                :model-value="String(expiresPreset)"
                @update:model-value="(v) => (expiresPreset = Number(v))"
              >
                <option value="3600">1 小时</option>
                <option value="86400">24 小时</option>
                <option value="604800">7 天</option>
                <option value="2592000">30 天</option>
                <option value="0">长期有效（永不过期）</option>
              </NativeSelect>
            </div>
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" @click="createOpen = false">取消</Button>
            <Button type="submit" :disabled="creating || ownedNodes.length === 0">
              {{ creating ? '签发中...' : '生成加密共享码' }}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Revoke Confirmation Modal -->
    <Dialog v-model:open="revokeDialogOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>{{ revokeState?.title }}</DialogTitle>
          <DialogDescription>
            {{ revokeState?.description }}
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" @click="revokeDialogOpen = false">取消</Button>
          <Button
            type="button"
            variant="destructive"
            :disabled="revoking"
            @click="confirmRevokeAction"
          >
            {{ revoking ? '正在吊销...' : revokeState?.confirmLabel }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
