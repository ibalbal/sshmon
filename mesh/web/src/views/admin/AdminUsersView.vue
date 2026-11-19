<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import {
  Plus,
  RefreshCw,
  Search,
  ShieldCheck,
  SlidersHorizontal,
  Trash2,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import { useAuthStore } from '@/stores/auth'
import type { NodeInfo, ServerSettings, UserInfo, UserRole } from '@/types/api'
import { formatBandwidthKbps, formatDateTime } from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import { NativeSelect } from '@/components/ui/select'
import { Alert, AlertDescription } from '@/components/ui/alert'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'

const auth = useAuthStore()
const { toast } = useToast()

type FilterTab = 'all' | 'admin' | 'tenant' | 'disabled'

const bandwidthPresets = [
  { label: '10 Mbps', kbps: 10240 },
  { label: '50 Mbps', kbps: 51200 },
  { label: '100 Mbps', kbps: 102400 },
  { label: '不限速', kbps: 0 },
] as const

const users = ref<UserInfo[]>([])
const nodes = ref<NodeInfo[]>([])
const nodesLoaded = ref(false)
const defaultSettings = ref<ServerSettings | null>(null)

const loading = ref(false)
const errorMsg = ref('')
const activeFilter = ref<FilterTab>('all')
const searchQuery = ref('')

// Create Tenant Modal
const createOpen = ref(false)
const createUsername = ref('')
const createPassword = ref('')
const createRole = ref<UserRole>('user')
const createMaxNodes = ref(20)
const createRelayKbps = ref(51200)
const creating = ref(false)

// Edit Tenant Modal
const editOpen = ref(false)
const editTarget = ref<UserInfo | null>(null)
const editRole = ref<UserRole>('user')
const editDisabled = ref(false)
const editMaxNodes = ref(20)
const editRelayKbps = ref(51200)
const editNewPassword = ref('')
const updating = ref(false)

// Delete Tenant Modal
const deleteOpen = ref(false)
const deleteTarget = ref<UserInfo | null>(null)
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
  let disabled = 0
  for (const u of users.value) {
    if (u.role === 'admin') admins += 1
    else tenants += 1
    if (u.disabled) disabled += 1
  }
  return {
    all: users.value.length,
    admin: admins,
    tenant: tenants,
    disabled,
  }
})

const filterTabs = computed(() => [
  { key: 'all' as FilterTab, label: '全部租户', count: tabCounts.value.all },
  { key: 'admin' as FilterTab, label: '平台管理员', count: tabCounts.value.admin },
  { key: 'tenant' as FilterTab, label: '普通租户', count: tabCounts.value.tenant },
  { key: 'disabled' as FilterTab, label: '已禁用', count: tabCounts.value.disabled },
])

const filteredUsers = computed(() => {
  const q = searchQuery.value.trim().toLowerCase()
  return users.value.filter((u) => {
    if (activeFilter.value === 'admin' && u.role !== 'admin') return false
    if (activeFilter.value === 'tenant' && u.role === 'admin') return false
    if (activeFilter.value === 'disabled' && !u.disabled) return false

    if (!q) return true
    const roleText = u.role === 'admin' ? '管理员' : '普通租户'
    return (
      u.username.toLowerCase().includes(q) ||
      u.id.toLowerCase().includes(q) ||
      roleText.includes(q)
    )
  })
})

const fleetMaxQuota = computed(() => {
  return Math.max(...users.value.map((u) => (u.maxNodes > 0 ? u.maxNodes : 20)), 20)
})

function isSelfAccount(user: UserInfo | null | undefined): boolean {
  if (!user || !auth.user) return false
  return auth.user.id === user.id
}

function getQuotaVisual(u: UserInfo) {
  const hasLive = nodesLoaded.value && nodes.value.length > 0
  const used = nodeCountByUser.value[u.id] ?? 0

  if (u.maxNodes === 0) {
    return {
      hasLive,
      used,
      percent: hasLive ? Math.min(100, Math.round((used / fleetMaxQuota.value) * 100)) : 100,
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

function onCreateRoleChange(val: string) {
  createRole.value = val === 'admin' ? 'admin' : 'user'
}

function onEditRoleChange(val: string) {
  editRole.value = val === 'admin' ? 'admin' : 'user'
}

async function submitCreateUser() {
  if (!createUsername.value.trim() || !createPassword.value) {
    toast({ title: '请完整填写租户账号名与初始登录密码', variant: 'destructive' })
    return
  }
  creating.value = true
  try {
    const created = await api.admin.createUser({
      username: createUsername.value.trim(),
      password: createPassword.value,
      role: createRole.value,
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

function openEditModal(user: UserInfo) {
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
  const target = editTarget.value
  const selfProtected = isSelfAccount(target)

  updating.value = true
  try {
    const payload = {
      disabled: selfProtected ? false : editDisabled.value,
      role: selfProtected ? 'admin' : editRole.value,
      maxNodes: Math.max(0, Math.floor(Number(editMaxNodes.value) || 0)),
      relayKbpsCap: Math.max(0, Math.floor(Number(editRelayKbps.value) || 0)),
      ...(editNewPassword.value.trim() ? { newPassword: editNewPassword.value.trim() } : {}),
    }
    const updated = await api.admin.updateUser(target.id, payload)
    users.value = users.value.map((u) => (u.id === updated.id ? updated : u))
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

function openDeleteModal(user: UserInfo) {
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
  <div class="space-y-4">
    <!-- Editorial Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
      <div>
        <h1 class="text-[21px] font-bold tracking-[-0.025em] text-slate-900 dark:text-slate-50">
          租户与带宽配额
        </h1>
        <p class="mt-0.5 text-[12.5px] text-slate-500 dark:text-slate-400">
          按租户精细分配注册节点容量上限、加密中继令牌桶速率与账号启停权限，变更即时热更新生效。
        </p>
      </div>

      <div class="flex items-center gap-2">
        <button
          type="button"
          :disabled="loading"
          @click="loadUsers"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#141820] px-3 text-[12.5px] font-medium text-slate-700 dark:text-slate-200 transition-colors hover:bg-slate-50 dark:hover:bg-[#1A202C] disabled:opacity-50 whitespace-nowrap"
          title="刷新租户列表"
        >
          <RefreshCw class="h-3.5 w-3.5" :class="loading ? 'animate-spin' : ''" />
          <span>刷新</span>
        </button>

        <button
          type="button"
          @click="openCreateModal"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900 dark:border-slate-100 bg-slate-900 dark:bg-slate-100 px-3.5 text-[12.5px] font-semibold text-white dark:text-[#090B0E] shadow-[0_1px_2px_rgba(15,23,42,0.14)] dark:shadow-none transition-colors hover:bg-slate-800 dark:hover:bg-white whitespace-nowrap"
        >
          <Plus class="h-3.5 w-3.5" />
          <span>创建租户账号</span>
        </button>
      </div>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Governance Table Card -->
    <section
      class="overflow-hidden rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
    >
      <!-- Integrated Concentric Filter Tabs & Search Toolbar -->
      <div
        class="flex flex-col gap-2.5 border-b border-[#EEF1F5] dark:border-white/[0.06] px-4 py-2.5 sm:flex-row sm:items-center sm:justify-between"
      >
        <div
          class="inline-flex flex-wrap items-center gap-0.5 rounded-[8px] bg-slate-100 dark:bg-[#0B0E13] border border-transparent dark:border-white/[0.06] p-[3px] tabular-nums"
        >
          <button
            v-for="tab in filterTabs"
            :key="tab.key"
            type="button"
            @click="activeFilter = tab.key"
            class="inline-flex items-center gap-1.5 rounded-[5px] px-2.5 py-[4.5px] text-[12px] transition-all whitespace-nowrap"
            :class="
              activeFilter === tab.key
                ? 'bg-white dark:bg-[#1E2430] font-semibold text-slate-900 dark:text-slate-50 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:shadow-none'
                : 'font-medium text-slate-600 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-200'
            "
          >
            <span>{{ tab.label }}</span>
            <span
              class="font-mono text-[10.5px]"
              :class="
                activeFilter === tab.key
                  ? 'text-slate-600 dark:text-slate-300'
                  : 'text-slate-400 dark:text-slate-500'
              "
            >
              {{ tab.count }}
            </span>
          </button>
        </div>

        <div class="relative w-full sm:w-64">
          <Search
            class="pointer-events-none absolute left-2.5 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-slate-400 dark:text-slate-500"
          />
          <input
            v-model="searchQuery"
            type="text"
            placeholder="搜索租户账号或角色..."
            class="h-8 w-full rounded-[7px] border border-slate-900/[0.09] dark:border-white/[0.09] bg-slate-50/80 dark:bg-[#0B0E13] pl-8 pr-3 text-[12.5px] text-slate-900 dark:text-slate-100 placeholder:text-slate-400 dark:placeholder:text-slate-500 focus:border-emerald-500 focus:bg-white dark:focus:bg-[#0E1219] focus:outline-none"
          />
        </div>
      </div>

      <!-- Crisp Governance Table -->
      <div class="overflow-x-auto">
        <table class="w-full border-collapse tabular-nums">
          <thead>
            <tr class="h-9 border-b border-[#EEF1F5] dark:border-white/[0.06] bg-[#FAFBFD] dark:bg-white/[0.02]">
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                租户账号与角色
              </th>
              <th class="px-4 text-left text-[11px] font-semibold tracking-[0.02em] text-slate-500 dark:text-slate-400 whitespace-nowrap">
                节点配额上限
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
            <tr v-if="filteredUsers.length === 0">
              <td
                colspan="5"
                class="px-4 py-12 text-center text-[13px] text-slate-500 dark:text-slate-400"
              >
                {{ loading ? '正在加载租户与配额记录...' : '暂无符合筛选条件的租户账号' }}
              </td>
            </tr>

            <tr
              v-for="u in filteredUsers"
              :key="u.id"
              class="h-[58px] border-b border-[#EEF1F5] dark:border-white/[0.06] last:border-b-0 transition-colors hover:bg-slate-50/70 dark:hover:bg-white/[0.015]"
              :class="u.disabled ? 'opacity-65' : ''"
            >
              <!-- Tenant Account & Role -->
              <td class="px-4 py-2.5 align-middle">
                <div class="flex flex-wrap items-center gap-2">
                  <strong class="text-[13.5px] font-semibold text-slate-900 dark:text-slate-100">
                    {{ u.username }}
                  </strong>

                  <span
                    v-if="u.role === 'admin'"
                    class="rounded-[5px] bg-slate-900 dark:bg-emerald-500/18 dark:border dark:border-emerald-400/30 px-1.5 py-0.5 text-[10.5px] font-semibold text-white dark:text-emerald-300 whitespace-nowrap"
                  >
                    管理员
                  </span>
                  <span
                    v-else
                    class="rounded-[5px] bg-slate-100 dark:bg-white/[0.07] px-1.5 py-0.5 text-[10.5px] font-medium text-slate-600 dark:text-slate-300 whitespace-nowrap"
                  >
                    普通租户
                  </span>

                  <span
                    v-if="isSelfAccount(u)"
                    class="inline-flex items-center gap-1 rounded-[5px] border border-emerald-500/25 bg-emerald-50 dark:bg-emerald-500/10 px-1.5 py-0.5 text-[10px] font-semibold text-emerald-700 dark:text-emerald-400 whitespace-nowrap"
                  >
                    当前登录
                  </span>
                </div>
                <div class="mt-0.5 text-[11.5px] text-slate-500 dark:text-slate-400">
                  创建于 {{ formatDateTime(u.createdAt) }}
                </div>
              </td>

              <!-- Node Quota Cap + Visual Bar -->
              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="flex items-center gap-2.5">
                  <span
                    class="inline-block h-1.5 w-24 shrink-0 overflow-hidden rounded-full bg-slate-100 dark:bg-white/[0.08]"
                  >
                    <span
                      class="block h-full rounded-full transition-all"
                      :class="
                        getQuotaVisual(u).nearLimit
                          ? 'bg-amber-500 dark:bg-amber-400'
                          : 'bg-slate-900 dark:bg-emerald-400'
                      "
                      :style="{ width: `${getQuotaVisual(u).percent}%` }"
                    />
                  </span>

                  <span class="font-mono text-[12.5px] text-slate-800 dark:text-slate-200">
                    <template v-if="getQuotaVisual(u).hasLive">
                      <strong
                        :class="
                          getQuotaVisual(u).nearLimit
                            ? 'text-amber-600 dark:text-amber-400'
                            : 'text-slate-900 dark:text-slate-50'
                        "
                      >
                        {{ getQuotaVisual(u).used }}
                      </strong>
                      <span class="text-slate-400 dark:text-slate-500">
                        / {{ u.maxNodes === 0 ? '不限' : `${u.maxNodes} 台` }}
                      </span>
                    </template>
                    <template v-else>
                      <strong class="text-slate-900 dark:text-slate-50">
                        {{ u.maxNodes === 0 ? '不限节点' : `${u.maxNodes} 台` }}
                      </strong>
                    </template>
                  </span>
                </div>
              </td>

              <!-- Token-Bucket Relay Bandwidth Cap -->
              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <div class="font-mono text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                  {{ formatPrimaryRelayRate(u.relayKbpsCap) }}
                </div>
                <div class="font-mono text-[11px] text-slate-400 dark:text-slate-500">
                  {{ u.relayKbpsCap > 0 ? `${u.relayKbpsCap.toLocaleString()} Kbps` : '仅限密文中继通道' }}
                </div>
              </td>

              <!-- Account Status -->
              <td class="px-4 py-2.5 align-middle whitespace-nowrap">
                <span
                  v-if="!u.disabled"
                  class="text-[12.5px] font-semibold text-emerald-600 dark:text-emerald-400"
                >
                  ● 正常
                </span>
                <span v-else class="text-[12.5px] font-medium text-slate-400 dark:text-slate-500">
                  ○ 已禁用
                </span>
              </td>

              <!-- Governance Actions -->
              <td class="px-4 py-2.5 text-right align-middle whitespace-nowrap">
                <div class="inline-flex items-center justify-end gap-1.5">
                  <button
                    type="button"
                    @click="openEditModal(u)"
                    class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#181E29] px-2.5 text-[12px] font-medium text-slate-900 dark:text-slate-100 transition-colors hover:bg-slate-50 dark:hover:bg-[#202736] whitespace-nowrap"
                  >
                    <SlidersHorizontal class="h-3 w-3 text-slate-500 dark:text-slate-400" />
                    <span>调整配额</span>
                  </button>

                  <button
                    v-if="!isSelfAccount(u)"
                    type="button"
                    @click="openDeleteModal(u)"
                    class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-slate-900/[0.1] dark:border-white/[0.1] bg-white dark:bg-[#181E29] px-2 text-[12px] font-medium text-slate-500 dark:text-slate-400 transition-colors hover:border-rose-500/30 hover:bg-rose-500/[0.06] hover:text-rose-600 dark:hover:text-rose-400 whitespace-nowrap"
                    title="删除该租户账号"
                  >
                    <Trash2 class="h-3.5 w-3.5" />
                    <span>删除</span>
                  </button>

                  <span
                    v-else
                    class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-slate-200/80 dark:border-white/[0.06] bg-slate-50 dark:bg-white/[0.03] px-2 text-[11px] text-slate-400 dark:text-slate-500 whitespace-nowrap"
                    title="当前登录管理员受自我保护策略限制"
                  >
                    <ShieldCheck class="h-3 w-3" />
                    <span>受保护</span>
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
          当前显示 {{ filteredUsers.length }} / {{ users.length }} 个租户账号 · P2P 直连流量不计入中继限速配额
        </span>
        <span class="font-mono text-[11px] text-slate-500 dark:text-slate-400">
          Token-Bucket 实时整形
        </span>
      </div>
    </section>

    <!-- Create Tenant Account Dialog -->
    <Dialog v-model:open="createOpen">
      <DialogContent class="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>创建租户账号</DialogTitle>
          <DialogDescription>
            开通新的租户或平台管理员账号，并配置初始设备接入上限与加密中继带宽配额。
          </DialogDescription>
        </DialogHeader>

        <form @submit.prevent="submitCreateUser" class="space-y-4">
          <div class="grid gap-3.5 sm:grid-cols-2">
            <div class="space-y-1.5">
              <Label for="create-tenant-username">登录账号名称</Label>
              <Input
                id="create-tenant-username"
                v-model="createUsername"
                placeholder="例如: ai-lab 或 devops"
                autocomplete="off"
              />
            </div>

            <div class="space-y-1.5">
              <Label for="create-tenant-password">初始登录密码</Label>
              <Input
                id="create-tenant-password"
                v-model="createPassword"
                type="password"
                autocomplete="new-password"
                placeholder="设置至少 6 位登录密码"
              />
            </div>
          </div>

          <div class="grid gap-3.5 sm:grid-cols-2">
            <div class="space-y-1.5">
              <Label>账号权限角色</Label>
              <NativeSelect :model-value="createRole" @update:model-value="onCreateRoleChange">
                <option value="user">普通租户</option>
                <option value="admin">平台管理员</option>
              </NativeSelect>
            </div>

            <div class="space-y-1.5">
              <Label for="create-max-nodes">节点配额上限 (台)</Label>
              <Input
                id="create-max-nodes"
                v-model="createMaxNodes"
                type="number"
                min="0"
                class="font-mono tabular-nums"
              />
              <p class="text-[11px] text-slate-500 dark:text-slate-400">
                填 0 表示不限制注册节点数量
              </p>
            </div>
          </div>

          <div class="space-y-2 rounded-lg border border-slate-200/80 dark:border-white/[0.08] bg-slate-50/70 dark:bg-[#0B0E13] p-3">
            <div class="flex items-center justify-between gap-2">
              <Label for="create-relay-kbps">中继令牌桶限速 (Kbps)</Label>
              <span class="font-mono text-[11.5px] font-semibold text-emerald-600 dark:text-emerald-400 tabular-nums">
                当前折算: {{ formatBandwidthKbps(createRelayKbps) }}
              </span>
            </div>

            <Input
              id="create-relay-kbps"
              v-model="createRelayKbps"
              type="number"
              min="0"
              class="font-mono tabular-nums bg-white dark:bg-[#141820]"
            />

            <div class="flex flex-wrap items-center gap-1.5 pt-0.5">
              <span class="text-[11px] text-slate-500 dark:text-slate-400 mr-1">快捷预设:</span>
              <button
                v-for="preset in bandwidthPresets"
                :key="preset.kbps"
                type="button"
                @click="createRelayKbps = preset.kbps"
                class="rounded-[5px] border px-2 py-0.5 font-mono text-[11px] transition-colors tabular-nums whitespace-nowrap"
                :class="
                  Number(createRelayKbps) === preset.kbps
                    ? 'border-slate-900 dark:border-emerald-400 bg-slate-900 dark:bg-emerald-500/20 text-white dark:text-emerald-300 font-semibold'
                    : 'border-slate-200 dark:border-white/10 bg-white dark:bg-[#141820] text-slate-600 dark:text-slate-300 hover:border-slate-400 dark:hover:border-white/25'
                "
              >
                {{ preset.label }}
              </button>
            </div>
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" @click="createOpen = false">取消</Button>
            <Button type="submit" :disabled="creating">
              {{ creating ? '创建中...' : '确认创建账号' }}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Edit Tenant Quota & Security Dialog -->
    <Dialog v-model:open="editOpen">
      <DialogContent class="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle class="tabular-nums">
            调整租户 @{{ editTarget?.username }} 配额与权限
          </DialogTitle>
          <DialogDescription>
            修改角色归属、节点注册上限、加密中继带宽限速、账号启停状态或重置登录密码。
          </DialogDescription>
        </DialogHeader>

        <form @submit.prevent="submitEditUser" class="space-y-4">
          <div class="grid gap-3.5 sm:grid-cols-2">
            <div class="space-y-1.5">
              <Label>账号权限角色</Label>
              <NativeSelect
                :model-value="editRole"
                :disabled="isSelfAccount(editTarget)"
                @update:model-value="onEditRoleChange"
              >
                <option value="user">普通租户</option>
                <option value="admin">平台管理员</option>
              </NativeSelect>
            </div>

            <div class="space-y-1.5">
              <Label for="edit-max-nodes">节点配额上限 (台)</Label>
              <Input
                id="edit-max-nodes"
                v-model="editMaxNodes"
                type="number"
                min="0"
                class="font-mono tabular-nums"
              />
              <p class="text-[11px] text-slate-500 dark:text-slate-400">
                设为 0 表示不限制接入设备数
              </p>
            </div>
          </div>

          <!-- Token-Bucket Relay Bandwidth Section with Required Quick Preset Chips -->
          <div class="space-y-2 rounded-lg border border-slate-200/80 dark:border-white/[0.08] bg-slate-50/70 dark:bg-[#0B0E13] p-3">
            <div class="flex items-center justify-between gap-2">
              <Label for="edit-relay-kbps">中继令牌桶限速 (Kbps)</Label>
              <span class="font-mono text-[11.5px] font-semibold text-emerald-600 dark:text-emerald-400 tabular-nums">
                {{ formatBandwidthKbps(editRelayKbps) }}
              </span>
            </div>

            <Input
              id="edit-relay-kbps"
              v-model="editRelayKbps"
              type="number"
              min="0"
              class="font-mono tabular-nums bg-white dark:bg-[#141820]"
            />

            <div class="flex flex-wrap items-center gap-1.5 pt-0.5">
              <span class="text-[11px] text-slate-500 dark:text-slate-400 mr-1">快捷预设:</span>
              <button
                v-for="preset in bandwidthPresets"
                :key="preset.kbps"
                type="button"
                @click="editRelayKbps = preset.kbps"
                class="rounded-[5px] border px-2 py-0.5 font-mono text-[11px] transition-colors tabular-nums whitespace-nowrap"
                :class="
                  Number(editRelayKbps) === preset.kbps
                    ? 'border-slate-900 dark:border-emerald-400 bg-slate-900 dark:bg-emerald-500/20 text-white dark:text-emerald-300 font-semibold'
                    : 'border-slate-200 dark:border-white/10 bg-white dark:bg-[#141820] text-slate-600 dark:text-slate-300 hover:border-slate-400 dark:hover:border-white/25'
                "
              >
                {{ preset.label }}
              </button>
            </div>
          </div>

          <!-- Account Disable Toggle -->
          <div
            class="flex items-center justify-between gap-3 rounded-lg border border-slate-200/80 dark:border-white/[0.08] px-3.5 py-2.5"
          >
            <div>
              <div class="text-[13px] font-medium text-slate-900 dark:text-slate-100">
                冻结并禁用此租户账号
              </div>
              <div class="text-[11.5px] text-slate-500 dark:text-slate-400">
                {{
                  isSelfAccount(editTarget)
                    ? '当前登录管理员账号受保护，不可停用或降权自身'
                    : '禁用后立即阻断控制台登录、信令接入与中继通道'
                }}
              </div>
            </div>
            <Switch v-model="editDisabled" :disabled="isSelfAccount(editTarget)" />
          </div>

          <!-- Optional Password Reset -->
          <div class="space-y-1.5">
            <Label for="edit-reset-password">重置登录密码 (选填)</Label>
            <Input
              id="edit-reset-password"
              v-model="editNewPassword"
              type="password"
              autocomplete="new-password"
              placeholder="留空保持原密码不变；填写则强制重置密码"
            />
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" @click="editOpen = false">取消</Button>
            <Button type="submit" :disabled="updating">
              {{ updating ? '保存中...' : '保存配额变更' }}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>

    <!-- Delete Tenant Confirmation Dialog -->
    <Dialog v-model:open="deleteOpen">
      <DialogContent class="sm:max-w-md">
        <DialogHeader>
          <DialogTitle>确认永久删除租户 @{{ deleteTarget?.username }}</DialogTitle>
          <DialogDescription>
            删除该账号将同步注销其名下所有注册节点、签发的跨号共享码及关联授权票据。此操作不可撤销。
          </DialogDescription>
        </DialogHeader>
        <DialogFooter>
          <Button type="button" variant="outline" @click="deleteOpen = false">取消</Button>
          <Button
            type="button"
            variant="destructive"
            :disabled="deleting"
            @click="confirmDeleteUser"
          >
            {{ deleting ? '正在清理...' : '确认永久删除' }}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  </div>
</template>
