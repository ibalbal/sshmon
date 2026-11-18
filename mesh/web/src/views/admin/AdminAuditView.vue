<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Ban,
  Cpu,
  RefreshCw,
  Search,
  Shield,
  Terminal,
  Trash2,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { NodeInfo, ShareCodeInfo, ShareGrantInfo } from '@/types/api'
import {
  formatDateTime,
  formatOSLabel,
  formatRelativeTime,
  formatSubnetPolicyLabel,
  getNATMeta,
  isExpired,
} from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Card } from '@/components/ui/card'
import { Button } from '@/components/ui/button'
import { Badge } from '@/components/ui/badge'
import { Input } from '@/components/ui/input'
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

const { toast } = useToast()

const activeTab = ref('nodes')
const loading = ref(false)
const errorMsg = ref('')
const searchQuery = ref('')

const allNodes = ref<NodeInfo[]>([])
const allShares = ref<ShareCodeInfo[]>([])
const allGrants = ref<ShareGrantInfo[]>([])

// Confirm Force Delete Node Dialog
const forceDeleteNodeTarget = ref<NodeInfo | null>(null)
const forceDeleteOpen = ref(false)
const actionBusyId = ref<string | null>(null)

async function loadAuditData() {
  loading.value = true
  errorMsg.value = ''
  try {
    const [nodes, sharesRes] = await Promise.all([
      api.admin.listNodes(),
      api.admin.listShares(),
    ])
    allNodes.value = nodes
    allShares.value = sharesRes.shares
    allGrants.value = sharesRes.grants
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '加载全网审计数据失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadAuditData)

const filteredNodes = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  if (!q) return allNodes.value
  return allNodes.value.filter(
    (n) =>
      n.name.toLowerCase().includes(q) ||
      n.hostname.toLowerCase().includes(q) ||
      n.ownerUsername.toLowerCase().includes(q) ||
      n.osType.toLowerCase().includes(q),
  )
})

const filteredShares = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  if (!q) return allShares.value
  return allShares.value.filter(
    (s) =>
      s.code.toLowerCase().includes(q) ||
      s.ownerUsername.toLowerCase().includes(q) ||
      s.nodeName.toLowerCase().includes(q) ||
      s.note.toLowerCase().includes(q),
  )
})

const filteredGrants = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  if (!q) return allGrants.value
  return allGrants.value.filter(
    (g) =>
      g.code.toLowerCase().includes(q) ||
      g.ownerUsername.toLowerCase().includes(q) ||
      g.granteeUsername.toLowerCase().includes(q) ||
      g.nodeName.toLowerCase().includes(q),
  )
})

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
      title: '已强制移除违规或失联节点',
      description: `@${target.ownerUsername} 的节点「${target.name}」已从全网清退`,
      variant: 'success',
    })
    forceDeleteOpen.value = false
  } catch (err) {
    toast({
      title: '强制移除节点失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    actionBusyId.value = null
  }
}

async function handleForceRevokeShare(share: ShareCodeInfo) {
  actionBusyId.value = share.id
  try {
    await api.admin.revokeShare(share.id)
    await loadAuditData()
    toast({
      title: '共享码已强制吊销',
      description: `${share.code} (@${share.ownerUsername}) 及其级联授权已被管理员封禁`,
      variant: 'success',
    })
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

function getShareAuditStatus(s: ShareCodeInfo) {
  if (s.revokedAt) return { label: '已吊销', variant: 'destructive' as const }
  if (isExpired(s.expiresAt)) return { label: '已过期', variant: 'secondary' as const }
  return { label: '生效中', variant: 'success' as const }
}
</script>

<template>
  <div class="space-y-6">
    <!-- Top Search & Refresh Bar -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="relative w-full sm:w-80">
        <Search class="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
        <Input
          v-model="searchQuery"
          placeholder="检索用户名、设备名、主机名或共享码..."
          class="pl-9"
        />
      </div>

      <Button variant="outline" size="default" :disabled="loading" @click="loadAuditData">
        <RefreshCw class="h-4 w-4" :class="loading ? 'animate-spin' : ''" />
        刷新审计台账
      </Button>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <Tabs v-model="activeTab">
      <TabsList class="grid w-full grid-cols-3 sm:w-auto sm:inline-flex">
        <TabsTrigger value="nodes">全网注册设备 ({{ allNodes.length }})</TabsTrigger>
        <TabsTrigger value="shares">全网共享码 ({{ allShares.length }})</TabsTrigger>
        <TabsTrigger value="grants">跨账号授权链路 ({{ allGrants.length }})</TabsTrigger>
      </TabsList>

      <!-- Tab 1: All Nodes -->
      <TabsContent value="nodes">
        <Card class="overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>节点名称 & 主机名</TableHead>
                <TableHead>所属租户</TableHead>
                <TableHead>系统 / NAT 映射</TableHead>
                <TableHead>暴露权限审计</TableHead>
                <TableHead>最后活跃</TableHead>
                <TableHead class="text-right">管理员管控</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <TableRow v-if="filteredNodes.length === 0">
                <TableCell colspan="6" class="py-12 text-center text-muted-foreground">
                  暂无匹配的注册节点记录
                </TableCell>
              </TableRow>

              <TableRow v-for="node in filteredNodes" :key="node.id">
                <TableCell>
                  <div class="flex items-center gap-2.5">
                    <span
                      class="h-2.5 w-2.5 rounded-full shrink-0"
                      :class="node.online ? 'bg-emerald-500' : 'bg-slate-500'"
                    />
                    <div>
                      <div class="font-semibold text-foreground">{{ node.name }}</div>
                      <div class="font-mono text-[11px] text-muted-foreground">
                        {{ node.hostname || node.id.slice(0, 10) }}
                      </div>
                    </div>
                  </div>
                </TableCell>

                <TableCell>
                  <span class="font-medium">@{{ node.ownerUsername }}</span>
                </TableCell>

                <TableCell>
                  <div class="flex flex-wrap items-center gap-1.5">
                    <Badge variant="secondary">{{ formatOSLabel(node.osType) }}</Badge>
                    <Badge :variant="getNATMeta(node.natType).tone">
                      {{ getNATMeta(node.natType).shortLabel }}
                    </Badge>
                  </div>
                </TableCell>

                <TableCell>
                  <div class="flex flex-wrap gap-1">
                    <Badge v-if="node.allowHostMetrics" variant="success">
                      <Cpu class="h-3 w-3" />
                      监控
                    </Badge>
                    <Badge v-if="node.allowHostPTY" variant="warning">
                      <Terminal class="h-3 w-3" />
                      PTY终端
                    </Badge>
                    <Badge
                      v-if="node.actAsConnector && node.subnetPolicy?.mode !== 'none'"
                      variant="default"
                      :title="formatSubnetPolicyLabel(node.subnetPolicy, node.actAsConnector).detail"
                    >
                      <Shield class="h-3 w-3" />
                      {{ formatSubnetPolicyLabel(node.subnetPolicy, node.actAsConnector).label }}
                    </Badge>
                  </div>
                </TableCell>

                <TableCell class="text-xs text-muted-foreground">
                  {{ node.online ? '当前在线' : formatRelativeTime(node.lastSeenAt) }}
                </TableCell>

                <TableCell class="text-right">
                  <Button
                    variant="outline"
                    size="sm"
                    class="hover:border-destructive hover:text-destructive"
                    @click="openForceDeleteNode(node)"
                  >
                    <Trash2 class="h-3.5 w-3.5" />
                    强制移除
                  </Button>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
        </Card>
      </TabsContent>

      <!-- Tab 2: All Share Codes -->
      <TabsContent value="shares">
        <Card class="overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>共享码 & 备注</TableHead>
                <TableHead>发起人 & 节点</TableHead>
                <TableHead>授权边界</TableHead>
                <TableHead>兑换进度</TableHead>
                <TableHead>到期 & 状态</TableHead>
                <TableHead class="text-right">管理员管控</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <TableRow v-if="filteredShares.length === 0">
                <TableCell colspan="6" class="py-12 text-center text-muted-foreground">
                  全网暂无匹配的共享码记录
                </TableCell>
              </TableRow>

              <TableRow v-for="s in filteredShares" :key="s.id">
                <TableCell>
                  <code class="rounded bg-primary/12 px-2 py-0.5 font-mono text-xs font-semibold text-primary">
                    {{ s.code }}
                  </code>
                  <p v-if="s.note" class="mt-1 text-xs text-muted-foreground">{{ s.note }}</p>
                </TableCell>

                <TableCell>
                  <div class="font-medium">@{{ s.ownerUsername }}</div>
                  <div class="text-xs text-muted-foreground">节点: {{ s.nodeName }}</div>
                </TableCell>

                <TableCell>
                  <div class="flex flex-wrap gap-1">
                    <Badge v-if="s.allowHostMetrics" variant="success">监控</Badge>
                    <Badge v-if="s.allowHostPTY" variant="warning">PTY终端</Badge>
                    <Badge v-if="s.subnetPolicy?.mode !== 'none'" variant="default">
                      {{ formatSubnetPolicyLabel(s.subnetPolicy).label }}
                    </Badge>
                  </div>
                </TableCell>

                <TableCell class="text-xs font-mono">
                  {{ s.usedCount }} / {{ s.maxUses === 0 ? '∞' : s.maxUses }}
                </TableCell>

                <TableCell>
                  <div class="space-y-1">
                    <Badge :variant="getShareAuditStatus(s).variant">
                      {{ getShareAuditStatus(s).label }}
                    </Badge>
                    <div class="text-[11px] text-muted-foreground">
                      {{ s.expiresAt ? formatDateTime(s.expiresAt) : '永不过期' }}
                    </div>
                  </div>
                </TableCell>

                <TableCell class="text-right">
                  <Button
                    v-if="!s.revokedAt"
                    variant="outline"
                    size="sm"
                    class="hover:border-destructive hover:text-destructive"
                    :disabled="actionBusyId === s.id"
                    @click="handleForceRevokeShare(s)"
                  >
                    <Ban class="h-3.5 w-3.5" />
                    强制撤销
                  </Button>
                  <span v-else class="text-xs text-muted-foreground">已撤销</span>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
        </Card>
      </TabsContent>

      <!-- Tab 3: All Cross-Account Grants -->
      <TabsContent value="grants">
        <Card class="overflow-hidden">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>跨账号授权关系</TableHead>
                <TableHead>目标节点 & 来源共享码</TableHead>
                <TableHead>授予权限</TableHead>
                <TableHead>会话用量</TableHead>
                <TableHead>建立时间</TableHead>
                <TableHead class="text-right">状态</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <TableRow v-if="filteredGrants.length === 0">
                <TableCell colspan="6" class="py-12 text-center text-muted-foreground">
                  全网暂无跨账号授权关系记录
                </TableCell>
              </TableRow>

              <TableRow v-for="g in filteredGrants" :key="g.id">
                <TableCell>
                  <div class="flex items-center gap-1.5 text-sm font-medium">
                    <span>@{{ g.ownerUsername }}</span>
                    <span class="text-muted-foreground">→</span>
                    <span class="text-primary">@{{ g.granteeUsername }}</span>
                  </div>
                </TableCell>

                <TableCell>
                  <div class="font-medium">{{ g.nodeName }}</div>
                  <code class="font-mono text-[11px] text-muted-foreground">{{ g.code }}</code>
                </TableCell>

                <TableCell>
                  <div class="flex flex-wrap gap-1">
                    <Badge v-if="g.allowHostMetrics" variant="success">监控</Badge>
                    <Badge v-if="g.allowHostPTY" variant="warning">PTY终端</Badge>
                    <Badge v-if="g.subnetPolicy?.mode !== 'none'" variant="default">
                      {{ formatSubnetPolicyLabel(g.subnetPolicy).label }}
                    </Badge>
                  </div>
                </TableCell>

                <TableCell class="text-xs font-mono">
                  {{ g.usedSessions }} / {{ g.maxSessions === 0 ? '∞' : g.maxSessions }}
                </TableCell>

                <TableCell class="text-xs text-muted-foreground">
                  {{ formatDateTime(g.createdAt) }}
                </TableCell>

                <TableCell class="text-right">
                  <Badge
                    :variant="
                      g.revokedAt
                        ? 'destructive'
                        : isExpired(g.expiresAt)
                          ? 'secondary'
                          : 'success'
                    "
                  >
                    {{ g.revokedAt ? '已吊销' : isExpired(g.expiresAt) ? '已过期' : '生效中' }}
                  </Badge>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
        </Card>
      </TabsContent>
    </Tabs>

    <!-- Force Delete Node Modal -->
    <Dialog v-model:open="forceDeleteOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>确认强制清退节点「{{ forceDeleteNodeTarget?.name }}」</DialogTitle>
          <DialogDescription>
            该节点归属于用户 @{{ forceDeleteNodeTarget?.ownerUsername }}。强制删除将立即断开其信令与中继会话，并吊销关联共享授权。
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
            {{ actionBusyId ? '清退中...' : '确认强制移除' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
