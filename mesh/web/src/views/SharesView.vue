<script setup lang="ts">
import { computed, onMounted, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import {
  AlertTriangle,
  Ban,
  Check,
  Copy,
  Gift,
  Link2,
  Plus,
  RefreshCw,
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
} from '@/types/api'
import {
  formatDateTime,
  formatSubnetPolicyLabel,
  isExpired,
  parseShareInput,
} from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card'
import { Button } from '@/components/ui/button'
import { Badge } from '@/components/ui/badge'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import { NativeSelect } from '@/components/ui/select'
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs'
import { Alert, AlertDescription } from '@/components/ui/alert'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import SubnetRulesEditor from '@/components/SubnetRulesEditor.vue'

const route = useRoute()
const router = useRouter()
const { toast } = useToast()

const activeTab = ref('created')
const loading = ref(false)
const errorMsg = ref('')

const ownedNodes = ref<NodeInfo[]>([])
const createdCodes = ref<ShareCodeInfo[]>([])
const grantsGiven = ref<ShareGrantInfo[]>([])
const grantsReceived = ref<ShareGrantInfo[]>([])

// Redeem input state
const redeemRawInput = ref('')
const redeeming = ref(false)
const parsedRedeemCode = computed(() => parseShareInput(redeemRawInput.value))
const isLinkInput = computed(() =>
  /^sshmon:\/\//i.test(redeemRawInput.value.trim()) || redeemRawInput.value.includes('/share/'),
)

// Create Share Dialog State
const createOpen = ref(false)
const selectedNodeId = ref('')
const shareNote = ref('')
const shareAllowMetrics = ref(true)
const shareAllowPTY = ref(false) // Default OFF with security hint!
const shareSubnetMode = ref<SubnetMode>('none')
const shareSubnetRules = ref<string[]>([])

const maxUsesPreset = ref<'1' | '5' | '10' | '0' | 'custom'>('1')
const customMaxUses = ref(3)

const maxSessionsPreset = ref<'0' | 'custom'>('0')
const customMaxSessions = ref(20)

const expiresPreset = ref<number>(86400) // 24h default
const creating = ref(false)
const newlyCreatedShare = ref<ShareCodeInfo | null>(null)

const copiedKey = ref<string | null>(null)
const revokingId = ref<string | null>(null)

const selectedNodeObj = computed(() =>
  ownedNodes.value.find((n) => n.id === selectedNodeId.value) ?? null,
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
    errorMsg.value = err instanceof Error ? err.message : '加载共享数据失败'
  } finally {
    loading.value = false
  }
}

onMounted(async () => {
  await loadAll()
  const preselectNode = typeof route.query.createForNode === 'string' ? route.query.createForNode : ''
  if (preselectNode && ownedNodes.value.some((n) => n.id === preselectNode)) {
    openCreateDialog(preselectNode)
    router.replace({ path: '/shares', query: {} })
  }
})

watch(
  () => route.query.createForNode,
  (nodeId) => {
    if (typeof nodeId === 'string' && ownedNodes.value.some((n) => n.id === nodeId)) {
      openCreateDialog(nodeId)
      router.replace({ path: '/shares', query: {} })
    }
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
  shareAllowPTY.value = false // Always reset to OFF for safety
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
    }, 2000)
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
      description: '支持 SM-XXXX-XXXX 格式共享码或 sshmon://share/... 完整链接',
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
      description: '本机监控、本机终端或内网子网访问至少需授权其中一项',
      variant: 'destructive',
    })
    return
  }
  if (shareSubnetMode.value === 'custom_list' && shareSubnetRules.value.length === 0) {
    toast({
      title: '请添加至少一条内网白名单规则',
      description: '例如 192.168.1.50:22 或 10.0.0.0/24',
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
      title: '共享码已生成',
      description: `${created.code} · 可一键复制发送给协作成员`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '创建共享码失败',
      description: err instanceof Error ? err.message : '请检查节点状态后重试',
      variant: 'destructive',
    })
  } finally {
    creating.value = false
  }
}

async function handleRevokeShareCode(item: ShareCodeInfo) {
  revokingId.value = item.id
  try {
    await api.shares.revokeCode(item.id)
    await loadAll()
    toast({
      title: '共享码已撤销',
      description: `${item.code} 及其关联会话已通过 WSS 广播立即吊销`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '撤销共享码失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    revokingId.value = null
  }
}

async function handleRevokeGrant(grant: ShareGrantInfo, isReceived: boolean) {
  revokingId.value = grant.id
  try {
    await api.shares.revokeGrant(grant.id)
    await loadAll()
    toast({
      title: isReceived ? '已退出该共享授权' : '已踢出并吊销对方授权',
      description: isReceived
        ? `已移除节点「${grant.nodeName}」的授权票据`
        : `已吊销 @${grant.granteeUsername} 对「${grant.nodeName}」的访问权限`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '操作失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    revokingId.value = null
  }
}

function getShareStatus(item: ShareCodeInfo): {
  label: string
  variant: 'success' | 'destructive' | 'warning' | 'secondary'
  active: boolean
} {
  if (item.revokedAt) return { label: '已撤销', variant: 'destructive', active: false }
  if (isExpired(item.expiresAt)) return { label: '已过期', variant: 'secondary', active: false }
  if (item.maxUses > 0 && item.usedCount >= item.maxUses) {
    return { label: '已兑满', variant: 'warning', active: true }
  }
  return { label: '生效中', variant: 'success', active: true }
}

function getGrantStatus(grant: ShareGrantInfo): {
  label: string
  variant: 'success' | 'destructive' | 'secondary'
  active: boolean
} {
  if (grant.revokedAt) return { label: '已吊销', variant: 'destructive', active: false }
  if (isExpired(grant.expiresAt)) return { label: '已过期', variant: 'secondary', active: false }
  return { label: '有效授权', variant: 'success', active: true }
}
</script>

<template>
  <div class="space-y-6">
    <!-- Top Redeem & Create Banner Grid -->
    <div class="grid gap-4 lg:grid-cols-12">
      <!-- Redeem Share Code Card -->
      <Card class="lg:col-span-7">
        <CardHeader class="pb-3">
          <div class="flex items-center gap-2">
            <Gift class="h-4 w-4 text-primary" />
            <CardTitle>兑换他人共享码</CardTitle>
          </div>
          <CardDescription>
            输入形如 <code class="font-mono text-foreground">SM-8K2P-9X4A</code> 的共享码，或直接粘贴完整的
            <code class="font-mono text-foreground">sshmon://share/...</code> 邀请链接自动解析兑换。
          </CardDescription>
        </CardHeader>
        <CardContent>
          <form @submit.prevent="handleRedeem" class="flex flex-col gap-2.5 sm:flex-row">
            <div class="flex-1">
              <Input
                v-model="redeemRawInput"
                placeholder="输入 SM-XXXX-XXXX 或粘贴 sshmon://share/SM-XXXX-XXXX?server=..."
                class="font-mono"
              />
            </div>
            <Button type="submit" :disabled="redeeming || !parsedRedeemCode" class="shrink-0">
              <Ticket class="h-4 w-4" />
              {{ redeeming ? '兑换中...' : '立即兑换接入' }}
            </Button>
          </form>
          <p
            v-if="isLinkInput && parsedRedeemCode"
            class="mt-2 flex items-center gap-1.5 text-xs text-primary"
          >
            <Sparkles class="h-3.5 w-3.5" />
            已从链接自动提取共享码：<span class="font-mono font-semibold">{{ parsedRedeemCode }}</span>
          </p>
        </CardContent>
      </Card>

      <!-- Create Share Code Entry Card -->
      <Card class="lg:col-span-5 flex flex-col justify-between border-primary/25 bg-gradient-to-br from-card to-primary/5">
        <CardHeader class="pb-3">
          <div class="flex items-center gap-2">
            <Share2 class="h-4 w-4 text-primary" />
            <CardTitle>签发最小权限共享码</CardTitle>
          </div>
          <CardDescription>
            将您的节点或指定内网 IP:端口安全共享给其他账号，由服务端签发 Ed25519 授权票据，随时可秒级吊销。
          </CardDescription>
        </CardHeader>
        <CardContent class="flex items-center justify-between gap-3">
          <div class="text-xs text-muted-foreground">
            可用自有节点：<span class="font-semibold text-foreground">{{ ownedNodes.length }}</span> 台
          </div>
          <Button @click="openCreateDialog()">
            <Plus class="h-4 w-4" />
            创建新共享码
          </Button>
        </CardContent>
      </Card>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Three Tabs Section -->
    <Tabs v-model="activeTab">
      <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <TabsList class="w-full sm:w-auto grid grid-cols-3 sm:inline-flex">
          <TabsTrigger value="created">
            我创建的共享码 ({{ createdCodes.length }})
          </TabsTrigger>
          <TabsTrigger value="given">
            已发出的授权记录 ({{ grantsGiven.length }})
          </TabsTrigger>
          <TabsTrigger value="received">
            我收到的共享授权 ({{ grantsReceived.length }})
          </TabsTrigger>
        </TabsList>

        <Button variant="outline" size="sm" :disabled="loading" @click="loadAll">
          <RefreshCw class="h-3.5 w-3.5" :class="loading ? 'animate-spin' : ''" />
          刷新记录
        </Button>
      </div>

      <!-- Tab 1: Created Share Codes -->
      <TabsContent value="created">
        <Card class="overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>共享码 / 备注</TableHead>
                <TableHead>目标节点</TableHead>
                <TableHead>授权范围</TableHead>
                <TableHead>兑换进度 & 会话上限</TableHead>
                <TableHead>有效期 & 状态</TableHead>
                <TableHead class="text-right">操作</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <TableRow v-if="createdCodes.length === 0">
                <TableCell colspan="6" class="py-12 text-center text-muted-foreground">
                  暂未创建任何共享码，点击右上角「创建新共享码」即可签发跨账号协作凭证。
                </TableCell>
              </TableRow>

              <TableRow v-for="item in createdCodes" :key="item.id">
                <TableCell>
                  <div class="space-y-1">
                    <div class="flex items-center gap-1.5">
                      <code class="rounded bg-primary/12 px-2 py-0.5 font-mono text-xs font-semibold text-primary">
                        {{ item.code }}
                      </code>
                      <button
                        type="button"
                        class="rounded p-1 text-muted-foreground hover:bg-secondary hover:text-foreground"
                        title="复制共享码"
                        @click="copyText(item.code, `code-${item.id}`, '共享码')"
                      >
                        <Check v-if="copiedKey === `code-${item.id}`" class="h-3.5 w-3.5 text-emerald-500" />
                        <Copy v-else class="h-3.5 w-3.5" />
                      </button>
                      <button
                        v-if="item.shareUrl"
                        type="button"
                        class="rounded p-1 text-muted-foreground hover:bg-secondary hover:text-foreground"
                        title="复制 sshmon:// 一键共享链接"
                        @click="copyText(item.shareUrl, `url-${item.id}`, '共享链接')"
                      >
                        <Check v-if="copiedKey === `url-${item.id}`" class="h-3.5 w-3.5 text-emerald-500" />
                        <Link2 v-else class="h-3.5 w-3.5" />
                      </button>
                    </div>
                    <p v-if="item.note" class="text-xs text-muted-foreground">{{ item.note }}</p>
                  </div>
                </TableCell>

                <TableCell>
                  <span class="font-medium">{{ item.nodeName || item.nodeId.slice(0, 8) }}</span>
                </TableCell>

                <TableCell>
                  <div class="flex flex-wrap gap-1">
                    <Badge v-if="item.allowHostMetrics" variant="success">本机监控</Badge>
                    <Badge v-if="item.allowHostPTY" variant="warning">本机终端</Badge>
                    <Badge
                      v-if="item.subnetPolicy?.mode !== 'none'"
                      variant="default"
                      :title="formatSubnetPolicyLabel(item.subnetPolicy).detail"
                    >
                      {{ formatSubnetPolicyLabel(item.subnetPolicy).label }}
                    </Badge>
                    <span
                      v-if="
                        item.subnetPolicy?.mode === 'custom_list' &&
                        (item.subnetPolicy.allowedRules?.length ?? 0) > 0
                      "
                      class="block w-full font-mono text-[11px] text-muted-foreground truncate max-w-[200px]"
                    >
                      {{ (item.subnetPolicy.allowedRules ?? []).join(', ') }}
                    </span>
                  </div>
                </TableCell>

                <TableCell>
                  <div class="text-xs space-y-0.5">
                    <div>
                      已兑换：
                      <span class="font-semibold text-foreground">{{ item.usedCount }}</span>
                      / {{ item.maxUses === 0 ? '不限' : `${item.maxUses} 人` }}
                    </div>
                    <div class="text-muted-foreground">
                      单授权会话：{{ item.maxSessions === 0 ? '不限次' : `最多 ${item.maxSessions} 次` }}
                    </div>
                  </div>
                </TableCell>

                <TableCell>
                  <div class="space-y-1">
                    <Badge :variant="getShareStatus(item).variant">
                      {{ getShareStatus(item).label }}
                    </Badge>
                    <div class="text-[11px] text-muted-foreground">
                      {{ item.expiresAt ? `${formatDateTime(item.expiresAt)} 到期` : '永不过期' }}
                    </div>
                  </div>
                </TableCell>

                <TableCell class="text-right">
                  <Button
                    v-if="!item.revokedAt"
                    variant="outline"
                    size="sm"
                    class="hover:border-destructive hover:text-destructive"
                    :disabled="revokingId === item.id"
                    @click="handleRevokeShareCode(item)"
                  >
                    <Ban class="h-3.5 w-3.5" />
                    撤销共享码
                  </Button>
                  <span v-else class="text-xs text-muted-foreground">
                    已于 {{ formatDateTime(item.revokedAt) }} 撤销
                  </span>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
        </Card>
      </TabsContent>

      <!-- Tab 2: Grants Given -->
      <TabsContent value="given">
        <Card class="overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>被授权用户 (Grantee)</TableHead>
                <TableHead>我的节点 & 来源码</TableHead>
                <TableHead>已授予权限</TableHead>
                <TableHead>累计会话数</TableHead>
                <TableHead>到期时间 & 状态</TableHead>
                <TableHead class="text-right">管理</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <TableRow v-if="grantsGiven.length === 0">
                <TableCell colspan="6" class="py-12 text-center text-muted-foreground">
                  暂无其他用户兑换您的共享码。
                </TableCell>
              </TableRow>

              <TableRow v-for="grant in grantsGiven" :key="grant.id">
                <TableCell>
                  <div class="font-semibold text-foreground">@{{ grant.granteeUsername }}</div>
                  <div class="text-[11px] text-muted-foreground">
                    兑换于 {{ formatDateTime(grant.createdAt) }}
                  </div>
                </TableCell>

                <TableCell>
                  <div class="font-medium">{{ grant.nodeName }}</div>
                  <code class="font-mono text-[11px] text-muted-foreground">{{ grant.code }}</code>
                </TableCell>

                <TableCell>
                  <div class="flex flex-wrap gap-1">
                    <Badge v-if="grant.allowHostMetrics" variant="success">本机监控</Badge>
                    <Badge v-if="grant.allowHostPTY" variant="warning">本机终端</Badge>
                    <Badge v-if="grant.subnetPolicy?.mode !== 'none'" variant="default">
                      {{ formatSubnetPolicyLabel(grant.subnetPolicy).label }}
                    </Badge>
                  </div>
                </TableCell>

                <TableCell class="text-xs">
                  {{ grant.usedSessions }} / {{ grant.maxSessions === 0 ? '不限' : grant.maxSessions }}
                </TableCell>

                <TableCell>
                  <div class="space-y-1">
                    <Badge :variant="getGrantStatus(grant).variant">
                      {{ getGrantStatus(grant).label }}
                    </Badge>
                    <div class="text-[11px] text-muted-foreground">
                      {{ grant.expiresAt ? formatDateTime(grant.expiresAt) : '永不过期' }}
                    </div>
                  </div>
                </TableCell>

                <TableCell class="text-right">
                  <Button
                    v-if="!grant.revokedAt"
                    variant="outline"
                    size="sm"
                    class="hover:border-destructive hover:text-destructive"
                    :disabled="revokingId === grant.id"
                    @click="handleRevokeGrant(grant, false)"
                  >
                    <UserMinus class="h-3.5 w-3.5" />
                    踢出吊销
                  </Button>
                  <span v-else class="text-xs text-muted-foreground">已吊销</span>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
        </Card>
      </TabsContent>

      <!-- Tab 3: Grants Received -->
      <TabsContent value="received">
        <Card class="overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>共享节点 & 所有者</TableHead>
                <TableHead>我的可用权限</TableHead>
                <TableHead>加密票据 (GrantTicket)</TableHead>
                <TableHead>会话用量</TableHead>
                <TableHead>有效期 & 状态</TableHead>
                <TableHead class="text-right">操作</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <TableRow v-if="grantsReceived.length === 0">
                <TableCell colspan="6" class="py-12 text-center text-muted-foreground">
                  暂未收到任何跨账号共享授权，可在上方输入共享码兑换接入。
                </TableCell>
              </TableRow>

              <TableRow v-for="grant in grantsReceived" :key="grant.id">
                <TableCell>
                  <div class="font-semibold text-foreground">{{ grant.nodeName }}</div>
                  <div class="text-xs text-muted-foreground">
                    来自 @{{ grant.ownerUsername }} · <code class="font-mono">{{ grant.code }}</code>
                  </div>
                </TableCell>

                <TableCell>
                  <div class="flex flex-wrap gap-1">
                    <Badge v-if="grant.allowHostMetrics" variant="success">本机监控</Badge>
                    <Badge v-if="grant.allowHostPTY" variant="warning">本机终端</Badge>
                    <Badge
                      v-if="grant.subnetPolicy?.mode !== 'none'"
                      variant="default"
                      :title="formatSubnetPolicyLabel(grant.subnetPolicy).detail"
                    >
                      {{ formatSubnetPolicyLabel(grant.subnetPolicy).label }}
                    </Badge>
                  </div>
                </TableCell>

                <TableCell>
                  <Badge v-if="grant.grantTicket" variant="outline" class="font-mono text-[11px]">
                    <ShieldCheck class="h-3 w-3 text-emerald-500" />
                    Ed25519 已签发
                  </Badge>
                  <span v-else class="text-xs text-muted-foreground">—</span>
                </TableCell>

                <TableCell class="text-xs">
                  {{ grant.usedSessions }} / {{ grant.maxSessions === 0 ? '不限' : grant.maxSessions }}
                </TableCell>

                <TableCell>
                  <div class="space-y-1">
                    <Badge :variant="getGrantStatus(grant).variant">
                      {{ getGrantStatus(grant).label }}
                    </Badge>
                    <div class="text-[11px] text-muted-foreground">
                      {{ grant.expiresAt ? formatDateTime(grant.expiresAt) : '永不过期' }}
                    </div>
                  </div>
                </TableCell>

                <TableCell class="text-right">
                  <Button
                    v-if="!grant.revokedAt"
                    variant="outline"
                    size="sm"
                    class="hover:border-destructive hover:text-destructive"
                    :disabled="revokingId === grant.id"
                    @click="handleRevokeGrant(grant, true)"
                  >
                    退出共享
                  </Button>
                  <span v-else class="text-xs text-muted-foreground">已失效</span>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
        </Card>
      </TabsContent>
    </Tabs>

    <!-- Create Share Code Modal -->
    <Dialog v-model:open="createOpen">
      <DialogContent class="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>创建跨账号节点共享码</DialogTitle>
          <DialogDescription>
            配置细粒度权限边界与兑换规则，生成一次性或多人数可兑换的加密授权共享码。
          </DialogDescription>
        </DialogHeader>

        <!-- Success Result View inside Modal -->
        <div v-if="newlyCreatedShare" class="space-y-4 py-2">
          <Alert variant="success">
            <ShieldCheck class="h-4 w-4" />
            <AlertDescription>
              共享码已签发成功！接收方可在 Web 控制台或 SSH Mon 客户端直接粘贴下方共享码或一键链接完成兑换。
            </AlertDescription>
          </Alert>

          <div class="space-y-3 rounded-xl border border-border bg-muted/40 p-4">
            <div class="space-y-1.5">
              <Label class="text-xs text-muted-foreground">共享码 (Share Code)</Label>
              <div class="flex items-center gap-2">
                <Input :model-value="newlyCreatedShare.code" readonly class="font-mono font-bold text-primary" />
                <Button
                  type="button"
                  variant="secondary"
                  @click="copyText(newlyCreatedShare.code, 'modal-code', '共享码')"
                >
                  <Copy class="h-4 w-4" />
                  复制共享码
                </Button>
              </div>
            </div>

            <div class="space-y-1.5">
              <Label class="text-xs text-muted-foreground">客户端唤醒链接 (Share URL)</Label>
              <div class="flex items-center gap-2">
                <Input :model-value="newlyCreatedShare.shareUrl" readonly class="font-mono text-xs" />
                <Button
                  type="button"
                  variant="secondary"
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
              继续创建另一个
            </Button>
            <Button type="button" @click="createOpen = false">完成</Button>
          </DialogFooter>
        </div>

        <!-- Creation Form -->
        <form v-else @submit.prevent="handleCreateShare" class="space-y-4">
          <Alert v-if="ownedNodes.length === 0" variant="warning">
            <AlertTriangle class="h-4 w-4" />
            <AlertDescription>
              您当前账号下暂无已注册的自有节点，请先在客户端登录并注册设备后再创建共享码。
            </AlertDescription>
          </Alert>

          <div class="grid gap-4 sm:grid-cols-2">
            <div class="space-y-2">
              <Label>选择要共享的自有节点</Label>
              <NativeSelect v-model="selectedNodeId" :disabled="ownedNodes.length === 0">
                <option v-if="ownedNodes.length === 0" value="">暂无可用节点</option>
                <option v-for="n in ownedNodes" :key="n.id" :value="n.id">
                  {{ n.name }} ({{ n.online ? '在线' : '离线' }})
                </option>
              </NativeSelect>
            </div>

            <div class="space-y-2">
              <Label for="share-note">共享备注 (note)</Label>
              <Input
                id="share-note"
                v-model="shareNote"
                placeholder="例如: 给运维同事排查数据库临时授权"
              />
            </div>
          </div>

          <!-- Independent Host Auth Switches -->
          <div class="space-y-2.5">
            <Label class="text-xs font-semibold">本机能力授权开关</Label>

            <div class="flex items-center justify-between gap-4 rounded-lg border border-border p-3">
              <div>
                <div class="text-sm font-medium">允许查看本机监控指标</div>
                <p class="text-xs text-muted-foreground">授予被共享方实时读取该节点系统监控指标的只读权限</p>
              </div>
              <Switch v-model="shareAllowMetrics" />
            </div>

            <div class="space-y-2 rounded-lg border border-border p-3">
              <div class="flex items-center justify-between gap-4">
                <div>
                  <div class="text-sm font-medium">允许打开本机交互终端</div>
                  <p class="text-xs text-muted-foreground">默认关闭；仅在完全信任接收方时才开启本机 PTY Shell 访问</p>
                </div>
                <Switch v-model="shareAllowPTY" />
              </div>

              <Alert variant="warning" class="py-2">
                <AlertTriangle class="h-4 w-4" />
                <AlertDescription>
                  {{
                    shareAllowPTY
                      ? '高危权限已开启：兑换此共享码的用户将可直接打开该节点的交互式 Shell 终端！'
                      : '安全建议：保持关闭状态时，对方仅能使用监控或下方的内网连接器转发，无法进入本机终端。'
                  }}
                </AlertDescription>
              </Alert>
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

          <!-- Usage Controls -->
          <div class="grid gap-3.5 sm:grid-cols-3 pt-1">
            <div class="space-y-2">
              <Label>最大兑换人数 (maxUses)</Label>
              <NativeSelect v-model="maxUsesPreset">
                <option value="1">1 人 (单人专属)</option>
                <option value="5">5 人</option>
                <option value="10">10 人</option>
                <option value="0">0 (不限人数)</option>
                <option value="custom">自定义人数...</option>
              </NativeSelect>
              <Input
                v-if="maxUsesPreset === 'custom'"
                v-model="customMaxUses"
                type="number"
                min="1"
                placeholder="输入最大兑换人数"
              />
            </div>

            <div class="space-y-2">
              <Label>单授权最大会话次数</Label>
              <NativeSelect v-model="maxSessionsPreset">
                <option value="0">0 (不限连接次数)</option>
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

            <div class="space-y-2">
              <Label>有效期限 (expiresIn)</Label>
              <NativeSelect
                :model-value="String(expiresPreset)"
                @update:model-value="(v) => (expiresPreset = Number(v))"
              >
                <option value="3600">1 小时</option>
                <option value="86400">24 小时</option>
                <option value="604800">7 天</option>
                <option value="2592000">30 天</option>
                <option value="0">永不过期</option>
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
  </div>
</template>
