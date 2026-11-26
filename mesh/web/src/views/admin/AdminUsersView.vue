<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Fingerprint,
  KeyRound,
  MoreHorizontal,
  Plus,
  RefreshCw,
  Search,
  ShieldCheck,
  ShieldOff,
  SlidersHorizontal,
  Trash2,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import { useAuthStore } from '@/stores/auth'
import type { NodeInfo, ServerSettings, UserInfo, UserRole } from '@/types/api'
import { formatBandwidthKbps, formatDateTime } from '@/lib/utils'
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
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs'
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from '@/components/ui/tooltip'

type UserWithSecurity = UserInfo & {
  passkeyCount?: number
}

const auth = useAuthStore()
const { toast } = useToast()

const bandwidthPresets = [
  { label: '10 Mbps', kbps: 10240 },
  { label: '50 Mbps', kbps: 51200 },
  { label: '100 Mbps', kbps: 102400 },
  { label: '不限速', kbps: 0 },
] as const

const users = ref<UserWithSecurity[]>([])
const nodes = ref<NodeInfo[]>([])
const nodesLoaded = ref(false)
const defaultSettings = ref<ServerSettings | null>(null)

const loading = ref(false)
const errorMsg = ref('')
const activeFilter = ref<string>('all')
const searchQuery = ref('')

// Create Tenant Dialog
const createOpen = ref(false)
const createUsername = ref('')
const createPassword = ref('')
const createRole = ref<string>('user')
const createMaxNodes = ref<number | string>(20)
const createRelayKbps = ref<number | string>(51200)
const creating = ref(false)

// Edit Tenant Quota Sheet
const editOpen = ref(false)
const editTarget = ref<UserWithSecurity | null>(null)
const editRole = ref<string>('user')
const editDisabled = ref(false)
const editMaxNodes = ref<number | string>(20)
const editRelayKbps = ref<number | string>(51200)
const editNewPassword = ref('')
const updating = ref(false)

// Admin 2FA Emergency Reset AlertDialog
const resetTotpOpen = ref(false)
const resetTotpTarget = ref<UserWithSecurity | null>(null)
const resettingTotp = ref(false)

// Delete Tenant AlertDialog
const deleteOpen = ref(false)
const deleteTarget = ref<UserWithSecurity | null>(null)
const deleting = ref(false)

async function loadUsers() {
  loading.value = true
  errorMsg.value = ''
  try {
    const [userList, nodeList, settingsRes] = await Promise.all([
      api.admin.listUsers(),
      api.admin
        .listNodes()
        .then((res) => {
          nodesLoaded.value = true
          return res
        })
        .catch(() => {
          nodesLoaded.value = false
          return [] as NodeInfo[]
        }),
      api.admin.getSettings().catch(() => null),
    ])
    users.value = userList
    nodes.value = nodeList
    defaultSettings.value = settingsRes
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '获取租户配额列表失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadUsers)

function getPasskeyCount(u: UserWithSecurity | null | undefined): number {
  return u?.passkeyCount ?? 0
}

function hasStrongAuth(u: UserWithSecurity | null | undefined): boolean {
  if (!u) return false
  return Boolean(u.totpEnabled) || getPasskeyCount(u) > 0
}

const nodeCountByUser = computed(() => {
  const counts: Record<string, number> = {}
  for (const n of nodes.value) {
    counts[n.ownerUserId] = (counts[n.ownerUserId] ?? 0) + 1
  }
  return counts
})

const tabCounts = computed(() => {
  let admins = 0
  let tenants = 0
  let strongAuth = 0
  let disabled = 0
  for (const u of users.value) {
    if (u.role === 'admin') admins += 1
    else tenants += 1
    if (hasStrongAuth(u)) strongAuth += 1
    if (u.disabled) disabled += 1
  }
  return {
    all: users.value.length,
    admin: admins,
    tenant: tenants,
    strongAuth,
    disabled,
  }
})

const filteredUsers = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return users.value.filter((u) => {
    if (activeFilter.value === 'admin' && u.role !== 'admin') return false
    if (activeFilter.value === 'tenant' && u.role === 'admin') return false
    if (activeFilter.value === 'strong' && !hasStrongAuth(u)) return false
    if (activeFilter.value === 'disabled' && !u.disabled) return false

    if (!q) return true
    const roleText = u.role === 'admin' ? '管理员' : '普通租户'
    const securityTokens = [
      getPasskeyCount(u) > 0 ? 'passkey 通行密钥 强认证' : '',
      u.totpEnabled ? '2fa totp 两步验证 强认证' : '',
      !hasStrongAuth(u) ? '仅密码' : '',
    ]
      .filter(Boolean)
      .join(' ')
    return (
      u.username.toLowerCase().includes(q) ||
      u.id.toLowerCase().includes(q) ||
      roleText.includes(q) ||
      securityTokens.includes(q)
    )
  })
})

const fleetMaxQuota = computed(() => {
  return Math.max(...users.value.map((u) => (u.maxNodes > 0 ? u.maxNodes : 20)), 20)
})

function isSelfAccount(user: UserWithSecurity | null | undefined): boolean {
  if (!user || !auth.user) return false
  return auth.user.id === user.id
}

function getQuotaVisual(u: UserWithSecurity) {
  const hasLive = nodesLoaded.value
  const used = nodeCountByUser.value[u.id] ?? 0

  if (u.maxNodes === 0) {
    return {
      hasLive,
      used,
      percent: hasLive
        ? used > 0
          ? Math.min(100, Math.round((used / fleetMaxQuota.value) * 100))
          : 0
        : 100,
      nearLimit: false,
    }
  }

  if (hasLive) {
    const ratio = used / u.maxNodes
    return {
      hasLive: true,
      used,
      percent: Math.min(100, Math.round(ratio * 100)),
      nearLimit: ratio >= 0.85,
    }
  }

  return {
    hasLive: false,
    used: 0,
    percent: Math.min(100, Math.max(12, Math.round((u.maxNodes / fleetMaxQuota.value) * 100))),
    nearLimit: false,
  }
}

function formatPrimaryRelayRate(kbps: number): string {
  if (!kbps || kbps <= 0) return '不限速'
  if (kbps >= 1024) {
    const mbps = kbps / 1024
    return `${Number.isInteger(mbps) ? mbps : mbps.toFixed(1)} Mbps`
  }
  return `${kbps} Kbps`
}

function openCreateModal() {
  createUsername.value = ''
  createPassword.value = ''
  createRole.value = 'user'
  createMaxNodes.value = defaultSettings.value?.defaultMaxNodes ?? 20
  createRelayKbps.value = defaultSettings.value?.defaultRelayKbpsCap ?? 51200
  createOpen.value = true
}

async function submitCreateUser() {
  if (!createUsername.value.trim() || !createPassword.value) {
    toast({ title: '请完整填写租户账号名与初始登录密码', variant: 'destructive' })
    return
  }
  if (createPassword.value.length < 8) {
    toast({ title: '安全策略要求初始登录密码至少 8 位字符', variant: 'destructive' })
    return
  }
  creating.value = true
  try {
    const role: UserRole = createRole.value === 'admin' ? 'admin' : 'user'
    const created = await api.admin.createUser({
      username: createUsername.value.trim(),
      password: createPassword.value,
      role,
      maxNodes: Math.max(0, Math.floor(Number(createMaxNodes.value) || 0)),
      relayKbpsCap: Math.max(0, Math.floor(Number(createRelayKbps.value) || 0)),
    })
    users.value = [created, ...users.value]
    toast({
      title: '租户账号已创建',
      description: `@${created.username} 配额策略已立即生效`,
      variant: 'success',
    })
    createOpen.value = false
  } catch (err) {
    toast({
      title: '创建租户账号失败',
      description: err instanceof Error ? err.message : '请检查账号名称是否已被占用',
      variant: 'destructive',
    })
  } finally {
    creating.value = false
  }
}

function openEditSheet(user: UserWithSecurity) {
  editTarget.value = user
  editRole.value = user.role === 'admin' ? 'admin' : 'user'
  editDisabled.value = user.disabled
  editMaxNodes.value = user.maxNodes
  editRelayKbps.value = user.relayKbpsCap
  editNewPassword.value = ''
  editOpen.value = true
}

async function submitEditUser() {
  if (!editTarget.value) return
  if (editNewPassword.value.trim() && editNewPassword.value.trim().length < 8) {
    toast({ title: '安全策略要求重置密码至少 8 位字符', variant: 'destructive' })
    return
  }
  const target = editTarget.value
  const selfProtected = isSelfAccount(target)

  updating.value = true
  try {
    const role = selfProtected ? 'admin' : editRole.value === 'admin' ? 'admin' : 'user'
    const payload = {
      disabled: selfProtected ? false : editDisabled.value,
      role,
      maxNodes: Math.max(0, Math.floor(Number(editMaxNodes.value) || 0)),
      relayKbpsCap: Math.max(0, Math.floor(Number(editRelayKbps.value) || 0)),
      ...(editNewPassword.value.trim() ? { newPassword: editNewPassword.value.trim() } : {}),
    }
    const updated = await api.admin.updateUser(target.id, payload)
    users.value = users.value.map((u) => (u.id === updated.id ? updated : u))
    if (editTarget.value?.id === updated.id) {
      editTarget.value = updated
    }
    if (auth.user?.id === updated.id) {
      await auth.refreshProfile()
    }
    toast({
      title: '租户配额与权限已更新',
      description: `@${updated.username} 的节点与中继限速配置已实时生效`,
      variant: 'success',
    })
    editOpen.value = false
  } catch (err) {
    toast({
      title: '保存配额变更失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    updating.value = false
  }
}

function openResetTotpDialog(user: UserWithSecurity | null | undefined) {
  if (!user || !user.totpEnabled) return
  resetTotpTarget.value = user
  resetTotpOpen.value = true
}

async function confirmResetUserTotp() {
  if (!resetTotpTarget.value) return
  const target = resetTotpTarget.value
  resettingTotp.value = true
  try {
    const updated = await api.admin.resetUserTotp(target.id)
    users.value = users.value.map((u) => (u.id === updated.id ? updated : u))
    if (editTarget.value?.id === updated.id) {
      editTarget.value = updated
    }
    if (auth.user?.id === updated.id) {
      await auth.refreshProfile()
    }
    toast({
      title: '两步验证 2FA 已紧急重置',
      description: `@${updated.username} 遗失的 2FA 验证器与恢复码已清除，该租户现可重新登录并重新绑定验证器`,
      variant: 'success',
    })
    resetTotpOpen.value = false
  } catch (err) {
    toast({
      title: '重置两步验证失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    resettingTotp.value = false
  }
}

function openDeleteDialog(user: UserWithSecurity) {
  if (isSelfAccount(user)) return
  deleteTarget.value = user
  deleteOpen.value = true
}

async function confirmDeleteUser() {
  if (!deleteTarget.value || isSelfAccount(deleteTarget.value)) return
  const target = deleteTarget.value
  deleting.value = true
  try {
    await api.admin.deleteUser(target.id)
    users.value = users.value.filter((u) => u.id !== target.id)
    toast({
      title: '租户账号已永久移除',
      description: `@${target.username} 及其关联设备与共享票据已同步清理`,
      variant: 'success',
    })
    deleteOpen.value = false
  } catch (err) {
    toast({
      title: '删除租户失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    deleting.value = false
  }
}
</script>

<template>
  <div class="space-y-6">
    <!-- Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="space-y-1">
        <h1 class="text-2xl font-semibold tracking-tight text-foreground">
          租户与带宽配额
        </h1>
        <p class="text-sm text-muted-foreground">
          按租户治理注册节点容量上限、密文中继令牌桶限速、Passkey / 2FA 安全水位与应急解锁。
        </p>
      </div>

      <Button size="sm" @click="openCreateModal">
        <Plus class="size-4" />
        创建租户账号
      </Button>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Governance Table Card -->
    <Card class="gap-0 overflow-hidden py-0">
      <Tabs v-model="activeFilter" class="gap-0">
        <!-- Toolbar -->
        <div
          class="flex flex-col gap-3 border-b px-6 py-4 lg:flex-row lg:items-center lg:justify-between"
        >
          <div class="overflow-x-auto">
            <TabsList class="h-9">
              <TabsTrigger value="all" class="gap-1.5 text-xs">
                全部租户
                <span class="font-mono text-[11px] text-muted-foreground tabular-nums">
                  {{ tabCounts.all }}
                </span>
              </TabsTrigger>
              <TabsTrigger value="admin" class="gap-1.5 text-xs">
                管理员
                <span class="font-mono text-[11px] text-muted-foreground tabular-nums">
                  {{ tabCounts.admin }}
                </span>
              </TabsTrigger>
              <TabsTrigger value="tenant" class="gap-1.5 text-xs">
                普通租户
                <span class="font-mono text-[11px] text-muted-foreground tabular-nums">
                  {{ tabCounts.tenant }}
                </span>
              </TabsTrigger>
              <TabsTrigger value="strong" class="gap-1.5 text-xs">
                强认证
                <span class="font-mono text-[11px] text-emerald-600 dark:text-emerald-400 tabular-nums">
                  {{ tabCounts.strongAuth }}
                </span>
              </TabsTrigger>
              <TabsTrigger value="disabled" class="gap-1.5 text-xs">
                已禁用
                <span class="font-mono text-[11px] text-muted-foreground tabular-nums">
                  {{ tabCounts.disabled }}
                </span>
              </TabsTrigger>
            </TabsList>
          </div>

          <div class="flex items-center gap-2">
            <div class="relative w-full lg:w-64">
              <Search
                class="pointer-events-none absolute left-2.5 top-1/2 size-3.5 -translate-y-1/2 text-muted-foreground"
              />
              <Input
                v-model="searchQuery"
                placeholder="搜索账号、角色或 Passkey/2FA..."
                class="h-8 pl-8 text-sm"
              />
            </div>

            <Tooltip>
              <TooltipTrigger as-child>
                <Button
                  variant="outline"
                  size="icon-sm"
                  :disabled="loading"
                  @click="loadUsers"
                >
                  <RefreshCw class="size-3.5" :class="loading ? 'animate-spin' : ''" />
                  <span class="sr-only">刷新租户列表</span>
                </Button>
              </TooltipTrigger>
              <TooltipContent>刷新租户列表</TooltipContent>
            </Tooltip>
          </div>
        </div>

        <!-- 6-Column Data Table -->
        <ScrollArea class="w-full">
          <Table class="tabular-nums">
            <TableHeader>
              <TableRow class="hover:bg-transparent">
                <TableHead class="pl-6 text-xs text-muted-foreground">租户账号</TableHead>
                <TableHead class="text-xs text-muted-foreground">安全水位</TableHead>
                <TableHead class="text-xs text-muted-foreground">节点配额</TableHead>
                <TableHead class="text-xs text-muted-foreground">中继带宽上限</TableHead>
                <TableHead class="text-xs text-muted-foreground">状态</TableHead>
                <TableHead class="pr-6 text-right text-xs text-muted-foreground">操作</TableHead>
              </TableRow>
            </TableHeader>

            <TableBody>
              <template v-if="loading && users.length === 0">
                <TableRow v-for="idx in 4" :key="idx">
                  <TableCell class="pl-6 py-4">
                    <Skeleton class="h-4 w-32" />
                  </TableCell>
                  <TableCell class="py-4">
                    <Skeleton class="h-4 w-24" />
                  </TableCell>
                  <TableCell class="py-4">
                    <Skeleton class="h-3 w-36" />
                  </TableCell>
                  <TableCell class="py-4">
                    <Skeleton class="h-4 w-20" />
                  </TableCell>
                  <TableCell class="py-4">
                    <Skeleton class="h-4 w-14" />
                  </TableCell>
                  <TableCell class="pr-6 py-4 text-right">
                    <Skeleton class="ml-auto size-7 rounded-md" />
                  </TableCell>
                </TableRow>
              </template>

              <TableRow v-else-if="filteredUsers.length === 0">
                <TableCell
                  colspan="6"
                  class="h-32 text-center text-sm text-muted-foreground"
                >
                  暂无符合筛选条件的租户账号
                </TableCell>
              </TableRow>

              <TableRow
                v-else
                v-for="u in filteredUsers"
                :key="u.id"
                class="h-14"
                :class="u.disabled ? 'opacity-60' : ''"
              >
                <!-- 1. Tenant Account -->
                <TableCell class="pl-6">
                  <div class="flex items-center gap-2">
                    <Button
                      type="button"
                      variant="link"
                      class="h-auto p-0 font-medium text-foreground"
                      @click="openEditSheet(u)"
                    >
                      {{ u.username }}
                    </Button>
                    <Badge variant="secondary" class="text-[11px] font-normal">
                      {{ u.role === 'admin' ? '管理员' : '普通租户' }}
                    </Badge>
                    <Badge
                      v-if="isSelfAccount(u)"
                      variant="outline"
                      class="text-[11px] font-normal text-muted-foreground"
                    >
                      当前账号
                    </Badge>
                  </div>
                  <div class="mt-0.5 text-xs text-muted-foreground">
                    创建于 {{ formatDateTime(u.createdAt) }}
                  </div>
                </TableCell>

                <!-- 2. Security Posture (安全水位) -->
                <TableCell>
                  <div class="flex flex-wrap items-center gap-1.5">
                    <Badge
                      v-if="getPasskeyCount(u) > 0"
                      variant="outline"
                      class="border-emerald-500/35 bg-emerald-500/10 font-mono text-[11px] font-medium text-emerald-700 dark:text-emerald-400 tabular-nums"
                    >
                      <Fingerprint class="size-3" />
                      Passkey ×{{ getPasskeyCount(u) }}
                    </Badge>

                    <Badge
                      v-if="u.totpEnabled"
                      variant="secondary"
                      class="border-emerald-500/25 bg-emerald-500/10 text-[11px] font-medium text-emerald-700 dark:text-emerald-300"
                    >
                      <ShieldCheck class="size-3" />
                      2FA 已开
                    </Badge>

                    <span
                      v-if="!hasStrongAuth(u)"
                      class="inline-flex items-center gap-1 text-xs text-muted-foreground"
                    >
                      <KeyRound class="size-3 opacity-60" />
                      仅密码
                    </span>
                  </div>
                </TableCell>

                <!-- 3. Node Quota -->
                <TableCell>
                  <div class="flex items-center gap-2.5">
                    <Progress :model-value="getQuotaVisual(u).percent" class="h-1.5 w-20" />
                    <span class="font-mono text-xs text-muted-foreground">
                      <template v-if="getQuotaVisual(u).hasLive">
                        <span class="font-medium text-foreground">
                          {{ getQuotaVisual(u).used }}
                        </span>
                        <span>
                          / {{ u.maxNodes === 0 ? '不限' : `${u.maxNodes} 台` }}
                        </span>
                      </template>
                      <template v-else>
                        <span class="font-medium text-foreground">
                          {{ u.maxNodes === 0 ? '不限节点' : `${u.maxNodes} 台` }}
                        </span>
                      </template>
                    </span>
                  </div>
                </TableCell>

                <!-- 4. Relay Bandwidth Cap -->
                <TableCell>
                  <div class="font-mono text-sm font-medium text-foreground tabular-nums">
                    {{ formatPrimaryRelayRate(u.relayKbpsCap) }}
                  </div>
                  <div class="font-mono text-xs text-muted-foreground tabular-nums">
                    {{
                      u.relayKbpsCap > 0
                        ? `${u.relayKbpsCap.toLocaleString()} Kbps`
                        : '仅限密文中继通道'
                    }}
                  </div>
                </TableCell>

                <!-- 5. Status -->
                <TableCell>
                  <div class="inline-flex items-center gap-2 text-sm">
                    <span
                      class="size-2 rounded-full"
                      :class="
                        u.disabled
                          ? 'bg-muted-foreground/35'
                          : getQuotaVisual(u).nearLimit
                            ? 'bg-amber-500'
                            : 'bg-emerald-500'
                      "
                    />
                    <span :class="u.disabled ? 'text-muted-foreground' : 'text-foreground'">
                      {{ u.disabled ? '已禁用' : '正常' }}
                    </span>
                  </div>
                </TableCell>

                <!-- 6. Single DropdownMenu Action -->
                <TableCell class="pr-6 text-right">
                  <DropdownMenu :modal="false">
                    <DropdownMenuTrigger as-child>
                      <Button variant="ghost" size="icon-sm">
                        <MoreHorizontal class="size-4" />
                        <span class="sr-only">租户操作菜单</span>
                      </Button>
                    </DropdownMenuTrigger>
                    <DropdownMenuContent align="end" class="w-48">
                      <DropdownMenuItem @select="openEditSheet(u)">
                        <SlidersHorizontal class="size-4" />
                        调整配额与权限
                      </DropdownMenuItem>
                      <DropdownMenuItem
                        :disabled="!u.totpEnabled"
                        @select="openResetTotpDialog(u)"
                      >
                        <ShieldOff class="size-4" />
                        重置两步验证 2FA
                      </DropdownMenuItem>
                      <DropdownMenuSeparator />
                      <DropdownMenuItem
                        variant="destructive"
                        :disabled="isSelfAccount(u)"
                        @select="openDeleteDialog(u)"
                      >
                        <Trash2 class="size-4" />
                        {{ isSelfAccount(u) ? '删除租户 (受保护)' : '删除租户' }}
                      </DropdownMenuItem>
                    </DropdownMenuContent>
                  </DropdownMenu>
                </TableCell>
              </TableRow>
            </TableBody>
          </Table>
          <ScrollBar orientation="horizontal" />
        </ScrollArea>

        <!-- Footer -->
        <div
          class="flex flex-wrap items-center justify-between gap-2 border-t px-6 py-3 text-xs text-muted-foreground tabular-nums"
        >
          <span>
            显示 {{ filteredUsers.length }} / {{ users.length }} 个租户账号 · 已启用强认证 {{ tabCounts.strongAuth }} 户
          </span>
          <span class="font-mono">Token-Bucket 实时整形</span>
        </div>
      </Tabs>
    </Card>

    <!-- Create Tenant Dialog -->
    <Dialog v-model:open="createOpen">
      <DialogContent class="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>创建租户账号</DialogTitle>
          <DialogDescription>
            开通新的租户或平台管理员账号，并配置初始设备接入上限与密文中继带宽配额。
          </DialogDescription>
        </DialogHeader>

        <form @submit.prevent="submitCreateUser" class="space-y-4">
          <div class="grid gap-4 sm:grid-cols-2">
            <div class="space-y-2">
              <Label for="create-tenant-username">登录账号名称</Label>
              <Input
                id="create-tenant-username"
                v-model="createUsername"
                placeholder="例如: ai-lab 或 devops"
                autocomplete="off"
              />
            </div>

            <div class="space-y-2">
              <Label for="create-tenant-password">初始登录密码</Label>
              <Input
                id="create-tenant-password"
                v-model="createPassword"
                type="password"
                autocomplete="new-password"
                placeholder="设置至少 8 位登录密码"
              />
            </div>
          </div>

          <div class="grid gap-4 sm:grid-cols-2">
            <div class="space-y-2">
              <Label for="create-role-select">账号权限角色</Label>
              <Select v-model="createRole">
                <SelectTrigger id="create-role-select" class="w-full">
                  <SelectValue placeholder="选择权限角色" />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="user">普通租户</SelectItem>
                  <SelectItem value="admin">平台管理员</SelectItem>
                </SelectContent>
              </Select>
            </div>

            <div class="space-y-2">
              <Label for="create-max-nodes">节点配额上限 (台)</Label>
              <Input
                id="create-max-nodes"
                v-model="createMaxNodes"
                type="number"
                min="0"
                class="font-mono tabular-nums"
              />
              <p class="text-xs text-muted-foreground">
                填 0 表示不限制注册节点数量
              </p>
            </div>
          </div>

          <Separator />

          <div class="space-y-2.5">
            <div class="flex items-center justify-between gap-2">
              <Label for="create-relay-kbps">中继带宽上限 (Kbps)</Label>
              <Badge variant="outline" class="font-mono text-xs tabular-nums">
                {{ formatBandwidthKbps(Number(createRelayKbps) || 0) }}
              </Badge>
            </div>

            <Input
              id="create-relay-kbps"
              v-model="createRelayKbps"
              type="number"
              min="0"
              class="font-mono tabular-nums"
            />

            <div class="flex flex-wrap items-center gap-1.5 pt-0.5">
              <span class="mr-1 text-xs text-muted-foreground">快捷预设：</span>
              <Button
                v-for="preset in bandwidthPresets"
                :key="preset.kbps"
                type="button"
                size="xs"
                :variant="Number(createRelayKbps) === preset.kbps ? 'secondary' : 'outline'"
                class="font-mono tabular-nums"
                @click="createRelayKbps = preset.kbps"
              >
                {{ preset.label }}
              </Button>
            </div>
          </div>

          <DialogFooter class="pt-2">
            <Button type="button" variant="outline" @click="createOpen = false">
              取消
            </Button>
            <Button type="submit" :disabled="creating">
              {{ creating ? '创建中...' : '确认创建账号' }}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Edit Tenant Quota Right Sheet -->
    <Sheet v-model:open="editOpen">
      <SheetContent side="right" class="flex w-full flex-col gap-0 p-0 sm:max-w-md">
        <SheetHeader class="border-b px-6 py-4">
          <SheetTitle class="tabular-nums">
            调整配额与权限 · @{{ editTarget?.username }}
          </SheetTitle>
          <SheetDescription>
            配置角色权限、注册设备容量上限、密文中继令牌桶限速、安全应急救援或重置密码。
          </SheetDescription>
        </SheetHeader>

        <ScrollArea class="flex-1">
          <form
            id="edit-user-quota-form"
            @submit.prevent="submitEditUser"
            class="space-y-5 px-6 py-5"
          >
            <!-- Security Posture & Emergency 2FA Rescue Card -->
            <div class="space-y-3 rounded-lg border bg-muted/25 p-3.5">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <span class="text-xs font-medium text-foreground">当前账号安全水位</span>
                <div class="flex flex-wrap items-center gap-1.5">
                  <Badge
                    v-if="getPasskeyCount(editTarget) > 0"
                    variant="outline"
                    class="border-emerald-500/35 bg-emerald-500/10 font-mono text-[11px] font-medium text-emerald-700 dark:text-emerald-400 tabular-nums"
                  >
                    <Fingerprint class="size-3" />
                    Passkey ×{{ getPasskeyCount(editTarget) }}
                  </Badge>
                  <Badge
                    v-if="editTarget?.totpEnabled"
                    variant="secondary"
                    class="border-emerald-500/25 bg-emerald-500/10 text-[11px] font-medium text-emerald-700 dark:text-emerald-300"
                  >
                    <ShieldCheck class="size-3" />
                    2FA 已开
                  </Badge>
                  <span
                    v-if="!hasStrongAuth(editTarget)"
                    class="inline-flex items-center gap-1 text-xs text-muted-foreground"
                  >
                    <KeyRound class="size-3 opacity-60" />
                    仅密码
                  </span>
                </div>
              </div>

              <div
                v-if="editTarget?.totpEnabled"
                class="flex flex-col gap-2.5 rounded-md border border-amber-500/30 bg-amber-500/8 p-3 sm:flex-row sm:items-center sm:justify-between"
              >
                <div class="space-y-0.5">
                  <div class="text-xs font-medium text-foreground">
                    应急解锁两步验证 (2FA)
                  </div>
                  <p class="text-[11px] leading-relaxed text-muted-foreground">
                    若租户遗失手机或验证器导致无法登录，可清除其旧 TOTP 密钥供其重新绑定。
                  </p>
                </div>
                <Button
                  type="button"
                  variant="outline"
                  size="xs"
                  class="shrink-0 border-amber-500/40 text-amber-700 hover:bg-amber-500/15 dark:text-amber-300"
                  :disabled="resettingTotp"
                  @click="openResetTotpDialog(editTarget)"
                >
                  <ShieldOff class="size-3" />
                  重置两步验证 2FA
                </Button>
              </div>
            </div>

            <div class="space-y-2">
              <Label for="edit-role-select">账号权限角色</Label>
              <Select v-model="editRole" :disabled="isSelfAccount(editTarget)">
                <SelectTrigger id="edit-role-select" class="w-full">
                  <SelectValue placeholder="选择权限角色" />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="user">普通租户</SelectItem>
                  <SelectItem value="admin">平台管理员</SelectItem>
                </SelectContent>
              </Select>
              <p v-if="isSelfAccount(editTarget)" class="text-xs text-muted-foreground">
                当前登录管理员受自我保护策略限制，不可降权自身账号。
              </p>
            </div>

            <div class="space-y-2">
              <Label for="edit-max-nodes">节点配额上限 (台)</Label>
              <Input
                id="edit-max-nodes"
                v-model="editMaxNodes"
                type="number"
                min="0"
                class="font-mono tabular-nums"
              />
              <p class="text-xs text-muted-foreground">
                设为 0 表示不限制该租户注册接入的受管设备数量。
              </p>
            </div>

            <Separator />

            <div class="space-y-2.5">
              <div class="flex items-center justify-between gap-2">
                <Label for="edit-relay-kbps">中继令牌桶限速 (Kbps)</Label>
                <Badge variant="outline" class="font-mono text-xs tabular-nums">
                  {{ formatBandwidthKbps(Number(editRelayKbps) || 0) }}
                </Badge>
              </div>

              <Input
                id="edit-relay-kbps"
                v-model="editRelayKbps"
                type="number"
                min="0"
                class="font-mono tabular-nums"
              />

              <div class="flex flex-wrap items-center gap-1.5 pt-0.5">
                <span class="mr-1 text-xs text-muted-foreground">快捷预设：</span>
                <Button
                  v-for="preset in bandwidthPresets"
                  :key="preset.kbps"
                  type="button"
                  size="xs"
                  :variant="Number(editRelayKbps) === preset.kbps ? 'secondary' : 'outline'"
                  class="font-mono tabular-nums"
                  @click="editRelayKbps = preset.kbps"
                >
                  {{ preset.label }}
                </Button>
              </div>
              <p class="text-xs text-muted-foreground">
                仅对走云端密文中继的会话生效，P2P 直连流量不受此限速影响。
              </p>
            </div>

            <Separator />

            <div class="flex items-center justify-between gap-4">
              <div class="space-y-1">
                <Label for="edit-disable-switch" class="text-sm font-medium">
                  冻结并禁用此租户账号
                </Label>
                <p class="text-xs text-muted-foreground">
                  {{
                    isSelfAccount(editTarget)
                      ? '当前登录管理员受保护，不可停用自身账号'
                      : '禁用后立即阻断控制台登录、信令接入与密文中继通道'
                  }}
                </p>
              </div>
              <Switch
                id="edit-disable-switch"
                v-model="editDisabled"
                :disabled="isSelfAccount(editTarget)"
              />
            </div>

            <Separator />

            <div class="space-y-2">
              <Label for="edit-reset-password">重置登录密码 (选填)</Label>
              <Input
                id="edit-reset-password"
                v-model="editNewPassword"
                type="password"
                autocomplete="new-password"
                placeholder="留空保持原密码不变；填写则立即重置 (至少 8 位)"
              />
            </div>
          </form>
        </ScrollArea>

        <SheetFooter class="border-t px-6 py-4 sm:flex-row sm:justify-end gap-2">
          <Button type="button" variant="outline" @click="editOpen = false">
            取消
          </Button>
          <Button type="submit" form="edit-user-quota-form" :disabled="updating">
            {{ updating ? '保存中...' : '保存配额变更' }}
          </Button>
        </SheetFooter>
      </SheetContent>
    </Sheet>

    <!-- Admin 2FA Emergency Reset Confirmation AlertDialog -->
    <AlertDialog v-model:open="resetTotpOpen">
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>
            确认重置租户 @{{ resetTotpTarget?.username }} 的两步验证 2FA？
          </AlertDialogTitle>
          <AlertDialogDescription>
            此应急救援操作将立即清除该账号绑定的 TOTP 动态口令密钥与全部一次性恢复码（已绑定的 Passkey 通行密钥保留不变），以便遗失手机或验证器的租户重新登录并重新设置两步验证。系统将同步记录安全审计事件。
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel :disabled="resettingTotp">取消</AlertDialogCancel>
          <AlertDialogAction
            class="bg-destructive text-white hover:bg-destructive/90"
            :disabled="resettingTotp"
            @click.prevent="confirmResetUserTotp"
          >
            {{ resettingTotp ? '正在重置...' : '确认清除 2FA 绑定' }}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>

    <!-- Delete Tenant AlertDialog -->
    <AlertDialog v-model:open="deleteOpen">
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>
            确认永久删除租户 @{{ deleteTarget?.username }}？
          </AlertDialogTitle>
          <AlertDialogDescription>
            删除该账号将同步注销其名下所有注册节点、通行密钥、签发的跨号共享码及关联授权票据。此操作不可撤销。
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel :disabled="deleting">取消</AlertDialogCancel>
          <AlertDialogAction
            class="bg-destructive text-white hover:bg-destructive/90"
            :disabled="deleting"
            @click.prevent="confirmDeleteUser"
          >
            {{ deleting ? '正在清理...' : '确认永久删除' }}
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  </div>
</template>
