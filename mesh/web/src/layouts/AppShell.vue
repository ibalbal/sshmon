<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref, watch } from 'vue'
import { RouterLink, RouterView, useRoute, useRouter } from 'vue-router'
import {
  BarChart3,
  Bell,
  Check,
  ChevronsUpDown,
  KeyRound,
  LogOut,
  Moon,
  Search,
  Server,
  Settings2,
  Share2,
  ShieldCheck,
  Sun,
  Users,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import { useAuthStore } from '@/stores/auth'
import { useTheme } from '@/composables/useTheme'
import { Avatar, AvatarFallback } from '@/components/ui/avatar'
import {
  Breadcrumb,
  BreadcrumbItem,
  BreadcrumbLink,
  BreadcrumbList,
  BreadcrumbPage,
  BreadcrumbSeparator,
} from '@/components/ui/breadcrumb'
import { Button } from '@/components/ui/button'
import {
  CommandDialog,
  CommandEmpty,
  CommandGroup,
  CommandInput,
  CommandItem,
  CommandList,
  CommandSeparator,
  CommandShortcut,
} from '@/components/ui/command'
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuGroup,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu'
import { Progress } from '@/components/ui/progress'
import { Separator } from '@/components/ui/separator'
import {
  Sidebar,
  SidebarContent,
  SidebarFooter,
  SidebarGroup,
  SidebarGroupContent,
  SidebarGroupLabel,
  SidebarHeader,
  SidebarInset,
  SidebarMenu,
  SidebarMenuBadge,
  SidebarMenuButton,
  SidebarMenuItem,
  SidebarProvider,
  SidebarRail,
  SidebarTrigger,
} from '@/components/ui/sidebar'
import {
  Tooltip,
  TooltipContent,
  TooltipProvider,
  TooltipTrigger,
} from '@/components/ui/tooltip'
import ChangePasswordDialog from '@/components/ChangePasswordDialog.vue'

interface NavItem {
  label: string
  description: string
  to: string
  matchPaths: string[]
  icon: typeof Server
  group: 'workspace' | 'admin'
}

const auth = useAuthStore()
const router = useRouter()
const route = useRoute()
const { theme, toggleTheme } = useTheme()

const passwordDialogOpen = ref(false)
const commandOpen = ref(false)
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
const workspaceTitle = computed(() =>
  isAdminRoute.value ? '平台治理总控台' : '个人云工作台',
)

const currentPageTitle = computed(() => {
  const all = [...workspaceNavItems, ...adminNavItems]
  const matched = all.find((item) => isActive(item.matchPaths))
  return matched?.label ?? '组网与云监控'
})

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
    // non-blocking sidebar count
  }
}

watch(
  () => route.path,
  (nextPath) => {
    if (nextPath === '/my-nodes' || nextPath === '/shares') {
      refreshQuotaCount()
    }
  },
)

function runCommand(action: () => void) {
  commandOpen.value = false
  action()
}

function handleLogout() {
  auth.logout()
  router.replace('/login')
}

function handleGlobalKeydown(e: KeyboardEvent) {
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
    e.preventDefault()
    commandOpen.value = !commandOpen.value
  }
}

onMounted(() => {
  window.addEventListener('keydown', handleGlobalKeydown)
  refreshQuotaCount()
})

onUnmounted(() => {
  window.removeEventListener('keydown', handleGlobalKeydown)
})
</script>

<template>
  <TooltipProvider :delay-duration="200">
    <SidebarProvider>
      <Sidebar variant="inset" collapsible="icon">
        <!-- Sidebar Header: Official Workspace Switcher -->
        <SidebarHeader>
          <SidebarMenu>
            <SidebarMenuItem>
              <DropdownMenu :modal="false">
                <DropdownMenuTrigger as-child>
                  <SidebarMenuButton
                    size="lg"
                    class="data-[state=open]:bg-sidebar-accent data-[state=open]:text-sidebar-accent-foreground"
                  >
                    <div
                      class="flex aspect-square size-8 shrink-0 items-center justify-center rounded-lg bg-zinc-900 text-white shadow-xs dark:border dark:border-zinc-800 dark:bg-zinc-900"
                    >
                      <svg width="15" height="15" viewBox="0 0 16 16" fill="none" aria-hidden="true">
                        <path
                          d="M3.2 13L6.4 3M7.2 13L10.4 3M11.2 13L14.4 3"
                          class="stroke-emerald-400"
                          stroke-width="1.9"
                          stroke-linecap="round"
                        />
                      </svg>
                    </div>
                    <div
                      class="grid flex-1 text-left text-sm leading-tight group-data-[collapsible=icon]:hidden"
                    >
                      <span class="truncate font-semibold">SSH Mon</span>
                      <span class="text-muted-foreground truncate text-xs">
                        {{ workspaceTitle }}
                      </span>
                    </div>
                    <ChevronsUpDown
                      class="text-muted-foreground ml-auto size-4 group-data-[collapsible=icon]:hidden"
                    />
                  </SidebarMenuButton>
                </DropdownMenuTrigger>

                <DropdownMenuContent
                  class="w-(--reka-dropdown-menu-trigger-width) min-w-56 rounded-lg"
                  align="start"
                  side="bottom"
                  :side-offset="4"
                >
                  <DropdownMenuLabel class="text-muted-foreground text-xs">
                    切换控制台工作区
                  </DropdownMenuLabel>
                  <DropdownMenuItem
                    class="gap-2.5 py-2"
                    @select="router.push('/my-nodes')"
                  >
                    <div
                      class="border-border bg-background flex size-6 items-center justify-center rounded-md border"
                    >
                      <Server class="size-3.5 shrink-0" />
                    </div>
                    <div class="min-w-0 flex-1">
                      <div class="truncate text-xs font-medium">个人云工作台</div>
                      <div class="text-muted-foreground truncate text-[11px]">
                        节点组网 · 共享票据 · 告警
                      </div>
                    </div>
                    <Check v-if="!isAdminRoute" class="text-foreground size-3.5 shrink-0" />
                  </DropdownMenuItem>

                  <DropdownMenuItem
                    v-if="auth.isAdmin"
                    class="gap-2.5 py-2"
                    @select="router.push('/admin/overview')"
                  >
                    <div
                      class="border-border bg-background flex size-6 items-center justify-center rounded-md border"
                    >
                      <ShieldCheck class="size-3.5 shrink-0" />
                    </div>
                    <div class="min-w-0 flex-1">
                      <div class="truncate text-xs font-medium">平台治理总控台</div>
                      <div class="text-muted-foreground truncate text-[11px]">
                        穿透态势 · 租户配额 · 审计
                      </div>
                    </div>
                    <Check v-if="isAdminRoute" class="text-foreground size-3.5 shrink-0" />
                  </DropdownMenuItem>
                </DropdownMenuContent>
              </DropdownMenu>
            </SidebarMenuItem>
          </SidebarMenu>
        </SidebarHeader>

        <!-- Sidebar Navigation Content -->
        <SidebarContent>
          <SidebarGroup>
            <SidebarGroupLabel>工作台</SidebarGroupLabel>
            <SidebarGroupContent>
              <SidebarMenu>
                <SidebarMenuItem v-for="item in workspaceNavItems" :key="item.to">
                  <SidebarMenuButton
                    as-child
                    :is-active="isActive(item.matchPaths)"
                    :tooltip="item.label"
                  >
                    <RouterLink :to="item.to">
                      <component :is="item.icon" />
                      <span>{{ item.label }}</span>
                    </RouterLink>
                  </SidebarMenuButton>
                  <SidebarMenuBadge
                    v-if="item.to === '/my-nodes' && ownNodeCount !== null"
                    class="text-muted-foreground"
                  >
                    {{ ownNodeCount }}
                  </SidebarMenuBadge>
                </SidebarMenuItem>
              </SidebarMenu>
            </SidebarGroupContent>
          </SidebarGroup>

          <SidebarGroup v-if="auth.isAdmin">
            <SidebarGroupLabel>平台治理</SidebarGroupLabel>
            <SidebarGroupContent>
              <SidebarMenu>
                <SidebarMenuItem v-for="item in adminNavItems" :key="item.to">
                  <SidebarMenuButton
                    as-child
                    :is-active="isActive(item.matchPaths)"
                    :tooltip="item.label"
                  >
                    <RouterLink :to="item.to">
                      <component :is="item.icon" />
                      <span>{{ item.label }}</span>
                    </RouterLink>
                  </SidebarMenuButton>
                </SidebarMenuItem>
              </SidebarMenu>
            </SidebarGroupContent>
          </SidebarGroup>
        </SidebarContent>

        <!-- Sidebar Footer: Subtle Quota Summary + Official User Menu -->
        <SidebarFooter>
          <div
            v-if="auth.user"
            class="tabular border-sidebar-border/80 bg-background/60 dark:bg-card/40 mx-0.5 rounded-lg border px-2.5 py-2 group-data-[collapsible=icon]:hidden"
          >
            <div class="flex items-center justify-between text-xs">
              <span class="text-muted-foreground">节点配额</span>
              <span class="mono text-sidebar-foreground font-medium">
                {{ quotaSummaryText }}
              </span>
            </div>
            <Progress :model-value="quotaPercent" class="my-1.5 h-1" />
            <div class="text-muted-foreground flex items-center justify-between text-[11px]">
              <span>中继带宽上限</span>
              <span class="mono">{{ formatShortRelayCap(auth.user.relayKbpsCap) }}</span>
            </div>
          </div>

          <SidebarMenu>
            <SidebarMenuItem>
              <DropdownMenu :modal="false">
                <DropdownMenuTrigger as-child>
                  <SidebarMenuButton
                    size="lg"
                    class="data-[state=open]:bg-sidebar-accent data-[state=open]:text-sidebar-accent-foreground"
                  >
                    <Avatar class="size-8 rounded-lg">
                      <AvatarFallback
                        class="bg-sidebar-accent text-sidebar-accent-foreground rounded-lg text-xs font-semibold"
                      >
                        {{ userInitial }}
                      </AvatarFallback>
                    </Avatar>
                    <div
                      class="grid flex-1 text-left text-sm leading-tight group-data-[collapsible=icon]:hidden"
                    >
                      <span class="truncate font-medium">
                        {{ auth.user?.username ?? 'user' }}
                      </span>
                      <span class="text-muted-foreground truncate text-xs">
                        {{ auth.isAdmin ? '平台管理员' : '租户成员' }}
                      </span>
                    </div>
                    <ChevronsUpDown
                      class="text-muted-foreground ml-auto size-4 group-data-[collapsible=icon]:hidden"
                    />
                  </SidebarMenuButton>
                </DropdownMenuTrigger>

                <DropdownMenuContent
                  class="w-(--reka-dropdown-menu-trigger-width) min-w-56 rounded-lg"
                  side="top"
                  align="end"
                  :side-offset="4"
                >
                  <DropdownMenuLabel class="p-0 font-normal">
                    <div class="flex items-center gap-2 px-2 py-1.5 text-left text-sm">
                      <Avatar class="size-8 rounded-lg">
                        <AvatarFallback class="bg-muted text-foreground rounded-lg text-xs font-semibold">
                          {{ userInitial }}
                        </AvatarFallback>
                      </Avatar>
                      <div class="grid flex-1 text-left text-sm leading-tight">
                        <span class="truncate font-medium">
                          {{ auth.user?.username ?? 'user' }}
                        </span>
                        <span class="text-muted-foreground truncate text-xs">
                          {{ auth.isAdmin ? '平台管理员 · 在线' : '租户成员 · 在线' }}
                        </span>
                      </div>
                    </div>
                  </DropdownMenuLabel>
                  <DropdownMenuSeparator />
                  <DropdownMenuGroup>
                    <DropdownMenuItem @select="passwordDialogOpen = true">
                      <KeyRound />
                      <span>修改登录密码</span>
                    </DropdownMenuItem>
                  </DropdownMenuGroup>
                  <DropdownMenuSeparator />
                  <DropdownMenuItem variant="destructive" @select="handleLogout">
                    <LogOut />
                    <span>退出当前账号</span>
                  </DropdownMenuItem>
                </DropdownMenuContent>
              </DropdownMenu>
            </SidebarMenuItem>
          </SidebarMenu>
        </SidebarFooter>

        <SidebarRail />
      </Sidebar>

      <!-- Main Viewport: Official SidebarInset -->
      <SidebarInset class="overflow-x-hidden md:border md:border-border/60">
        <!-- Sticky Minimal SiteHeader -->
        <header
          class="bg-background/95 sticky top-0 z-20 flex h-12 shrink-0 items-center justify-between border-b px-4 backdrop-blur-xs lg:px-6"
        >
          <div class="flex min-w-0 items-center gap-1.5">
            <SidebarTrigger class="-ml-1" />
            <Separator
              orientation="vertical"
              class="mx-2 h-4 data-[orientation=vertical]:h-4"
            />
            <Breadcrumb>
              <BreadcrumbList>
                <BreadcrumbItem class="hidden sm:inline-flex">
                  <BreadcrumbLink as-child>
                    <RouterLink :to="isAdminRoute ? '/admin/overview' : '/my-nodes'">
                      {{ breadcrumbGroup }}
                    </RouterLink>
                  </BreadcrumbLink>
                </BreadcrumbItem>
                <BreadcrumbSeparator class="hidden sm:inline-flex" />
                <BreadcrumbItem>
                  <BreadcrumbPage class="font-medium">
                    {{ currentPageTitle }}
                  </BreadcrumbPage>
                </BreadcrumbItem>
              </BreadcrumbList>
            </Breadcrumb>
          </div>

          <div class="flex shrink-0 items-center gap-2">
            <Button
              type="button"
              variant="outline"
              size="sm"
              class="text-muted-foreground h-8 gap-2 px-2.5 text-xs font-normal"
              @click="commandOpen = true"
            >
              <Search class="size-3.5" />
              <span class="hidden sm:inline">快速跳转</span>
              <kbd
                class="mono bg-muted text-muted-foreground pointer-events-none inline-flex h-5 items-center rounded border px-1.5 text-[10px] font-medium"
              >
                ⌘K
              </kbd>
            </Button>

            <Tooltip>
              <TooltipTrigger as-child>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  class="text-muted-foreground hover:text-foreground h-8 w-8"
                  :aria-label="theme === 'dark' ? '切换浅色模式' : '切换深色模式'"
                  @click="toggleTheme"
                >
                  <Sun v-if="theme === 'dark'" class="size-4" />
                  <Moon v-else class="size-4" />
                </Button>
              </TooltipTrigger>
              <TooltipContent side="bottom">
                {{ theme === 'dark' ? '切换为浅色模式' : '切换为深色模式' }}
              </TooltipContent>
            </Tooltip>
          </div>
        </header>

        <!-- Single Clean Page Scroll Main Body -->
        <div class="flex flex-1 flex-col p-5 lg:p-7">
          <div class="mx-auto w-full max-w-[1360px]">
            <RouterView />
          </div>
        </div>
      </SidebarInset>

      <!-- Official Command Palette (⌘K) -->
      <CommandDialog
        v-model:open="commandOpen"
        title="控制台快速跳转"
        description="输入关键字在工作台页面、平台治理与常用操作之间快速跳转"
      >
        <CommandInput placeholder="搜索页面或快捷操作..." />
        <CommandList>
          <CommandEmpty>未找到匹配的功能入口</CommandEmpty>

          <CommandGroup heading="工作台">
            <CommandItem
              v-for="item in workspaceNavItems"
              :key="item.to"
              :value="`${item.label} ${item.description} ${item.to}`"
              @select="runCommand(() => router.push(item.to))"
            >
              <component :is="item.icon" />
              <span>{{ item.label }}</span>
              <CommandShortcut class="mono tracking-normal">
                {{ item.to }}
              </CommandShortcut>
            </CommandItem>
          </CommandGroup>

          <template v-if="auth.isAdmin">
            <CommandSeparator />
            <CommandGroup heading="平台治理">
              <CommandItem
                v-for="item in adminNavItems"
                :key="item.to"
                :value="`${item.label} ${item.description} ${item.to}`"
                @select="runCommand(() => router.push(item.to))"
              >
                <component :is="item.icon" />
                <span>{{ item.label }}</span>
                <CommandShortcut class="mono tracking-normal">
                  {{ item.to }}
                </CommandShortcut>
              </CommandItem>
            </CommandGroup>
          </template>

          <CommandSeparator />
          <CommandGroup heading="账户与外观">
            <CommandItem
              value="切换外观主题 浅色模式 深色模式 theme dark light"
              @select="runCommand(() => toggleTheme())"
            >
              <Sun v-if="theme === 'dark'" />
              <Moon v-else />
              <span>{{ theme === 'dark' ? '切换为浅色模式' : '切换为深色模式' }}</span>
            </CommandItem>

            <CommandItem
              value="修改登录密码 账户安全 password"
              @select="runCommand(() => (passwordDialogOpen = true))"
            >
              <KeyRound />
              <span>修改登录密码</span>
            </CommandItem>

            <CommandItem
              value="退出当前账号 注销 logout"
              @select="runCommand(handleLogout)"
            >
              <LogOut />
              <span>退出当前账号</span>
            </CommandItem>
          </CommandGroup>
        </CommandList>
      </CommandDialog>

      <ChangePasswordDialog v-model:open="passwordDialogOpen" />
    </SidebarProvider>
  </TooltipProvider>
</template>
