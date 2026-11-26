<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import {
  ArrowUpRight,
  Ban,
  Check,
  Copy,
  Link2,
  MoreHorizontal,
  Plus,
  QrCode,
  RefreshCw,
  Search,
  Share2,
  ShieldCheck,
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
import { Card, CardContent } from '@/components/ui/card'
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
import { Progress } from '@/components/ui/progress'
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'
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
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs'
import {
  Tooltip,
  TooltipContent,
  TooltipProvider,
  TooltipTrigger,
} from '@/components/ui/tooltip'
import SubnetRulesEditor from '@/components/SubnetRulesEditor.vue'
import QrCodeCard from '@/components/QrCodeCard.vue'

type ShareTab = 'created' | 'given' | 'received'
type MaxUsesPreset = '1' | '5' | '10' | '0' | 'custom'
type MaxSessionsPreset = '0' | 'custom'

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

// Inline Redeem Card State
const redeemRawInput = ref('')
const redeeming = ref(false)
const parsedRedeemCode = computed(() => parseShareInput(redeemRawInput.value))
const isLinkInput = computed(
  () => /^sshmon:\/\//i.test(redeemRawInput.value.trim()) || redeemRawInput.value.includes('/share/'),
)

// Create Share Ticket Right Sheet State
const createOpen = ref(false)
const selectedNodeId = ref('')
const shareNote = ref('')
const shareAllowMetrics = ref(true)
const shareAllowPTY = ref(false)
const shareSubnetMode = ref<SubnetMode>('none')
const shareSubnetRules = ref<string[]>([])

const maxUsesPreset = ref<MaxUsesPreset>('1')
const customMaxUses = ref(3)

const maxSessionsPreset = ref<MaxSessionsPreset>('0')
const customMaxSessions = ref(20)

const expiresPreset = ref<number>(86400)
const creating = ref(false)
const newlyCreatedShare = ref<ShareCodeInfo | null>(null)

// Copy, QR Business Card & Revoke AlertDialog State
const copiedKey = ref<string | null>(null)
const qrCardOpen = ref(false)
const qrCardItem = ref<ShareCodeInfo | null>(null)
const revokeDialogOpen = ref(false)
const revokeState = ref<RevokeConfirmState | null>(null)
const revoking = ref(false)

function openQrCard(item: ShareCodeInfo) {
  qrCardItem.value = item
  qrCardOpen.value = true
}

function resolveShareUrl(item: ShareCodeInfo): string {
  return item.shareUrl || `sshmon://share/${item.code}`
}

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
        confirmLabel: '确认吊销票据',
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
  dotClass: string
  active: boolean
} {
  if (item.revokedAt) {
    return { label: '已吊销', dotClass: 'bg-muted-foreground/35', active: false }
  }
  if (isExpired(item.expiresAt)) {
    return { label: '已过期', dotClass: 'bg-muted-foreground/35', active: false }
  }
  if (item.maxUses > 0 && item.usedCount >= item.maxUses) {
    return { label: '已兑满', dotClass: 'bg-amber-500', active: true }
  }
  return { label: '生效中', dotClass: 'bg-emerald-500', active: true }
}

function getGrantStatus(grant: ShareGrantInfo): {
  label: string
  dotClass: string
  active: boolean
} {
  if (grant.revokedAt) {
    return { label: '已吊销', dotClass: 'bg-muted-foreground/35', active: false }
  }
  if (isExpired(grant.expiresAt)) {
    return { label: '已过期', dotClass: 'bg-muted-foreground/35', active: false }
  }
  return { label: '有效票据', dotClass: 'bg-emerald-500', active: true }
}

function formatExpiryCountdown(expiresAt?: string | null, revokedAt?: string | null): string {
  if (revokedAt) return `已于 ${formatDateTime(revokedAt)} 终止`
  if (!expiresAt) return '长期有效'

  const date = new Date(expiresAt)
  if (Number.isNaN(date.getTime()) || date.getFullYear() <= 1971) {
    return '长期有效'
  }

  const diffMs = date.getTime() - nowMs.value
  if (diffMs <= 0) {
    return `已于 ${formatDateTime(expiresAt)} 到期`
  }

  const totalMinutes = Math.floor(diffMs / 60000)
  if (totalMinutes < 1) return '即将到期 (<1 分钟)'
  if (totalMinutes < 60) return `剩余 ${totalMinutes} 分钟`

  const hours = Math.floor(totalMinutes / 60)
  const mins = totalMinutes % 60
  if (hours < 24) return `剩余 ${hours} 小时 ${mins} 分`

  const days = Math.floor(hours / 24)
  const remHours = hours % 24
  return `剩余 ${days} 天 ${remHours} 小时`
}

function getScopeBadges(
  allowMetrics: boolean,
  allowPTY: boolean,
  subnetPolicy?: SubnetPolicy | null,
): string[] {
  const labels: string[] = []
  if (allowMetrics) {
    labels.push('实时监控')
  }
  if (subnetPolicy && subnetPolicy.mode !== 'none') {
    if (subnetPolicy.mode === 'lan_auto') {
      labels.push('LAN 自动路由')
    } else {
      const count = subnetPolicy.allowedRules?.length ?? 0
      labels.push(count > 0 ? `CIDR 白名单 (${count})` : 'CIDR 白名单')
    }
  }
  if (allowPTY) {
    labels.push('PTY 终端')
  }
  if (labels.length === 0) {
    labels.push('无授权项')
  }
  return labels
}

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
</script>

<template>
  <TooltipProvider :delay-duration="200">
    <div class="space-y-6">
      <!-- Clean Page Header -->
      <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div class="space-y-1">
          <h1 class="text-2xl font-semibold tracking-tight text-foreground">
            跨号共享票据
          </h1>
          <p class="text-sm text-muted-foreground">
            基于服务端 Ed25519 签名签发最小权限跨账号访问凭证，精细管控实时监控、子网路由与 PTY 终端授权。
          </p>
        </div>

        <div class="flex items-center gap-2">
          <Button variant="outline" size="sm" :disabled="loading" @click="loadAll">
            <RefreshCw class="size-3.5" :class="loading ? 'animate-spin' : ''" />
            刷新记录
          </Button>
          <Button size="sm" @click="openCreateDialog()">
            <Plus class="size-4" />
            签发共享票据
          </Button>
        </div>
      </div>

      <!-- Inline Redeem Card -->
      <Card class="py-4">
        <CardContent
          class="flex flex-col gap-3 px-5 lg:flex-row lg:items-center lg:justify-between"
        >
          <div class="min-w-0 space-y-1">
            <div class="flex flex-wrap items-center gap-2">
              <span class="text-sm font-medium text-foreground">
                兑换共享码或唤醒链接
              </span>
              <Badge
                v-if="isLinkInput && parsedRedeemCode"
                variant="secondary"
                class="font-mono text-[11px] font-normal"
              >
                已提取 {{ parsedRedeemCode }}
              </Badge>
            </div>
            <p class="text-xs tabular-nums text-muted-foreground">
              支持 <code class="font-mono text-foreground">SM-XXXX-XXXX</code> 共享码或
              <code class="font-mono text-foreground">sshmon://share/...</code> 链接 · 生效共享码
              {{ summaryStats.activeCodes }} 个 · 已授权 {{ summaryStats.activeGiven }} 份 · 共享接入
              {{ summaryStats.activeReceived }} 台
            </p>
          </div>

          <form
            class="flex w-full flex-col gap-2 sm:flex-row lg:w-auto lg:min-w-[440px]"
            @submit.prevent="handleRedeem"
          >
            <Input
              v-model="redeemRawInput"
              type="text"
              placeholder="SM-XXXX-XXXX 或 sshmon:// 链接"
              class="font-mono text-xs tabular-nums placeholder:font-sans sm:flex-1"
            />
            <Button
              type="submit"
              variant="secondary"
              class="shrink-0"
              :disabled="redeeming || !parsedRedeemCode"
            >
              <Ticket class="size-4" />
              {{ redeeming ? '兑换中...' : '立即兑换接入' }}
            </Button>
          </form>
        </CardContent>
      </Card>

      <!-- Error Alert -->
      <Alert v-if="errorMsg" variant="destructive">
        <AlertTitle>加载共享票据失败</AlertTitle>
        <AlertDescription class="flex items-center justify-between gap-4">
          <span>{{ errorMsg }}</span>
          <Button variant="outline" size="xs" @click="loadAll">重新加载</Button>
        </AlertDescription>
      </Alert>

      <!-- Unified Tabs + ScrollArea + Table Card -->
      <Card class="gap-0 overflow-hidden py-0">
        <Tabs
          :model-value="activeTab"
          class="gap-0"
          @update:model-value="(v) => (activeTab = String(v) as ShareTab)"
        >
          <!-- Toolbar -->
          <div
            class="flex flex-col gap-3 border-b px-4 py-3 lg:flex-row lg:items-center lg:justify-between"
          >
            <TabsList class="flex h-auto min-h-8 w-full flex-wrap justify-start sm:w-fit">
              <TabsTrigger value="created" class="h-7 px-2.5 text-xs">
                <span>我签发的共享码</span>
                <span class="ml-1 font-mono text-[11px] tabular-nums text-muted-foreground">
                  {{ createdCodes.length }}
                </span>
              </TabsTrigger>
              <TabsTrigger value="given" class="h-7 px-2.5 text-xs">
                <span>已生效授权票据</span>
                <span class="ml-1 font-mono text-[11px] tabular-nums text-muted-foreground">
                  {{ grantsGiven.length }}
                </span>
              </TabsTrigger>
              <TabsTrigger value="received" class="h-7 px-2.5 text-xs">
                <span>他人共享给我</span>
                <span class="ml-1 font-mono text-[11px] tabular-nums text-muted-foreground">
                  {{ grantsReceived.length }}
                </span>
              </TabsTrigger>
            </TabsList>

            <div class="flex flex-wrap items-center gap-3">
              <div class="relative flex-1 sm:w-60 sm:flex-initial">
                <Search
                  class="pointer-events-none absolute top-1/2 left-2.5 size-3.5 -translate-y-1/2 text-muted-foreground"
                />
                <Input
                  v-model="searchQuery"
                  type="text"
                  placeholder="搜索共享码、节点或账号..."
                  class="h-8 pl-8 text-xs"
                />
              </div>

              <div class="flex items-center gap-2">
                <Switch id="shares-only-active" v-model="onlyActive" />
                <Label
                  for="shares-only-active"
                  class="cursor-pointer text-xs font-normal text-muted-foreground"
                >
                  仅看有效
                </Label>
              </div>
            </div>
          </div>

          <!-- TAB 1: 我签发的共享码 -->
          <TabsContent value="created" class="mt-0">
            <ScrollArea class="w-full [&_[data-slot=table-container]]:overflow-visible">
              <Table class="min-w-[860px] tabular-nums">
                <TableHeader>
                  <TableRow class="hover:bg-transparent">
                    <TableHead class="w-[24%] pl-5 text-xs text-muted-foreground">
                      共享码与备注
                    </TableHead>
                    <TableHead class="w-[18%] text-xs text-muted-foreground">
                      目标组网节点
                    </TableHead>
                    <TableHead class="w-[24%] text-xs text-muted-foreground">
                      权限范围
                    </TableHead>
                    <TableHead class="w-[15%] text-xs text-muted-foreground">
                      兑换用量 · 会话
                    </TableHead>
                    <TableHead class="w-[14%] text-xs text-muted-foreground">
                      状态与倒计时
                    </TableHead>
                    <TableHead class="w-24 pr-5 text-right text-xs text-muted-foreground">
                      操作
                    </TableHead>
                  </TableRow>
                </TableHeader>

                <TableBody>
                  <template v-if="loading && createdCodes.length === 0">
                    <TableRow v-for="i in 3" :key="i" class="h-14">
                      <TableCell class="pl-5"><Skeleton class="h-4 w-32" /></TableCell>
                      <TableCell><Skeleton class="h-4 w-28" /></TableCell>
                      <TableCell><Skeleton class="h-4 w-36" /></TableCell>
                      <TableCell><Skeleton class="h-4 w-24" /></TableCell>
                      <TableCell><Skeleton class="h-4 w-24" /></TableCell>
                      <TableCell class="pr-5 text-right">
                        <Skeleton class="ml-auto size-8 rounded-md" />
                      </TableCell>
                    </TableRow>
                  </template>

                  <TableRow v-else-if="filteredCreatedCodes.length === 0" class="hover:bg-transparent">
                    <TableCell colspan="6" class="py-12 text-center">
                      <div class="mx-auto max-w-md space-y-1.5">
                        <Share2 class="mx-auto size-6 text-muted-foreground" />
                        <p class="text-sm font-medium text-foreground">
                          {{ searchQuery || onlyActive ? '没有匹配筛选条件的共享码' : '暂未签发任何跨号共享码' }}
                        </p>
                        <p class="text-xs text-muted-foreground">
                          点击右上角「签发共享票据」可为任意自有节点生成限时、限次数的安全访问码。
                        </p>
                      </div>
                    </TableCell>
                  </TableRow>

                  <TableRow
                    v-for="item in filteredCreatedCodes"
                    :key="item.id"
                    class="h-14"
                    :class="!getShareStatus(item).active ? 'opacity-65' : ''"
                  >
                    <TableCell class="pl-5">
                      <div class="space-y-0.5">
                        <Tooltip>
                          <TooltipTrigger as-child>
                            <Button
                              type="button"
                              variant="ghost"
                              size="xs"
                              class="group -ml-1.5 h-6 gap-1.5 px-1.5 font-mono text-xs font-medium text-foreground hover:text-foreground"
                              @click="copyText(item.code, `code-${item.id}`, '共享码')"
                            >
                              <span>{{ item.code }}</span>
                              <Check
                                v-if="copiedKey === `code-${item.id}`"
                                class="size-3 text-foreground"
                              />
                              <Copy
                                v-else
                                class="size-3 text-muted-foreground opacity-70 group-hover:opacity-100"
                              />
                            </Button>
                          </TooltipTrigger>
                          <TooltipContent>点击复制共享码</TooltipContent>
                        </Tooltip>

                        <Tooltip v-if="item.note">
                          <TooltipTrigger as-child>
                            <p class="max-w-[200px] truncate text-xs text-muted-foreground">
                              {{ item.note }}
                            </p>
                          </TooltipTrigger>
                          <TooltipContent>{{ item.note }}</TooltipContent>
                        </Tooltip>
                      </div>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-0.5">
                        <div class="text-sm font-medium text-foreground">
                          {{ item.nodeName || item.nodeId.slice(0, 8) }}
                        </div>
                        <div class="font-mono text-xs text-muted-foreground">
                          {{ formatDateTime(item.createdAt) }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-1">
                        <div class="flex flex-wrap items-center gap-1">
                          <Badge
                            v-for="(badgeText, idx) in getScopeBadges(
                              item.allowHostMetrics,
                              item.allowHostPTY,
                              item.subnetPolicy,
                            )"
                            :key="idx"
                            variant="outline"
                            class="text-[11px] font-normal"
                          >
                            {{ badgeText }}
                          </Badge>
                        </div>
                        <Tooltip
                          v-if="
                            item.subnetPolicy?.mode === 'custom_list' &&
                            (item.subnetPolicy.allowedRules?.length ?? 0) > 0
                          "
                        >
                          <TooltipTrigger as-child>
                            <p class="max-w-[200px] truncate font-mono text-[11px] text-muted-foreground">
                              {{ (item.subnetPolicy.allowedRules ?? []).join(', ') }}
                            </p>
                          </TooltipTrigger>
                          <TooltipContent class="font-mono text-xs">
                            {{ (item.subnetPolicy.allowedRules ?? []).join(', ') }}
                          </TooltipContent>
                        </Tooltip>
                      </div>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-1">
                        <div class="font-mono text-xs">
                          <span class="font-medium text-foreground">{{ item.usedCount }}</span>
                          <span class="text-muted-foreground">
                            / {{ item.maxUses === 0 ? '不限' : `${item.maxUses} 人` }}
                          </span>
                        </div>
                        <Progress
                          v-if="item.maxUses > 0"
                          :model-value="Math.min(100, Math.round((item.usedCount / item.maxUses) * 100))"
                          class="h-1.5 w-20"
                        />
                        <div class="text-[11px] text-muted-foreground">
                          会话: {{ item.maxSessions === 0 ? '不限次' : `上限 ${item.maxSessions} 次` }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-0.5">
                        <div class="inline-flex items-center gap-1.5 text-xs font-medium text-foreground">
                          <span class="size-2 rounded-full" :class="getShareStatus(item).dotClass" />
                          <span>{{ getShareStatus(item).label }}</span>
                        </div>
                        <div class="font-mono text-xs text-muted-foreground">
                          {{ formatExpiryCountdown(item.expiresAt, item.revokedAt) }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell class="w-24 pr-5 text-right">
                      <div class="inline-flex items-center justify-end gap-1">
                        <Tooltip v-if="getShareStatus(item).active">
                          <TooltipTrigger as-child>
                            <Button
                              type="button"
                              variant="ghost"
                              size="icon"
                              class="size-8 text-muted-foreground hover:text-foreground"
                              @click="openQrCard(item)"
                            >
                              <QrCode class="size-4" />
                              <span class="sr-only">展示二维码名片</span>
                            </Button>
                          </TooltipTrigger>
                          <TooltipContent>展示二维码分享名片</TooltipContent>
                        </Tooltip>

                        <DropdownMenu :modal="false">
                          <DropdownMenuTrigger as-child>
                            <Button variant="ghost" size="icon" class="size-8">
                              <MoreHorizontal class="size-4" />
                              <span class="sr-only">打开共享码操作菜单</span>
                            </Button>
                          </DropdownMenuTrigger>
                          <DropdownMenuContent align="end" class="w-48">
                            <DropdownMenuItem
                              v-if="getShareStatus(item).active"
                              @select="openQrCard(item)"
                            >
                              <QrCode class="size-4" />
                              展示二维码名片
                            </DropdownMenuItem>
                            <DropdownMenuItem @select="copyText(item.code, `code-${item.id}`, '共享码')">
                              <Copy class="size-4" />
                              复制共享码
                            </DropdownMenuItem>
                            <DropdownMenuItem
                              v-if="item.shareUrl"
                              @select="copyText(item.shareUrl, `url-${item.id}`, '唤醒链接')"
                            >
                              <Link2 class="size-4" />
                              复制唤醒链接
                            </DropdownMenuItem>
                            <template v-if="!item.revokedAt">
                              <DropdownMenuSeparator />
                              <DropdownMenuItem
                                variant="destructive"
                                @select="askRevokeCode(item)"
                              >
                                <Ban class="size-4" />
                                吊销共享码
                              </DropdownMenuItem>
                            </template>
                          </DropdownMenuContent>
                        </DropdownMenu>
                      </div>
                    </TableCell>
                  </TableRow>
                </TableBody>
              </Table>
              <ScrollBar orientation="horizontal" />
            </ScrollArea>
          </TabsContent>

          <!-- TAB 2: 已生效授权票据 -->
          <TabsContent value="given" class="mt-0">
            <ScrollArea class="w-full [&_[data-slot=table-container]]:overflow-visible">
              <Table class="min-w-[840px] tabular-nums">
                <TableHeader>
                  <TableRow class="hover:bg-transparent">
                    <TableHead class="w-[22%] pl-5 text-xs text-muted-foreground">
                      被授权协作方
                    </TableHead>
                    <TableHead class="w-[20%] text-xs text-muted-foreground">
                      关联节点与来源码
                    </TableHead>
                    <TableHead class="w-[24%] text-xs text-muted-foreground">
                      权限范围
                    </TableHead>
                    <TableHead class="w-[14%] text-xs text-muted-foreground">
                      会话用量
                    </TableHead>
                    <TableHead class="w-[15%] text-xs text-muted-foreground">
                      状态与倒计时
                    </TableHead>
                    <TableHead class="w-12 pr-5 text-right text-xs text-muted-foreground">
                      操作
                    </TableHead>
                  </TableRow>
                </TableHeader>

                <TableBody>
                  <TableRow v-if="filteredGrantsGiven.length === 0" class="hover:bg-transparent">
                    <TableCell colspan="6" class="py-12 text-center text-xs text-muted-foreground">
                      {{ searchQuery || onlyActive ? '没有匹配筛选条件的已生效授权票据' : '暂无其他用户兑换您的共享码' }}
                    </TableCell>
                  </TableRow>

                  <TableRow
                    v-for="grant in filteredGrantsGiven"
                    :key="grant.id"
                    class="h-14"
                    :class="!getGrantStatus(grant).active ? 'opacity-65' : ''"
                  >
                    <TableCell class="pl-5">
                      <div class="space-y-0.5">
                        <div class="font-mono text-sm font-medium text-foreground">
                          @{{ grant.granteeUsername }}
                        </div>
                        <div class="font-mono text-xs text-muted-foreground">
                          兑换于 {{ formatDateTime(grant.createdAt) }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-0.5">
                        <div class="text-sm font-medium text-foreground">
                          {{ grant.nodeName }}
                        </div>
                        <div class="font-mono text-xs text-muted-foreground">
                          {{ grant.code }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-1">
                        <div class="flex flex-wrap items-center gap-1">
                          <Badge
                            v-for="(badgeText, idx) in getScopeBadges(
                              grant.allowHostMetrics,
                              grant.allowHostPTY,
                              grant.subnetPolicy,
                            )"
                            :key="idx"
                            variant="outline"
                            class="text-[11px] font-normal"
                          >
                            {{ badgeText }}
                          </Badge>
                        </div>
                        <Tooltip
                          v-if="
                            grant.subnetPolicy?.mode === 'custom_list' &&
                            (grant.subnetPolicy.allowedRules?.length ?? 0) > 0
                          "
                        >
                          <TooltipTrigger as-child>
                            <p class="max-w-[200px] truncate font-mono text-[11px] text-muted-foreground">
                              {{ (grant.subnetPolicy.allowedRules ?? []).join(', ') }}
                            </p>
                          </TooltipTrigger>
                          <TooltipContent class="font-mono text-xs">
                            {{ (grant.subnetPolicy.allowedRules ?? []).join(', ') }}
                          </TooltipContent>
                        </Tooltip>
                      </div>
                    </TableCell>

                    <TableCell class="font-mono text-xs">
                      <span class="font-medium text-foreground">{{ grant.usedSessions }}</span>
                      <span class="text-muted-foreground">
                        / {{ grant.maxSessions === 0 ? '不限次' : `${grant.maxSessions} 次` }}
                      </span>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-0.5">
                        <div class="inline-flex items-center gap-1.5 text-xs font-medium text-foreground">
                          <span class="size-2 rounded-full" :class="getGrantStatus(grant).dotClass" />
                          <span>{{ getGrantStatus(grant).label }}</span>
                        </div>
                        <div class="font-mono text-xs text-muted-foreground">
                          {{ formatExpiryCountdown(grant.expiresAt, grant.revokedAt) }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell class="w-12 pr-5 text-right">
                      <DropdownMenu :modal="false">
                        <DropdownMenuTrigger as-child>
                          <Button variant="ghost" size="icon" class="size-8">
                            <MoreHorizontal class="size-4" />
                            <span class="sr-only">打开票据操作菜单</span>
                          </Button>
                        </DropdownMenuTrigger>
                        <DropdownMenuContent align="end" class="w-44">
                          <DropdownMenuItem @select="copyText(grant.code, `grant-code-${grant.id}`, '来源共享码')">
                            <Copy class="size-4" />
                            复制来源共享码
                          </DropdownMenuItem>
                          <DropdownMenuItem @select="router.push('/my-nodes')">
                            <ArrowUpRight class="size-4" />
                            查看关联节点
                          </DropdownMenuItem>
                          <template v-if="!grant.revokedAt">
                            <DropdownMenuSeparator />
                            <DropdownMenuItem
                              variant="destructive"
                              @select="askRevokeGrant(grant, false)"
                            >
                              <UserMinus class="size-4" />
                              吊销授权票据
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
          </TabsContent>

          <!-- TAB 3: 他人共享给我 -->
          <TabsContent value="received" class="mt-0">
            <ScrollArea class="w-full [&_[data-slot=table-container]]:overflow-visible">
              <Table class="min-w-[860px] tabular-nums">
                <TableHeader>
                  <TableRow class="hover:bg-transparent">
                    <TableHead class="w-[24%] pl-5 text-xs text-muted-foreground">
                      共享节点与归属账号
                    </TableHead>
                    <TableHead class="w-[24%] text-xs text-muted-foreground">
                      获授权限范围
                    </TableHead>
                    <TableHead class="w-[16%] text-xs text-muted-foreground">
                      签名授权凭证
                    </TableHead>
                    <TableHead class="w-[13%] text-xs text-muted-foreground">
                      会话用量
                    </TableHead>
                    <TableHead class="w-[15%] text-xs text-muted-foreground">
                      状态与倒计时
                    </TableHead>
                    <TableHead class="w-12 pr-5 text-right text-xs text-muted-foreground">
                      操作
                    </TableHead>
                  </TableRow>
                </TableHeader>

                <TableBody>
                  <TableRow v-if="filteredGrantsReceived.length === 0" class="hover:bg-transparent">
                    <TableCell colspan="6" class="py-12 text-center text-xs text-muted-foreground">
                      {{
                        searchQuery || onlyActive
                          ? '没有匹配筛选条件的外部共享节点'
                          : '暂未接入外部共享设备，可在上方兑换栏输入 SM-XXXX-XXXX 共享码接入'
                      }}
                    </TableCell>
                  </TableRow>

                  <TableRow
                    v-for="grant in filteredGrantsReceived"
                    :key="grant.id"
                    class="h-14"
                    :class="!getGrantStatus(grant).active ? 'opacity-65' : ''"
                  >
                    <TableCell class="pl-5">
                      <div class="space-y-0.5">
                        <div class="flex items-center gap-2">
                          <span class="text-sm font-medium text-foreground">
                            {{ grant.nodeName }}
                          </span>
                          <Badge variant="secondary" class="font-mono text-[11px] font-normal">
                            @{{ grant.ownerUsername }}
                          </Badge>
                        </div>
                        <div class="font-mono text-xs text-muted-foreground">
                          来源码 {{ grant.code }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-1">
                        <div class="flex flex-wrap items-center gap-1">
                          <Badge
                            v-for="(badgeText, idx) in getScopeBadges(
                              grant.allowHostMetrics,
                              grant.allowHostPTY,
                              grant.subnetPolicy,
                            )"
                            :key="idx"
                            variant="outline"
                            class="text-[11px] font-normal"
                          >
                            {{ badgeText }}
                          </Badge>
                        </div>
                        <Tooltip
                          v-if="
                            grant.subnetPolicy?.mode === 'custom_list' &&
                            (grant.subnetPolicy.allowedRules?.length ?? 0) > 0
                          "
                        >
                          <TooltipTrigger as-child>
                            <p class="max-w-[200px] truncate font-mono text-[11px] text-muted-foreground">
                              {{ (grant.subnetPolicy.allowedRules ?? []).join(', ') }}
                            </p>
                          </TooltipTrigger>
                          <TooltipContent class="font-mono text-xs">
                            {{ (grant.subnetPolicy.allowedRules ?? []).join(', ') }}
                          </TooltipContent>
                        </Tooltip>
                      </div>
                    </TableCell>

                    <TableCell>
                      <Badge
                        v-if="grant.grantTicket"
                        variant="outline"
                        class="font-mono text-[11px] font-normal"
                      >
                        <ShieldCheck class="size-3 text-muted-foreground" />
                        Ed25519 已签发
                      </Badge>
                      <span v-else class="font-mono text-xs text-muted-foreground">—</span>
                    </TableCell>

                    <TableCell class="font-mono text-xs">
                      <span class="font-medium text-foreground">{{ grant.usedSessions }}</span>
                      <span class="text-muted-foreground">
                        / {{ grant.maxSessions === 0 ? '不限次' : `${grant.maxSessions} 次` }}
                      </span>
                    </TableCell>

                    <TableCell>
                      <div class="space-y-0.5">
                        <div class="inline-flex items-center gap-1.5 text-xs font-medium text-foreground">
                          <span class="size-2 rounded-full" :class="getGrantStatus(grant).dotClass" />
                          <span>{{ getGrantStatus(grant).label }}</span>
                        </div>
                        <div class="font-mono text-xs text-muted-foreground">
                          {{ formatExpiryCountdown(grant.expiresAt, grant.revokedAt) }}
                        </div>
                      </div>
                    </TableCell>

                    <TableCell class="w-12 pr-5 text-right">
                      <DropdownMenu :modal="false">
                        <DropdownMenuTrigger as-child>
                          <Button variant="ghost" size="icon" class="size-8">
                            <MoreHorizontal class="size-4" />
                            <span class="sr-only">打开共享节点操作菜单</span>
                          </Button>
                        </DropdownMenuTrigger>
                        <DropdownMenuContent align="end" class="w-44">
                          <DropdownMenuItem
                            v-if="getGrantStatus(grant).active"
                            @select="router.push('/my-nodes')"
                          >
                            <ArrowUpRight class="size-4" />
                            查看共享节点
                          </DropdownMenuItem>
                          <DropdownMenuItem
                            @select="copyText(grant.code, `recv-code-${grant.id}`, '来源共享码')"
                          >
                            <Copy class="size-4" />
                            复制来源共享码
                          </DropdownMenuItem>
                          <template v-if="!grant.revokedAt">
                            <DropdownMenuSeparator />
                            <DropdownMenuItem
                              variant="destructive"
                              @select="askRevokeGrant(grant, true)"
                            >
                              <UserMinus class="size-4" />
                              退出共享设备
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
          </TabsContent>
        </Tabs>
      </Card>

      <!-- Right Slide-Over Sheet: Issue Cross-Account Share Ticket -->
      <Sheet v-model:open="createOpen">
        <SheetContent side="right" class="flex w-full flex-col gap-0 p-0 sm:max-w-lg">
          <SheetHeader class="border-b px-6 py-4 pr-12">
            <SheetTitle class="text-base">签发跨号共享访问票据</SheetTitle>
            <SheetDescription class="text-xs">
              设定最小权限边界、兑换上限与到期时间，由服务端签发 Ed25519 加密共享码。
            </SheetDescription>
          </SheetHeader>

          <ScrollArea class="min-h-0 flex-1 overflow-hidden">
            <!-- Success Result View -->
            <div v-if="newlyCreatedShare" class="space-y-5 px-6 py-5">
              <Alert>
                <ShieldCheck class="size-4" />
                <AlertTitle>共享票据已签发成功</AlertTitle>
                <AlertDescription>
                  协作方可直接扫码唤醒客户端，或在控制台粘贴共享码完成最小权限接入。
                </AlertDescription>
              </Alert>

              <div class="flex flex-col items-center gap-3 rounded-xl border bg-muted/25 p-4">
                <QrCodeCard
                  :value="resolveShareUrl(newlyCreatedShare)"
                  :size="168"
                  :title="newlyCreatedShare.code"
                  :subtitle="newlyCreatedShare.nodeName"
                  badge-text="扫码唤醒 SSH Mon 兑换"
                />
                <div class="flex flex-wrap items-center justify-center gap-1.5">
                  <Badge
                    v-for="(badgeText, idx) in getScopeBadges(
                      newlyCreatedShare.allowHostMetrics,
                      newlyCreatedShare.allowHostPTY,
                      newlyCreatedShare.subnetPolicy,
                    )"
                    :key="idx"
                    variant="outline"
                    class="text-[11px] font-normal"
                  >
                    {{ badgeText }}
                  </Badge>
                  <Badge variant="secondary" class="font-mono text-[11px] font-normal tabular-nums">
                    {{ formatExpiryCountdown(newlyCreatedShare.expiresAt, newlyCreatedShare.revokedAt) }}
                  </Badge>
                </div>
              </div>

              <div class="space-y-4">
                <div class="space-y-1.5">
                  <Label class="text-xs text-muted-foreground">跨账号共享码</Label>
                  <div class="flex items-center gap-2">
                    <Input
                      :model-value="newlyCreatedShare.code"
                      readonly
                      class="font-mono text-sm font-semibold"
                    />
                    <Button
                      type="button"
                      variant="outline"
                      class="shrink-0"
                      @click="copyText(newlyCreatedShare.code, 'sheet-code', '共享码')"
                    >
                      <Check v-if="copiedKey === 'sheet-code'" class="size-4" />
                      <Copy v-else class="size-4" />
                      复制共享码
                    </Button>
                  </div>
                </div>

                <div class="space-y-1.5">
                  <Label class="text-xs text-muted-foreground">客户端一键唤醒链接</Label>
                  <div class="flex items-center gap-2">
                    <Input
                      :model-value="newlyCreatedShare.shareUrl"
                      readonly
                      class="font-mono text-xs"
                    />
                    <Button
                      type="button"
                      variant="outline"
                      class="shrink-0"
                      @click="copyText(newlyCreatedShare.shareUrl, 'sheet-url', '唤醒链接')"
                    >
                      <Check v-if="copiedKey === 'sheet-url'" class="size-4" />
                      <Link2 v-else class="size-4" />
                      复制链接
                    </Button>
                  </div>
                </div>
              </div>
            </div>

            <!-- Creation Form -->
            <form
              v-else
              id="create-share-sheet-form"
              class="space-y-5 px-6 py-5"
              @submit.prevent="handleCreateShare"
            >
              <Alert v-if="ownedNodes.length === 0">
                <AlertTitle>暂无可共享自有节点</AlertTitle>
                <AlertDescription>
                  当前账号下尚未注册自有节点，请先在客户端登录并启动组网节点后再签发共享票据。
                </AlertDescription>
              </Alert>

              <div class="space-y-4">
                <div class="space-y-1.5">
                  <Label>选择要共享的自有节点</Label>
                  <Select
                    :model-value="selectedNodeId"
                    :disabled="ownedNodes.length === 0"
                    @update:model-value="
                      (v) => v !== null && v !== undefined && (selectedNodeId = String(v))
                    "
                  >
                    <SelectTrigger class="w-full">
                      <SelectValue
                        :placeholder="ownedNodes.length === 0 ? '暂无可用自有节点' : '选择自有节点'"
                      />
                    </SelectTrigger>
                    <SelectContent>
                      <SelectItem v-for="n in ownedNodes" :key="n.id" :value="n.id">
                        {{ n.name }} ({{ n.online ? '在线' : '离线' }})
                      </SelectItem>
                    </SelectContent>
                  </Select>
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

              <Separator />

              <!-- Host Scope Switches -->
              <div class="space-y-3">
                <Label class="text-sm font-medium text-foreground">本机能力授权边界</Label>

                <div class="divide-y rounded-lg border">
                  <div class="flex items-center justify-between gap-4 p-3.5">
                    <div class="space-y-0.5">
                      <div class="text-sm font-medium text-foreground">实时监控只读权限</div>
                      <p class="text-xs text-muted-foreground">
                        允许协作方查看该节点的 CPU、内存、磁盘、温度与网络吞吐指标。
                      </p>
                    </div>
                    <Switch v-model="shareAllowMetrics" />
                  </div>

                  <div class="space-y-2 p-3.5">
                    <div class="flex items-center justify-between gap-4">
                      <div class="space-y-0.5">
                        <div class="text-sm font-medium text-foreground">本机 PTY 交互终端权限</div>
                        <p class="text-xs text-muted-foreground">
                          默认关闭；仅在完全信任协作方时才开启本机交互式 Shell 访问。
                        </p>
                      </div>
                      <Switch v-model="shareAllowPTY" />
                    </div>
                    <p v-if="shareAllowPTY" class="text-xs text-muted-foreground">
                      高危权限提示：兑换此共享码的协作方将可直接打开该节点的本机交互式终端。
                    </p>
                  </div>
                </div>
              </div>

              <Separator />

              <!-- Subnet Access Selector -->
              <SubnetRulesEditor
                :mode="shareSubnetMode"
                :rules="shareSubnetRules"
                :lan-subnets="selectedNodeObj?.lanSubnets ?? []"
                context="share"
                @update:mode="(m) => (shareSubnetMode = m)"
                @update:rules="(r) => (shareSubnetRules = r)"
              />

              <Separator />

              <!-- Official Select Controls for Limits & Expiry -->
              <div class="grid gap-4 sm:grid-cols-2 tabular-nums">
                <div class="space-y-1.5">
                  <Label>最大兑换人数</Label>
                  <Select
                    :model-value="maxUsesPreset"
                    @update:model-value="
                      (v) =>
                        v !== null &&
                        v !== undefined &&
                        (maxUsesPreset = String(v) as MaxUsesPreset)
                    "
                  >
                    <SelectTrigger class="w-full">
                      <SelectValue placeholder="选择人数上限" />
                    </SelectTrigger>
                    <SelectContent>
                      <SelectItem value="1">1 人（单人专属）</SelectItem>
                      <SelectItem value="5">5 人</SelectItem>
                      <SelectItem value="10">10 人</SelectItem>
                      <SelectItem value="0">不限兑换人数</SelectItem>
                      <SelectItem value="custom">自定义人数...</SelectItem>
                    </SelectContent>
                  </Select>
                  <Input
                    v-if="maxUsesPreset === 'custom'"
                    v-model="customMaxUses"
                    type="number"
                    min="1"
                    placeholder="输入人数上限"
                    class="mt-1.5"
                  />
                </div>

                <div class="space-y-1.5">
                  <Label>单票据会话上限</Label>
                  <Select
                    :model-value="maxSessionsPreset"
                    @update:model-value="
                      (v) =>
                        v !== null &&
                        v !== undefined &&
                        (maxSessionsPreset = String(v) as MaxSessionsPreset)
                    "
                  >
                    <SelectTrigger class="w-full">
                      <SelectValue placeholder="选择会话上限" />
                    </SelectTrigger>
                    <SelectContent>
                      <SelectItem value="0">不限连接次数</SelectItem>
                      <SelectItem value="custom">自定义次数上限...</SelectItem>
                    </SelectContent>
                  </Select>
                  <Input
                    v-if="maxSessionsPreset === 'custom'"
                    v-model="customMaxSessions"
                    type="number"
                    min="1"
                    placeholder="输入最大会话数"
                    class="mt-1.5"
                  />
                </div>

                <div class="space-y-1.5 sm:col-span-2">
                  <Label>票据有效期限</Label>
                  <Select
                    :model-value="String(expiresPreset)"
                    @update:model-value="
                      (v) => v !== null && v !== undefined && (expiresPreset = Number(v))
                    "
                  >
                    <SelectTrigger class="w-full">
                      <SelectValue placeholder="选择有效期限" />
                    </SelectTrigger>
                    <SelectContent>
                      <SelectItem value="3600">1 小时</SelectItem>
                      <SelectItem value="86400">24 小时</SelectItem>
                      <SelectItem value="604800">7 天</SelectItem>
                      <SelectItem value="2592000">30 天</SelectItem>
                      <SelectItem value="0">长期有效（永不过期）</SelectItem>
                    </SelectContent>
                  </Select>
                </div>
              </div>
            </form>
          </ScrollArea>

          <SheetFooter class="border-t px-6 py-4 sm:flex-row sm:justify-end">
            <template v-if="newlyCreatedShare">
              <Button type="button" variant="outline" @click="newlyCreatedShare = null">
                继续签发另一个
              </Button>
              <Button type="button" @click="createOpen = false">完成</Button>
            </template>
            <template v-else>
              <Button type="button" variant="outline" @click="createOpen = false">取消</Button>
              <Button
                type="submit"
                form="create-share-sheet-form"
                :disabled="creating || ownedNodes.length === 0"
              >
                {{ creating ? '签发中...' : '生成加密共享码' }}
              </Button>
            </template>
          </SheetFooter>
        </SheetContent>
      </Sheet>

      <!-- Share Code QR Business Card Modal -->
      <Dialog v-model:open="qrCardOpen">
        <DialogContent class="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>二维码分享名片</DialogTitle>
            <DialogDescription>
              使用 iPhone 相机或客户端扫码即可自动唤醒并兑换此最小权限组网共享码。
            </DialogDescription>
          </DialogHeader>

          <div v-if="qrCardItem" class="space-y-4">
            <div class="flex justify-center">
              <QrCodeCard
                :value="resolveShareUrl(qrCardItem)"
                :size="200"
                :title="qrCardItem.code"
                :subtitle="qrCardItem.nodeName"
                badge-text="iPhone / 客户端扫码兑换"
              />
            </div>

            <div class="space-y-2.5 rounded-lg border bg-muted/25 p-3.5 text-xs tabular-nums">
              <div class="flex items-center justify-between gap-2">
                <span class="inline-flex items-center gap-1.5 font-medium text-foreground">
                  <span class="size-2 rounded-full" :class="getShareStatus(qrCardItem).dotClass" />
                  {{ getShareStatus(qrCardItem).label }}
                </span>
                <span class="font-mono text-muted-foreground">
                  {{ formatExpiryCountdown(qrCardItem.expiresAt, qrCardItem.revokedAt) }}
                </span>
              </div>

              <div class="flex items-center justify-between gap-2 text-muted-foreground">
                <span>兑换进度</span>
                <span class="font-mono text-foreground">
                  {{ qrCardItem.usedCount }} / {{ qrCardItem.maxUses === 0 ? '不限' : `${qrCardItem.maxUses} 人` }}
                </span>
              </div>

              <div class="flex flex-wrap items-center gap-1.5 pt-0.5">
                <Badge
                  v-for="(badgeText, idx) in getScopeBadges(
                    qrCardItem.allowHostMetrics,
                    qrCardItem.allowHostPTY,
                    qrCardItem.subnetPolicy,
                  )"
                  :key="idx"
                  variant="outline"
                  class="text-[11px] font-normal"
                >
                  {{ badgeText }}
                </Badge>
              </div>

              <p
                v-if="qrCardItem.note"
                class="border-border/70 truncate border-t pt-2 text-muted-foreground"
              >
                备注：{{ qrCardItem.note }}
              </p>
            </div>

            <div class="grid grid-cols-1 gap-2 sm:grid-cols-2">
              <Button
                type="button"
                variant="outline"
                size="sm"
                class="w-full font-mono text-xs"
                @click="copyText(qrCardItem.code, `qr-card-code-${qrCardItem.id}`, '共享码')"
              >
                <Check v-if="copiedKey === `qr-card-code-${qrCardItem.id}`" class="size-3.5" />
                <Copy v-else class="size-3.5" />
                {{ copiedKey === `qr-card-code-${qrCardItem.id}` ? '已复制共享码' : `复制 ${qrCardItem.code}` }}
              </Button>

              <Button
                type="button"
                size="sm"
                class="w-full text-xs"
                @click="
                  copyText(
                    resolveShareUrl(qrCardItem),
                    `qr-card-url-${qrCardItem.id}`,
                    '唤醒链接',
                  )
                "
              >
                <Check v-if="copiedKey === `qr-card-url-${qrCardItem.id}`" class="size-3.5" />
                <Link2 v-else class="size-3.5" />
                {{ copiedKey === `qr-card-url-${qrCardItem.id}` ? '已复制链接' : '复制 sshmon:// 链接' }}
              </Button>
            </div>
          </div>

          <DialogFooter>
            <Button type="button" variant="ghost" size="sm" @click="qrCardOpen = false">
              关闭
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <!-- Destructive Confirmation: Official AlertDialog -->
      <AlertDialog v-model:open="revokeDialogOpen">
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>{{ revokeState?.title }}</AlertDialogTitle>
            <AlertDialogDescription>
              {{ revokeState?.description }}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel :disabled="revoking">取消</AlertDialogCancel>
            <AlertDialogAction
              :class="buttonVariants({ variant: 'destructive' })"
              :disabled="revoking"
              @click.prevent="confirmRevokeAction"
            >
              {{ revoking ? '正在吊销...' : revokeState?.confirmLabel }}
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  </TooltipProvider>
</template>
