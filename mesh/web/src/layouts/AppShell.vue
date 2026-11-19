<script setup lang="ts">
import { computed, nextTick, onMounted, onUnmounted, ref, watch } from 'vue'
import { RouterLink, RouterView, useRoute, useRouter } from 'vue-router'
import {
  ArrowUpRight,
  Bell,
  BarChart3,
  ChevronsUpDown,
  KeyRound,
  LogOut,
  Moon,
  MoreHorizontal,
  PanelLeft,
  Search,
  Server,
  Settings2,
  Share2,
  ShieldCheck,
  Sun,
  Users,
  X,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import { useAuthStore } from '@/stores/auth'
import { useTheme } from '@/composables/useTheme'
import { Dialog, DialogContent, DialogDescription, DialogTitle } from '@/components/ui/dialog'
import ChangePasswordDialog from '@/components/ChangePasswordDialog.vue'

interface NavItem {
  label: string
  description: string
  to: string
  matchPaths: string[]
  icon: typeof Server
  group: 'workspace' | 'admin'
  liveBadge?: string
}

const auth = useAuthStore()
const router = useRouter()
const route = useRoute()
const { theme, toggleTheme } = useTheme()

const mobileSidebarOpen = ref(false)
const desktopSidebarCollapsed = ref(false)
const passwordDialogOpen = ref(false)
const userMenuOpen = ref(false)
const userMenuRef = ref<HTMLElement | null>(null)

const commandOpen = ref(false)
const commandQuery = ref('')
const commandSelectedIndex = ref(0)
const commandInputRef = ref<HTMLInputElement | null>(null)

const ownNodeCount = ref<number | null>(null)

const workspaceNavItems: NavItem[] = [
  {
    label: '组网与云监控',
    description: '管理 Ed25519 组网节点、子网路由与 3s 实时遥测池',
    to: '/my-nodes',
    matchPaths: ['/my-nodes', '/dashboard'],
    icon: Server,
    group: 'workspace',
  },
  {
    label: '跨号共享票据',
    description: '签发与兑换 SM-XXXX 共享码及最小权限票据',
    to: '/shares',
    matchPaths: ['/shares'],
    icon: Share2,
    group: 'workspace',
  },
  {
    label: '7×24 告警与令牌',
    description: '配置迟滞防抖告警规则与 Apple Watch 只读快照令牌',
    to: '/alerts',
    matchPaths: ['/alerts'],
    icon: Bell,
    group: 'workspace',
    liveBadge: '运行中',
  },
]

const adminNavItems: NavItem[] = [
  {
    label: '全网穿透态势',
    description: '监控多租户规模、NAT 直连光谱与加密中继吞吐',
    to: '/admin/overview',
    matchPaths: ['/admin/overview'],
    icon: BarChart3,
    group: 'admin',
  },
  {
    label: '租户与带宽配额',
    description: '管理平台账号、节点配额上限与中继令牌桶速率',
    to: '/admin/users',
    matchPaths: ['/admin/users'],
    icon: Users,
    group: 'admin',
  },
  {
    label: '安全审计日志',
    description: '全网注册设备、跨号共享码与授权票据合规审计',
    to: '/admin/audit',
    matchPaths: ['/admin/audit'],
    icon: ShieldCheck,
    group: 'admin',
  },
  {
    label: '网关与 APNs 配置',
    description: '公网信令地址、双端口 STUN 与 Apple APNs 推送网关',
    to: '/admin/settings',
    matchPaths: ['/admin/settings'],
    icon: Settings2,
    group: 'admin',
  },
]

function isActive(paths: string[]) {
  return paths.some((p) => route.path === p || route.path.startsWith(`${p}/`))
}

const isAdminRoute = computed(() => route.path.startsWith('/admin'))

const breadcrumbGroup = computed(() => (isAdminRoute.value ? '平台治理' : '工作台'))

const currentPageTitle = computed(() => {
  const all = [...workspaceNavItems, ...adminNavItems]
  const matched = all.find((item) => isActive(item.matchPaths))
  return matched?.label ?? '组网与云监控'
})

const workspaceTitle = computed(() =>
  isAdminRoute.value ? '平台治理总控台' : '个人云工作台',
)

const userInitial = computed(() => {
  const name = auth.user?.username?.trim()
  return name ? name.slice(0, 1).toUpperCase() : 'U'
})

function formatShortRelayCap(kbps: number | null | undefined): string {
  if (!kbps || kbps <= 0) return '不限速'
  if (kbps >= 1024) {
    const mbps = kbps / 1024
    return `${Number.isInteger(mbps) ? mbps : mbps.toFixed(1)} Mbps`
  }
  return `${kbps} Kbps`
}

const quotaSummaryText = computed(() => {
  const max = auth.user?.maxNodes ?? 0
  if (max <= 0) {
    return ownNodeCount.value !== null ? `${ownNodeCount.value} / 不限` : '不限节点'
  }
  if (ownNodeCount.value !== null) {
    return `${ownNodeCount.value} / ${max}`
  }
  return `上限 ${max} 台`
})

const quotaPercent = computed(() => {
  const max = auth.user?.maxNodes ?? 0
  if (max <= 0) return 24
  if (ownNodeCount.value === null) return 35
  return Math.min(100, Math.max(6, Math.round((ownNodeCount.value / max) * 100)))
})

async function refreshQuotaCount() {
  if (!auth.isAuthenticated) return
  try {
    const list = await api.nodes.list()
    ownNodeCount.value = list.filter((n) => !n.isSharedWithMe).length
  } catch {
    // non-blocking sidebar indicator
  }
}

function toggleSidebar() {
  if (typeof window !== 'undefined' && window.innerWidth < 1024) {
    mobileSidebarOpen.value = !mobileSidebarOpen.value
  } else {
    desktopSidebarCollapsed.value = !desktopSidebarCollapsed.value
  }
}

function handleWorkspaceSwitch() {
  if (auth.isAdmin) {
    router.push(isAdminRoute.value ? '/my-nodes' : '/admin/overview')
  } else {
    router.push('/my-nodes')
  }
  mobileSidebarOpen.value = false
}

interface CommandEntry {
  id: string
  label: string
  subtitle: string
  groupLabel: string
  icon: typeof Server
  run: () => void
}

const commandEntries = computed<CommandEntry[]>(() => {
  const entries: CommandEntry[] = workspaceNavItems.map((item) => ({
    id: item.to,
    label: item.label,
    subtitle: item.description,
    groupLabel: '工作台',
    icon: item.icon,
    run: () => router.push(item.to),
  }))

  if (auth.isAdmin) {
    for (const item of adminNavItems) {
      entries.push({
        id: item.to,
        label: item.label,
        subtitle: item.description,
        groupLabel: '平台治理',
        icon: item.icon,
        run: () => router.push(item.to),
      })
    }
  }

  entries.push(
    {
      id: 'action-theme',
      label: theme.value === 'dark' ? '切换为浅色纸感模式' : '切换为 Obsidian 深色模式',
      subtitle: '实时切换控制台表面明度阶梯并保存偏好',
      groupLabel: '快捷操作',
      icon: theme.value === 'dark' ? Sun : Moon,
      run: () => toggleTheme(),
    },
    {
      id: 'action-password',
      label: '修改账号登录密码',
      subtitle: '更新当前租户账号凭证',
      groupLabel: '快捷操作',
      icon: KeyRound,
      run: () => {
        passwordDialogOpen.value = true
      },
    },
  )

  const q = commandQuery.value.trim().toLowerCase()
  if (!q) return entries
  return entries.filter(
    (e) =>
      e.label.toLowerCase().includes(q) ||
      e.subtitle.toLowerCase().includes(q) ||
      e.groupLabel.toLowerCase().includes(q) ||
      e.id.toLowerCase().includes(q),
  )
})

watch(commandQuery, () => {
  commandSelectedIndex.value = 0
})

watch(commandOpen, async (open) => {
  if (open) {
    commandQuery.value = ''
    commandSelectedIndex.value = 0
    await nextTick()
    commandInputRef.value?.focus()
  }
})

watch(
  () => route.path,
  () => {
    mobileSidebarOpen.value = false
    userMenuOpen.value = false
  },
)

function executeCommand(entry?: CommandEntry) {
  if (!entry) return
  commandOpen.value = false
  entry.run()
}

function handleCommandKeydown(e: KeyboardEvent) {
  const list = commandEntries.value
  if (!list.length) return
  if (e.key === 'ArrowDown') {
    e.preventDefault()
    commandSelectedIndex.value = (commandSelectedIndex.value + 1) % list.length
  } else if (e.key === 'ArrowUp') {
    e.preventDefault()
    commandSelectedIndex.value = (commandSelectedIndex.value - 1 + list.length) % list.length
  } else if (e.key === 'Enter') {
    e.preventDefault()
    executeCommand(list[commandSelectedIndex.value])
  }
}

function handleGlobalKeydown(e: KeyboardEvent) {
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
    e.preventDefault()
    commandOpen.value = !commandOpen.value
  } else if (e.key === 'Escape' && userMenuOpen.value) {
    userMenuOpen.value = false
  }
}

function handleDocumentClick(e: MouseEvent) {
  if (!userMenuOpen.value) return
  const target = e.target as Node | null
  if (userMenuRef.value && target && !userMenuRef.value.contains(target)) {
    userMenuOpen.value = false
  }
}

onMounted(() => {
  window.addEventListener('keydown', handleGlobalKeydown)
  document.addEventListener('mousedown', handleDocumentClick)
  refreshQuotaCount()
})

onUnmounted(() => {
  window.removeEventListener('keydown', handleGlobalKeydown)
  document.removeEventListener('mousedown', handleDocumentClick)
})

function openPasswordModal() {
  userMenuOpen.value = false
  passwordDialogOpen.value = true
}

function handleLogout() {
  userMenuOpen.value = false
  auth.logout()
  router.replace('/login')
}
</script>

<template>
  <div
    class="min-h-screen lg:h-screen lg:overflow-hidden flex bg-[var(--shell-bg)] text-[var(--ink-primary)]"
    :class="desktopSidebarCollapsed ? 'lg:p-[10px]' : 'lg:py-[10px] lg:pr-[10px] lg:pl-0'"
  >
    <!-- Mobile Drawer Backdrop -->
    <div
      v-if="mobileSidebarOpen"
      class="fixed inset-0 z-40 bg-slate-950/50 backdrop-blur-[1px] lg:hidden"
      @click="mobileSidebarOpen = false"
    />

    <!-- Left Inset Sidebar (shares --shell-bg canvas with outer shell) -->
    <aside
      class="fixed inset-y-0 left-0 z-50 flex w-[232px] shrink-0 flex-col bg-[var(--shell-bg)] border-r border-[var(--border-hairline)] px-3 pt-2.5 pb-2 select-none transition-transform duration-200 lg:static lg:border-r-0 lg:pl-[14px] lg:pr-3"
      :class="[
        mobileSidebarOpen ? 'translate-x-0 shadow-2xl lg:shadow-none' : '-translate-x-full',
        desktopSidebarCollapsed ? 'lg:hidden' : 'lg:translate-x-0',
      ]"
    >
      <!-- Brand Header: /// emerald-on-dark slash badge + SSH Mon + v0.7 -->
      <div class="flex items-center justify-between px-1.5 pt-1 pb-3">
        <RouterLink to="/my-nodes" class="flex items-center gap-[9px] group">
          <span
            class="inline-flex h-[26px] w-[26px] items-center justify-center rounded-[7px] bg-[#0F172A] dark:bg-[#161B24] dark:border dark:border-[var(--border-strong)] shadow-[0_1px_2px_rgba(15,23,42,0.16)] dark:shadow-none"
          >
            <svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <path
                d="M3.2 13L6.4 3M7.2 13L10.4 3M11.2 13L14.4 3"
                class="stroke-emerald-500 dark:stroke-emerald-400"
                stroke-width="1.9"
                stroke-linecap="round"
              />
            </svg>
          </span>
          <span class="text-[14.5px] font-bold tracking-[-0.025em] text-[var(--ink-primary)]">
            SSH Mon
          </span>
        </RouterLink>

        <div class="flex items-center gap-1.5">
          <span
            class="mono rounded-[5px] bg-slate-900/[0.055] dark:bg-white/[0.06] px-1.5 py-0.5 text-[10.5px] font-medium text-[var(--ink-tertiary)] dark:text-[var(--ink-secondary)]"
          >
            v0.7
          </span>
          <button
            type="button"
            class="inline-flex h-6 w-6 items-center justify-center rounded-md text-[var(--ink-tertiary)] hover:bg-slate-900/[0.06] dark:hover:bg-white/[0.06] lg:hidden"
            aria-label="收起侧栏"
            @click="mobileSidebarOpen = false"
          >
            <X class="h-3.5 w-3.5" />
          </button>
        </div>
      </div>

      <!-- Workspace Switcher Card -->
      <button
        type="button"
        class="mb-4 flex w-full items-center justify-between gap-2 rounded-[10px] border border-[var(--border-hairline)] bg-[var(--card-bg)] px-2.5 py-2 text-left shadow-[0_1px_2px_rgba(15,23,42,0.03)] dark:shadow-none transition-colors hover:border-[var(--border-strong)]"
        :title="auth.isAdmin ? '点击在个人工作台与平台治理总控台之间切换' : '个人云工作台'"
        @click="handleWorkspaceSwitch"
      >
        <div class="flex min-w-0 items-center gap-[9px]">
          <span
            v-if="isAdminRoute"
            class="flex h-6 w-6 shrink-0 items-center justify-center rounded-[6px] bg-[#0F172A] text-[11px] font-bold text-white dark:bg-emerald-500/15 dark:border dark:border-emerald-400/30 dark:text-emerald-300"
          >
            G
          </span>
          <span
            v-else
            class="flex h-6 w-6 shrink-0 items-center justify-center rounded-[6px] border border-[var(--emerald-border)] bg-[var(--emerald-soft)] text-[11px] font-bold text-[var(--emerald)]"
          >
            {{ userInitial }}
          </span>

          <div class="min-w-0">
            <div class="truncate text-[12.5px] font-semibold leading-tight text-[var(--ink-primary)]">
              {{ workspaceTitle }}
            </div>
            <div class="mono mt-0.5 truncate text-[11px] text-[var(--ink-tertiary)]">
              @{{ auth.user?.username ?? 'user' }}
            </div>
          </div>
        </div>
        <ChevronsUpDown class="h-3.5 w-3.5 shrink-0 text-[var(--ink-tertiary)]" />
      </button>

      <!-- Navigation Groups -->
      <nav class="flex-1 space-y-4 overflow-y-auto pr-0.5">
        <!-- Group 1: WORKSPACE -->
        <div>
          <div
            class="px-2 pb-1.5 text-[10.5px] font-semibold uppercase tracking-[0.05em] text-[var(--ink-muted)] dark:text-[var(--ink-tertiary)]"
          >
            工作台 · WORKSPACE
          </div>
          <div class="flex flex-col gap-0.5">
            <RouterLink
              v-for="item in workspaceNavItems"
              :key="item.to"
              :to="item.to"
              class="flex items-center justify-between gap-2 rounded-[8px] border px-2.5 py-[7.5px] text-[13px] transition-colors"
              :class="
                isActive(item.matchPaths)
                  ? 'border-[var(--border-hairline)] bg-[var(--card-bg)] font-semibold text-[var(--ink-primary)] shadow-[0_1px_2px_rgba(15,23,42,0.04)] dark:shadow-none'
                  : 'border-transparent font-medium text-[var(--ink-secondary)] hover:bg-slate-900/[0.035] hover:text-[var(--ink-primary)] dark:hover:bg-white/[0.035]'
              "
            >
              <span class="flex min-w-0 items-center gap-[9px]">
                <component
                  :is="item.icon"
                  class="h-[15px] w-[15px] shrink-0"
                  :class="
                    isActive(item.matchPaths)
                      ? 'text-[var(--ink-primary)] dark:text-[var(--emerald)]'
                      : 'text-[var(--ink-tertiary)]'
                  "
                />
                <span class="truncate">{{ item.label }}</span>
              </span>

              <span
                v-if="item.liveBadge"
                class="inline-flex shrink-0 items-center rounded-full border border-[var(--emerald-border)] bg-[var(--emerald-soft)] px-1.5 py-[1px] text-[10.5px] font-semibold text-[var(--emerald)]"
              >
                {{ item.liveBadge }}
              </span>
              <span
                v-else-if="item.to === '/my-nodes' && ownNodeCount !== null"
                class="mono shrink-0 rounded-full px-1.5 py-[1px] text-[11px] font-medium"
                :class="
                  isActive(item.matchPaths)
                    ? 'bg-[#0F172A] text-white dark:bg-white/[0.1] dark:text-[#F8FAFC]'
                    : 'bg-slate-900/[0.055] text-[var(--ink-tertiary)] dark:bg-white/[0.06] dark:text-[var(--ink-secondary)]'
                "
              >
                {{ ownNodeCount }}
              </span>
            </RouterLink>
          </div>
        </div>

        <!-- Group 2: ADMIN -->
        <div v-if="auth.isAdmin">
          <div
            class="px-2 pb-1.5 text-[10.5px] font-semibold uppercase tracking-[0.05em] text-[var(--ink-muted)] dark:text-[var(--ink-tertiary)]"
          >
            平台治理 · ADMIN
          </div>
          <div class="flex flex-col gap-0.5">
            <RouterLink
              v-for="item in adminNavItems"
              :key="item.to"
              :to="item.to"
              class="flex items-center justify-between gap-2 rounded-[8px] border px-2.5 py-[7.5px] text-[13px] transition-colors"
              :class="
                isActive(item.matchPaths)
                  ? 'border-[var(--border-hairline)] bg-[var(--card-bg)] font-semibold text-[var(--ink-primary)] shadow-[0_1px_2px_rgba(15,23,42,0.04)] dark:shadow-none'
                  : 'border-transparent font-medium text-[var(--ink-secondary)] hover:bg-slate-900/[0.035] hover:text-[var(--ink-primary)] dark:hover:bg-white/[0.035]'
              "
            >
              <span class="flex min-w-0 items-center gap-[9px]">
                <component
                  :is="item.icon"
                  class="h-[15px] w-[15px] shrink-0"
                  :class="
                    isActive(item.matchPaths)
                      ? 'text-[var(--ink-primary)] dark:text-[var(--emerald)]'
                      : 'text-[var(--ink-tertiary)]'
                  "
                />
                <span class="truncate">{{ item.label }}</span>
              </span>
            </RouterLink>
          </div>
        </div>
      </nav>

      <!-- Bottom Quota Micro-Meter -->
      <div
        v-if="auth.user"
        class="tabular mt-3 mb-2.5 rounded-[10px] border border-[var(--border-hairline)] bg-white/70 dark:bg-[#0D1016] px-2.5 py-2.5"
      >
        <div class="flex items-center justify-between text-[11.5px] font-medium text-[var(--ink-secondary)]">
          <span>节点配额</span>
          <span class="mono font-semibold text-[var(--ink-primary)]">{{ quotaSummaryText }}</span>
        </div>
        <div class="my-1.5 h-1 overflow-hidden rounded-full bg-slate-900/[0.08] dark:bg-white/[0.08]">
          <div
            class="h-full rounded-full bg-[#0F172A] dark:bg-[var(--emerald)] transition-all duration-300"
            :style="{ width: `${quotaPercent}%` }"
          />
        </div>
        <div class="flex items-center justify-between text-[11px] text-[var(--ink-tertiary)]">
          <span>中继限速令牌桶</span>
          <span class="mono">{{ formatShortRelayCap(auth.user.relayKbpsCap) }}</span>
        </div>
      </div>

      <!-- User Footer Menu -->
      <div ref="userMenuRef" class="relative">
        <div
          v-if="userMenuOpen"
          class="absolute bottom-full left-0 right-0 z-50 mb-1.5 rounded-[10px] border border-[var(--border-hairline)] bg-[var(--card-bg)] p-1 shadow-lg"
        >
          <button
            type="button"
            class="flex w-full items-center gap-2 rounded-[7px] px-2.5 py-1.5 text-left text-[12.5px] font-medium text-[var(--ink-primary)] hover:bg-[var(--surface-muted)]"
            @click="openPasswordModal"
          >
            <KeyRound class="h-3.5 w-3.5 text-[var(--ink-secondary)]" />
            <span>修改登录密码</span>
          </button>
          <button
            type="button"
            class="flex w-full items-center gap-2 rounded-[7px] px-2.5 py-1.5 text-left text-[12.5px] font-medium text-rose-600 dark:text-rose-400 hover:bg-rose-500/10"
            @click="handleLogout"
          >
            <LogOut class="h-3.5 w-3.5" />
            <span>退出当前账号</span>
          </button>
        </div>

        <button
          type="button"
          class="flex w-full items-center justify-between gap-2 rounded-[8px] px-1.5 py-1.5 text-left transition-colors hover:bg-slate-900/[0.045] dark:hover:bg-white/[0.045]"
          aria-label="账号菜单"
          @click="userMenuOpen = !userMenuOpen"
        >
          <div class="flex min-w-0 items-center gap-2">
            <span
              class="flex h-[26px] w-[26px] shrink-0 items-center justify-center rounded-full bg-[#0F172A] text-[11.5px] font-semibold text-white dark:bg-[#1E293B] dark:border dark:border-[var(--border-strong)] dark:text-[#F8FAFC]"
            >
              {{ userInitial }}
            </span>
            <div class="min-w-0">
              <div class="truncate text-[12.5px] font-semibold leading-tight text-[var(--ink-primary)]">
                {{ auth.user?.username ?? 'user' }}
              </div>
              <div class="truncate text-[10.5px] text-[var(--ink-tertiary)]">
                {{ auth.isAdmin ? '平台管理员 · 在线' : '租户成员 · 在线' }}
              </div>
            </div>
          </div>
          <MoreHorizontal class="h-4 w-4 shrink-0 text-[var(--ink-tertiary)]" />
        </button>
      </div>
    </aside>

    <!-- Floating Rounded SidebarInset Main Viewport -->
    <div
      class="flex min-w-0 flex-1 flex-col bg-[var(--canvas-bg)] lg:rounded-[14px] lg:border lg:border-[var(--border-hairline)] lg:overflow-hidden"
      style="box-shadow: var(--shadow-inset)"
    >
      <!-- Sticky 50px Top Header -->
      <header
        class="sticky top-0 z-30 flex h-[50px] shrink-0 items-center justify-between border-b border-[var(--border-row)] bg-[var(--canvas-bg)]/95 px-4 backdrop-blur-xs lg:px-[26px]"
      >
        <div class="flex min-w-0 items-center gap-2.5 text-[12.5px] text-[var(--ink-tertiary)]">
          <button
            type="button"
            class="inline-flex h-[26px] w-[26px] shrink-0 items-center justify-center rounded-[6px] border border-[var(--border-hairline)] bg-[var(--card-bg)] text-[var(--ink-secondary)] transition-colors hover:border-[var(--border-strong)] hover:text-[var(--ink-primary)]"
            :title="desktopSidebarCollapsed ? '展开导航侧栏' : '折叠导航侧栏'"
            aria-label="切换导航侧栏"
            @click="toggleSidebar"
          >
            <PanelLeft class="h-3.5 w-3.5" />
          </button>

          <span class="h-3.5 w-px shrink-0 bg-[var(--border)]" />

          <span class="hidden sm:inline shrink-0">{{ breadcrumbGroup }}</span>
          <span class="hidden sm:inline shrink-0 text-[var(--ink-muted)]">/</span>
          <span class="truncate font-semibold text-[var(--ink-primary)]">
            {{ currentPageTitle }}
          </span>
        </div>

        <div class="flex shrink-0 items-center gap-2.5">
          <!-- Live Status Pill -->
          <div
            class="tabular hidden xl:inline-flex items-center gap-1.5 rounded-full border border-[var(--border-hairline)] bg-[var(--surface-subtle)] dark:bg-[var(--card-bg)] px-2.5 py-1 text-[11.5px] font-medium text-[var(--ink-secondary)]"
            :title="
              auth.session?.serverPublicKey
                ? `Ed25519 验签公钥: ${auth.session.serverPublicKey}`
                : '控制面信令与内存遥测快照池在线'
            "
          >
            <span
              class="h-[6.5px] w-[6.5px] rounded-full bg-emerald-500 dark:bg-emerald-400 shadow-[0_0_0_2px_rgba(16,185,129,0.18)]"
            />
            <span>WSS 信令已就绪 · 快照池动态同步</span>
          </div>

          <!-- Quick Navigation Search (Cmd+K) -->
          <button
            type="button"
            class="hidden sm:inline-flex h-[30px] w-[196px] lg:w-[224px] items-center justify-between rounded-[7px] border border-[var(--border-hairline)] bg-[var(--surface-subtle)] dark:bg-[var(--card-bg)] px-2.5 text-[12px] text-[var(--ink-tertiary)] transition-colors hover:border-[var(--border-strong)] hover:text-[var(--ink-secondary)]"
            @click="commandOpen = true"
          >
            <span class="flex items-center gap-1.5 truncate">
              <Search class="h-3.5 w-3.5 shrink-0" />
              <span class="truncate">快速跳转功能...</span>
            </span>
            <kbd
              class="mono rounded-[4px] border border-[var(--border-hairline)] bg-[var(--card-bg)] dark:bg-[var(--control-bg)] px-1.5 py-[1px] text-[10.5px] text-[var(--ink-tertiary)]"
            >
              ⌘K
            </kbd>
          </button>

          <!-- Theme Toggle Button -->
          <button
            type="button"
            class="inline-flex h-[26px] w-[26px] items-center justify-center rounded-[6px] border border-[var(--border-hairline)] bg-[var(--card-bg)] text-[var(--ink-secondary)] transition-colors hover:border-[var(--border-strong)] hover:text-[var(--ink-primary)]"
            :title="theme === 'dark' ? '切换浅色纸感模式' : '切换 Obsidian 深色模式'"
            :aria-label="theme === 'dark' ? '切换浅色纸感模式' : '切换 Obsidian 深色模式'"
            @click="toggleTheme"
          >
            <Sun v-if="theme === 'dark'" class="h-3.5 w-3.5 text-amber-400" />
            <Moon v-else class="h-3.5 w-3.5" />
          </button>
        </div>
      </header>

      <!-- Scrollable Main Content Slot -->
      <main class="flex-1 overflow-y-auto px-6 py-5 lg:px-7">
        <div class="mx-auto w-full max-w-[1440px]">
          <RouterView />
        </div>
      </main>
    </div>

    <!-- Command Palette (Cmd+K) -->
    <Dialog v-model:open="commandOpen">
      <DialogContent class="max-w-[520px] gap-0 overflow-hidden p-0 border-[var(--border-hairline)] bg-[var(--card-bg)]">
        <DialogTitle class="sr-only">控制台快速导航</DialogTitle>
        <DialogDescription class="sr-only">
          输入关键字在工作台页面、治理视图与常用操作之间快速跳转
        </DialogDescription>

        <div class="flex items-center gap-2.5 border-b border-[var(--border-row)] px-4 py-3 pr-11">
          <Search class="h-4 w-4 shrink-0 text-[var(--ink-tertiary)]" />
          <input
            ref="commandInputRef"
            v-model="commandQuery"
            type="text"
            placeholder="跳转至组网监控、共享票据、7×24 告警或平台治理..."
            class="w-full bg-transparent text-[13px] text-[var(--ink-primary)] placeholder:text-[var(--ink-tertiary)] focus:outline-none"
            @keydown="handleCommandKeydown"
          />
        </div>

        <div class="max-h-[320px] overflow-y-auto p-2">
          <div
            v-if="commandEntries.length === 0"
            class="py-8 text-center text-[12.5px] text-[var(--ink-tertiary)]"
          >
            未找到匹配的功能入口
          </div>

          <button
            v-for="(entry, idx) in commandEntries"
            :key="entry.id"
            type="button"
            class="flex w-full items-center justify-between gap-3 rounded-[8px] px-3 py-2 text-left transition-colors"
            :class="
              idx === commandSelectedIndex
                ? 'bg-[var(--surface-muted)] text-[var(--ink-primary)]'
                : 'text-[var(--ink-secondary)] hover:bg-[var(--surface-subtle)]'
            "
            @mouseenter="commandSelectedIndex = idx"
            @click="executeCommand(entry)"
          >
            <div class="flex min-w-0 items-center gap-2.5">
              <span
                class="flex h-7 w-7 shrink-0 items-center justify-center rounded-[6px] border border-[var(--border-hairline)] bg-[var(--canvas-bg)] text-[var(--ink-secondary)]"
              >
                <component :is="entry.icon" class="h-3.5 w-3.5" />
              </span>
              <div class="min-w-0">
                <div class="flex items-center gap-2">
                  <span class="truncate text-[13px] font-medium text-[var(--ink-primary)]">
                    {{ entry.label }}
                  </span>
                  <span
                    class="rounded-[4px] bg-slate-900/[0.05] dark:bg-white/[0.06] px-1.5 py-[1px] text-[10px] font-medium text-[var(--ink-tertiary)]"
                  >
                    {{ entry.groupLabel }}
                  </span>
                </div>
                <p class="truncate text-[11.5px] text-[var(--ink-tertiary)]">
                  {{ entry.subtitle }}
                </p>
              </div>
            </div>
            <ArrowUpRight class="h-3.5 w-3.5 shrink-0 text-[var(--ink-tertiary)]" />
          </button>
        </div>

        <div
          class="flex items-center justify-between border-t border-[var(--border-row)] bg-[var(--surface-subtle)] px-4 py-2 text-[11px] text-[var(--ink-tertiary)]"
        >
          <span>使用 ↑ ↓ 选择，Enter 立即跳转</span>
          <span class="mono">ESC 关闭</span>
        </div>
      </DialogContent>
    </Dialog>

    <ChangePasswordDialog v-model:open="passwordDialogOpen" />
  </div>
</template>
