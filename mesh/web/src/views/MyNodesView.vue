<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import {
  Activity,
  AlertTriangle,
  Cpu,
  Edit3,
  Laptop,
  Network,
  RefreshCw,
  Search,
  Server,
  Share2,
  Shield,
  Sliders,
  Terminal,
  Trash2,
  Unplug,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { NodeInfo, SubnetMode } from '@/types/api'
import {
  formatOSLabel,
  formatRelativeTime,
  formatSubnetPolicyLabel,
  getNATMeta,
} from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Card, CardContent } from '@/components/ui/card'
import { Button } from '@/components/ui/button'
import { Badge } from '@/components/ui/badge'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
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

const router = useRouter()
const { toast } = useToast()

const nodes = ref<NodeInfo[]>([])
const loading = ref(false)
const errorMsg = ref('')

const searchQuery = ref('')
const scopeFilter = ref<'all' | 'owned' | 'shared' | 'online'>('all')

// Rename Dialog State
const renameOpen = ref(false)
const renameTarget = ref<NodeInfo | null>(null)
const renameInput = ref('')
const renameSubmitting = ref(false)

// Policy Dialog State
const policyOpen = ref(false)
const policyTarget = ref<NodeInfo | null>(null)
const policyAllowMetrics = ref(true)
const policyAllowPTY = ref(false)
const policyActAsConnector = ref(false)
const policySubnetMode = ref<SubnetMode>('none')
const policySubnetRules = ref<string[]>([])
const policySubmitting = ref(false)

// Delete / Leave Dialog State
const deleteOpen = ref(false)
const deleteTarget = ref<NodeInfo | null>(null)
const deleteSubmitting = ref(false)

async function fetchNodes() {
  loading.value = true
  errorMsg.value = ''
  try {
    nodes.value = await api.nodes.list()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '加载节点列表失败'
  } finally {
    loading.value = false
  }
}

onMounted(fetchNodes)

const stats = computed(() => {
  const total = nodes.value.length
  const online = nodes.value.filter((n) => n.online).length
  const owned = nodes.value.filter((n) => !n.isSharedWithMe).length
  const shared = nodes.value.filter((n) => Boolean(n.isSharedWithMe)).length
  const directCapable = nodes.value.filter((n) => getNATMeta(n.natType).p2pDirect).length
  return { total, online, owned, shared, directCapable }
})

const filteredNodes = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return nodes.value.filter((node) => {
    if (scopeFilter.value === 'owned' && node.isSharedWithMe) return false
    if (scopeFilter.value === 'shared' && !node.isSharedWithMe) return false
    if (scopeFilter.value === 'online' && !node.online) return false

    if (!q) return true
    return (
      node.name.toLowerCase().includes(q) ||
      node.hostname.toLowerCase().includes(q) ||
      node.ownerUsername.toLowerCase().includes(q) ||
      node.osType.toLowerCase().includes(q) ||
      (node.lanSubnets ?? []).some((s) => s.toLowerCase().includes(q))
    )
  })
})

function openRenameDialog(node: NodeInfo) {
  renameTarget.value = node
  renameInput.value = node.name
  renameOpen.value = true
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

function openPolicyDialog(node: NodeInfo) {
  policyTarget.value = node
  policyAllowMetrics.value = node.allowHostMetrics
  policyAllowPTY.value = node.allowHostPTY
  policyActAsConnector.value = node.actAsConnector
  policySubnetMode.value = node.subnetPolicy?.mode || 'none'
  policySubnetRules.value = [...(node.subnetPolicy?.allowedRules ?? [])]
  policyOpen.value = true
}

function handlePolicyModeChange(mode: SubnetMode) {
  policySubnetMode.value = mode
  if (mode !== 'none' && !policyActAsConnector.value) {
    policyActAsConnector.value = true
  }
}

async function submitPolicy() {
  if (!policyTarget.value) return
  if (
    policyActAsConnector.value &&
    policySubnetMode.value === 'custom_list' &&
    policySubnetRules.value.length === 0
  ) {
    toast({
      title: '请添加至少一条子网白名单规则',
      description: '选择「指定白名单」模式时，请填写允许转发的 CIDR 或 IP(:端口)',
      variant: 'destructive',
    })
    return
  }

  policySubmitting.value = true
  try {
    const effectiveMode: SubnetMode = policyActAsConnector.value ? policySubnetMode.value : 'none'
    const updated = await api.nodes.updatePolicy(policyTarget.value.id, {
      allowHostMetrics: policyAllowMetrics.value,
      allowHostPTY: policyAllowPTY.value,
      actAsConnector: policyActAsConnector.value && effectiveMode !== 'none',
      subnetPolicy: {
        mode: effectiveMode,
        allowedRules: effectiveMode === 'custom_list' ? policySubnetRules.value : [],
      },
    })
    nodes.value = nodes.value.map((n) => (n.id === updated.id ? updated : n))
    toast({
      title: '节点安全策略已实时下发',
      description: `已通过信令通道同步至节点「${updated.name}」`,
      variant: 'success',
    })
    policyOpen.value = false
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
        description: `节点「${target.name}」已从您的组网中移除`,
        variant: 'success',
      })
    }
    deleteOpen.value = false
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

function goCreateShare(node: NodeInfo) {
  router.push({ path: '/shares', query: { createForNode: node.id } })
}
</script>

<template>
  <div class="space-y-6">
    <!-- Top Summary KPI Strip -->
    <div class="grid gap-4 sm:grid-cols-2 xl:grid-cols-4">
      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">全部可达节点</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight">{{ stats.total }}</p>
            <p class="mt-1 text-xs text-muted-foreground">
              自有 {{ stats.owned }} 台 · 共享接入 {{ stats.shared }} 台
            </p>
          </div>
          <div class="flex h-10 w-10 items-center justify-center rounded-xl bg-primary/12 text-primary">
            <Server class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>

      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">在线活跃节点</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight text-emerald-500">
              {{ stats.online }}
              <span class="text-sm font-normal text-muted-foreground">/ {{ stats.total }}</span>
            </p>
            <p class="mt-1 text-xs text-muted-foreground">信令长连接实时状态同步</p>
          </div>
          <div class="flex h-10 w-10 items-center justify-center rounded-xl bg-emerald-500/12 text-emerald-500">
            <Activity class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>

      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">可直连穿透节点</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight">{{ stats.directCapable }}</p>
            <p class="mt-1 text-xs text-muted-foreground">公网/IPv6、Easy NAT 与顺序对称</p>
          </div>
          <div class="flex h-10 w-10 items-center justify-center rounded-xl bg-sky-500/12 text-sky-500">
            <Network class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>

      <Card>
        <CardContent class="flex items-center justify-between p-5">
          <div>
            <p class="text-xs font-medium text-muted-foreground">跨账号共享接入</p>
            <p class="mt-1.5 text-2xl font-bold tracking-tight">{{ stats.shared }}</p>
            <p class="mt-1 text-xs text-muted-foreground">通过签名票据安全授权访问</p>
          </div>
          <div class="flex h-10 w-10 items-center justify-center rounded-xl bg-amber-500/12 text-amber-500">
            <Share2 class="h-5 w-5" />
          </div>
        </CardContent>
      </Card>
    </div>

    <!-- Filter & Search Bar -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="flex flex-wrap items-center gap-1.5">
        <Button
          v-for="tab in [
            { key: 'all', label: `全部 (${stats.total})` },
            { key: 'owned', label: `我的设备 (${stats.owned})` },
            { key: 'shared', label: `他人共享 (${stats.shared})` },
            { key: 'online', label: `仅看在线 (${stats.online})` },
          ]"
          :key="tab.key"
          size="sm"
          :variant="scopeFilter === tab.key ? 'default' : 'outline'"
          @click="scopeFilter = tab.key as typeof scopeFilter"
        >
          {{ tab.label }}
        </Button>
      </div>

      <div class="flex items-center gap-2">
        <div class="relative w-full sm:w-64">
          <Search class="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
          <Input
            v-model="searchQuery"
            placeholder="搜索设备名称、主机名、网段..."
            class="pl-9"
          />
        </div>
        <Button variant="outline" size="default" :disabled="loading" @click="fetchNodes">
          <RefreshCw class="h-4 w-4" :class="loading ? 'animate-spin' : ''" />
          刷新
        </Button>
      </div>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Nodes Table Card -->
    <Card class="overflow-hidden">
      <Table>
        <TableHeader>
          <TableRow>
            <TableHead>节点设备 / 归属</TableHead>
            <TableHead>系统平台</TableHead>
            <TableHead>NAT 穿透类型 & 端点</TableHead>
            <TableHead>本机访问授权</TableHead>
            <TableHead>子网路由连接器 (Subnet)</TableHead>
            <TableHead class="text-right">操作管理</TableHead>
          </TableRow>
        </TableHeader>

        <TableBody>
          <TableRow v-if="loading && nodes.length === 0">
            <TableCell colspan="6" class="py-14 text-center text-muted-foreground">
              正在加载组网设备拓扑...
            </TableCell>
          </TableRow>

          <TableRow v-else-if="filteredNodes.length === 0">
            <TableCell colspan="6" class="py-14 text-center">
              <div class="mx-auto max-w-md space-y-2">
                <Laptop class="mx-auto h-8 w-8 text-muted-foreground/60" />
                <p class="text-sm font-medium text-foreground">暂无匹配的组网节点</p>
                <p class="text-xs text-muted-foreground leading-relaxed">
                  在任意 macOS / Linux 主机或 SSH Mon 客户端登录此账号启动
                  <code class="rounded bg-muted px-1.5 py-0.5 font-mono">sshmon-netd</code>，或前往「共享码与跨账号授权」兑换他人共享码即可接入。
                </p>
              </div>
            </TableCell>
          </TableRow>

          <TableRow v-for="node in filteredNodes" :key="node.id">
            <!-- Status + Name + Owner -->
            <TableCell>
              <div class="flex items-start gap-3">
                <span class="relative mt-1.5 flex h-2.5 w-2.5 shrink-0">
                  <span
                    v-if="node.online"
                    class="absolute inline-flex h-full w-full animate-ping rounded-full bg-emerald-400 opacity-75"
                  />
                  <span
                    class="relative inline-flex h-2.5 w-2.5 rounded-full"
                    :class="node.online ? 'bg-emerald-500' : 'bg-slate-400 dark:bg-slate-600'"
                  />
                </span>
                <div class="min-w-0">
                  <div class="flex flex-wrap items-center gap-2">
                    <span class="font-semibold text-foreground">{{ node.name }}</span>
                    <Badge v-if="node.isSharedWithMe" variant="info" class="text-[11px]">
                      来自 @{{ node.ownerUsername }}
                    </Badge>
                    <Badge v-else variant="outline" class="text-[10px] text-muted-foreground">
                      自有设备
                    </Badge>
                  </div>
                  <div class="mt-0.5 flex flex-wrap items-center gap-x-2 gap-y-0.5 text-xs text-muted-foreground">
                    <span class="font-mono">{{ node.hostname || node.id.slice(0, 8) }}</span>
                    <span>·</span>
                    <span>{{ node.online ? '当前在线' : `离线 (${formatRelativeTime(node.lastSeenAt)})` }}</span>
                  </div>
                </div>
              </div>
            </TableCell>

            <!-- OS Badge -->
            <TableCell>
              <div class="space-y-1">
                <Badge variant="secondary">{{ formatOSLabel(node.osType) }}</Badge>
                <div v-if="node.version" class="font-mono text-[11px] text-muted-foreground">
                  v{{ node.version.replace(/^v/, '') }}
                </div>
              </div>
            </TableCell>

            <!-- NAT Type & Endpoints -->
            <TableCell>
              <div class="space-y-1">
                <Badge :variant="getNATMeta(node.natType).tone">
                  {{ getNATMeta(node.natType).label }}
                </Badge>
                <div
                  v-if="node.endpoints && node.endpoints.length > 0"
                  class="font-mono text-[11px] text-muted-foreground truncate max-w-[210px]"
                  :title="node.endpoints.map((e) => `${e.kind}:${e.addr}`).join(', ')"
                >
                  {{ node.endpoints[0]?.addr }}
                  <span v-if="node.endpoints.length > 1">+{{ node.endpoints.length - 1 }}</span>
                </div>
              </div>
            </TableCell>

            <!-- Local Host Auth Flags -->
            <TableCell>
              <div class="flex flex-wrap gap-1.5">
                <Badge :variant="node.allowHostMetrics ? 'success' : 'secondary'">
                  <Cpu class="h-3 w-3" />
                  本机监控 {{ node.allowHostMetrics ? '开启' : '关闭' }}
                </Badge>
                <Badge :variant="node.allowHostPTY ? 'warning' : 'secondary'">
                  <Terminal class="h-3 w-3" />
                  本机终端 {{ node.allowHostPTY ? '开启' : '关闭' }}
                </Badge>
              </div>
            </TableCell>

            <!-- Subnet Connector Policy -->
            <TableCell>
              <div class="space-y-1">
                <Badge
                  :variant="
                    formatSubnetPolicyLabel(
                      node.subnetPolicy,
                      node.isSharedWithMe ? true : node.actAsConnector,
                    ).mode === 'none'
                      ? 'secondary'
                      : 'default'
                  "
                >
                  <Shield class="h-3 w-3" />
                  {{
                    formatSubnetPolicyLabel(
                      node.subnetPolicy,
                      node.isSharedWithMe ? true : node.actAsConnector,
                    ).label
                  }}
                </Badge>
                <div
                  v-if="
                    formatSubnetPolicyLabel(
                      node.subnetPolicy,
                      node.isSharedWithMe ? true : node.actAsConnector,
                    ).mode === 'custom_list' && (node.subnetPolicy?.allowedRules?.length ?? 0) > 0
                  "
                  class="font-mono text-[11px] text-muted-foreground truncate max-w-[220px]"
                  :title="(node.subnetPolicy.allowedRules ?? []).join(', ')"
                >
                  {{ (node.subnetPolicy.allowedRules ?? []).join(', ') }}
                </div>
                <div
                  v-else-if="
                    formatSubnetPolicyLabel(
                      node.subnetPolicy,
                      node.isSharedWithMe ? true : node.actAsConnector,
                    ).mode === 'lan_auto' && (node.lanSubnets?.length ?? 0) > 0
                  "
                  class="font-mono text-[11px] text-muted-foreground truncate max-w-[220px]"
                >
                  {{ (node.lanSubnets ?? []).join(', ') }}
                </div>
              </div>
            </TableCell>

            <!-- Actions -->
            <TableCell class="text-right">
              <div v-if="!node.isSharedWithMe" class="inline-flex items-center justify-end gap-1.5">
                <Button
                  variant="outline"
                  size="sm"
                  title="为此节点创建跨账号共享码"
                  @click="goCreateShare(node)"
                >
                  <Share2 class="h-3.5 w-3.5 text-primary" />
                  共享
                </Button>
                <Button
                  variant="outline"
                  size="sm"
                  title="配置本机权限与内网子网路由策略"
                  @click="openPolicyDialog(node)"
                >
                  <Sliders class="h-3.5 w-3.5" />
                  策略
                </Button>
                <Button
                  variant="ghost"
                  size="icon"
                  class="h-8 w-8"
                  title="重命名设备"
                  @click="openRenameDialog(node)"
                >
                  <Edit3 class="h-3.5 w-3.5" />
                </Button>
                <Button
                  variant="ghost"
                  size="icon"
                  class="h-8 w-8 hover:text-destructive"
                  title="移除设备"
                  @click="openDeleteDialog(node)"
                >
                  <Trash2 class="h-3.5 w-3.5" />
                </Button>
              </div>
              <div v-else class="inline-flex items-center justify-end">
                <Button
                  v-if="node.grantId"
                  variant="outline"
                  size="sm"
                  class="text-muted-foreground hover:text-destructive"
                  @click="openDeleteDialog(node)"
                >
                  <Unplug class="h-3.5 w-3.5" />
                  退出共享
                </Button>
              </div>
            </TableCell>
          </TableRow>
        </TableBody>
      </Table>
    </Card>

    <!-- Rename Node Modal -->
    <Dialog v-model:open="renameOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>重命名组网设备</DialogTitle>
          <DialogDescription>
            为节点「{{ renameTarget?.hostname || renameTarget?.name }}」设置易于识别的显示名称。
          </DialogDescription>
        </DialogHeader>
        <form @submit.prevent="submitRename" class="space-y-4">
          <div class="space-y-2">
            <Label for="rename-node-input">设备显示名称</Label>
            <Input
              id="rename-node-input"
              v-model="renameInput"
              placeholder="例如: 家里群晖 NAS / 办公室跳板机"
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

    <!-- Edit Node Self Policy Modal -->
    <Dialog v-model:open="policyOpen">
      <DialogContent class="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>配置节点访问与子网路由策略</DialogTitle>
          <DialogDescription>
            控制节点「{{ policyTarget?.name }}」对外暴露的本机访问能力及内网连接器白名单（保存后通过 WSS 实时推送生效）。
          </DialogDescription>
        </DialogHeader>

        <div class="space-y-4">
          <!-- Host Metrics Switch -->
          <div class="flex items-center justify-between gap-4 rounded-lg border border-border p-3.5">
            <div class="space-y-0.5">
              <div class="text-sm font-medium">允许查看本机监控指标 (allowHostMetrics)</div>
              <p class="text-xs text-muted-foreground">
                允许无需开启 sshd 即可通过 P2P 流实时采集 CPU、内存、磁盘与网卡流量。
              </p>
            </div>
            <Switch v-model="policyAllowMetrics" />
          </div>

          <!-- Host PTY Switch -->
          <div class="space-y-2 rounded-lg border border-border p-3.5">
            <div class="flex items-center justify-between gap-4">
              <div class="space-y-0.5">
                <div class="text-sm font-medium">允许打开本机交互终端 (allowHostPTY)</div>
                <p class="text-xs text-muted-foreground">
                  允许授权节点直接打开此设备当前运行用户的原生 PTY 交互式终端。
                </p>
              </div>
              <Switch v-model="policyAllowPTY" />
            </div>
            <Alert v-if="policyAllowPTY" variant="warning" class="mt-2 py-2.5">
              <AlertTriangle class="h-4 w-4" />
              <AlertDescription>
                安全提示：开启本机交互终端将赋予您账号下的其他设备（以及显式勾选了 PTY 权限的共享授权方）直接执行本机 Shell 命令的能力。
              </AlertDescription>
            </Alert>
          </div>

          <!-- Act As Connector Switch -->
          <div class="flex items-center justify-between gap-4 rounded-lg border border-border p-3.5">
            <div class="space-y-0.5">
              <div class="text-sm font-medium">启用内网子网路由连接器 (actAsConnector)</div>
              <p class="text-xs text-muted-foreground">
                将本节点作为跳板网关，安全代理访问其所在内网的其他 SSH / TCP 主机。
              </p>
            </div>
            <Switch
              :model-value="policyActAsConnector"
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

          <!-- Subnet Policy Mode & Rules -->
          <div v-if="policyActAsConnector" class="pt-1">
            <SubnetRulesEditor
              :mode="policySubnetMode"
              :rules="policySubnetRules"
              :lan-subnets="policyTarget?.lanSubnets ?? []"
              context="node"
              @update:mode="handlePolicyModeChange"
              @update:rules="(r) => (policySubnetRules = r)"
            />
          </div>
        </div>

        <DialogFooter>
          <Button type="button" variant="outline" @click="policyOpen = false">取消</Button>
          <Button type="button" :disabled="policySubmitting" @click="submitPolicy">
            {{ policySubmitting ? '正在同步策略...' : '保存并实时下发' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>

    <!-- Delete / Leave Confirmation Modal -->
    <Dialog v-model:open="deleteOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>
            {{ deleteTarget?.isSharedWithMe ? '确认退出共享设备' : '确认解绑移除设备' }}
          </DialogTitle>
          <DialogDescription>
            <template v-if="deleteTarget?.isSharedWithMe">
              退出后您将立即失去对 @{{ deleteTarget.ownerUsername }} 共享节点「{{ deleteTarget.name }}」的访问授权。
            </template>
            <template v-else>
              移除后节点「{{ deleteTarget?.name }}」的组网身份及相关连接将被立即吊销，此操作不可恢复。
            </template>
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" @click="deleteOpen = false">取消</Button>
          <Button
            type="button"
            variant="destructive"
            :disabled="deleteSubmitting"
            @click="confirmDeleteOrLeave"
          >
            {{ deleteSubmitting ? '处理中...' : deleteTarget?.isSharedWithMe ? '确认退出' : '确认移除' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
