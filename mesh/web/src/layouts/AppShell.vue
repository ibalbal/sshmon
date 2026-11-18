<script setup lang="ts">
import { computed, ref } from 'vue'
import { RouterLink, RouterView, useRoute, useRouter } from 'vue-router'
import {
  Activity,
  BarChart3,
  KeyRound,
  LogOut,
  Menu,
  Moon,
  Network,
  Settings2,
  Share2,
  ShieldAlert,
  Sun,
  Users,
  X,
} from 'lucide-vue-next'
import { useAuthStore } from '@/stores/auth'
import { useTheme } from '@/composables/useTheme'
import { formatBandwidthKbps } from '@/lib/utils'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import ChangePasswordDialog from '@/components/ChangePasswordDialog.vue'

const auth = useAuthStore()
const router = useRouter()
const route = useRoute()
const { theme, toggleTheme } = useTheme()

const mobileSidebarOpen = ref(false)
const passwordDialogOpen = ref(false)

const userNavItems = [
  {
    label: '我的组网概览',
    to: '/my-nodes',
    matchPaths: ['/my-nodes', '/dashboard'],
    icon: Network,
  },
  {
    label: '共享码与跨账号授权',
    to: '/shares',
    matchPaths: ['/shares'],
    icon: Share2,
  },
]

const adminNavItems = [
  {
    label: '全局运营大盘',
    to: '/admin/overview',
    matchPaths: ['/admin/overview'],
    icon: BarChart3,
  },
  {
    label: '用户与配额管理',
    to: '/admin/users',
    matchPaths: ['/admin/users'],
    icon: Users,
  },
  {
    label: '全网设备与共享审计',
    to: '/admin/audit',
    matchPaths: ['/admin/audit'],
    icon: ShieldAlert,
  },
  {
    label: '系统与中继策略',
    to: '/admin/settings',
    matchPaths: ['/admin/settings'],
    icon: Settings2,
  },
]

function isActive(paths: string[]) {
  return paths.some((p) => route.path === p || route.path.startsWith(`${p}/`))
}

const currentPageTitle = computed(() => {
  const all = [...userNavItems, ...adminNavItems]
  const matched = all.find((item) => isActive(item.matchPaths))
  return matched?.label ?? 'SSH Mon Mesh'
})

function handleLogout() {
  auth.logout()
  router.replace('/login')
}
</script>

<template>
  <div class="min-h-screen flex bg-background text-foreground mesh-grid-bg">
    <!-- Mobile Sidebar Overlay -->
    <div
      v-if="mobileSidebarOpen"
      class="fixed inset-0 z-40 bg-black/60 backdrop-blur-xs lg:hidden"
      @click="mobileSidebarOpen = false"
    />

    <!-- Sidebar -->
    <aside
      class="fixed inset-y-0 left-0 z-50 flex w-68 flex-col border-r border-border bg-card/95 backdrop-blur-md transition-transform duration-200 lg:static lg:translate-x-0"
      :class="mobileSidebarOpen ? 'translate-x-0' : '-translate-x-full'"
    >
      <!-- Brand Header -->
      <div class="flex h-16 items-center justify-between border-b border-border px-5">
        <div class="flex items-center gap-3">
          <div
            class="flex h-9 w-9 items-center justify-center rounded-xl bg-primary/15 text-primary ring-1 ring-primary/30"
          >
            <Activity class="h-5 w-5" />
          </div>
          <div>
            <div class="flex items-center gap-2">
              <span class="text-sm font-bold tracking-tight">SSH Mon Mesh</span>
              <span
                class="rounded bg-primary/15 px-1.5 py-0.5 font-mono text-[10px] font-semibold text-primary"
              >
                P2P
              </span>
            </div>
            <p class="text-[11px] text-muted-foreground">零信任异地组网与共享中心</p>
          </div>
        </div>
        <button
          type="button"
          class="rounded-md p-1 text-muted-foreground hover:bg-secondary lg:hidden"
          @click="mobileSidebarOpen = false"
        >
          <X class="h-4 w-4" />
        </button>
      </div>

      <!-- Navigation -->
      <nav class="flex-1 space-y-6 overflow-y-auto px-3.5 py-5">
        <!-- Common User Workspace -->
        <div>
          <div class="mb-2 px-2.5 text-[11px] font-semibold uppercase tracking-wider text-muted-foreground">
            个人组网工作台
          </div>
          <div class="space-y-1">
            <RouterLink
              v-for="item in userNavItems"
              :key="item.to"
              :to="item.to"
              @click="mobileSidebarOpen = false"
              class="flex items-center gap-3 rounded-lg px-3 py-2.5 text-sm font-medium transition-colors"
              :class="
                isActive(item.matchPaths)
                  ? 'bg-primary/14 text-primary ring-1 ring-primary/25'
                  : 'text-muted-foreground hover:bg-secondary hover:text-foreground'
              "
            >
              <component :is="item.icon" class="h-4 w-4 shrink-0" />
              <span>{{ item.label }}</span>
            </RouterLink>
          </div>
        </div>

        <!-- Admin Console Section -->
        <div v-if="auth.isAdmin">
          <div class="mb-2 flex items-center justify-between px-2.5">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-muted-foreground">
              管理员总控台
            </span>
            <Badge variant="default" class="px-1.5 py-0 text-[10px]">ADMIN</Badge>
          </div>
          <div class="space-y-1">
            <RouterLink
              v-for="item in adminNavItems"
              :key="item.to"
              :to="item.to"
              @click="mobileSidebarOpen = false"
              class="flex items-center gap-3 rounded-lg px-3 py-2.5 text-sm font-medium transition-colors"
              :class="
                isActive(item.matchPaths)
                  ? 'bg-primary/14 text-primary ring-1 ring-primary/25'
                  : 'text-muted-foreground hover:bg-secondary hover:text-foreground'
              "
            >
              <component :is="item.icon" class="h-4 w-4 shrink-0" />
              <span>{{ item.label }}</span>
            </RouterLink>
          </div>
        </div>
      </nav>

      <!-- Account Footer -->
      <div class="border-t border-border p-3.5 space-y-3">
        <div v-if="auth.user" class="rounded-lg border border-border/80 bg-muted/40 p-3">
          <div class="flex items-center justify-between gap-2">
            <div class="min-w-0">
              <p class="truncate text-sm font-semibold text-foreground">
                @{{ auth.user.username }}
              </p>
              <p class="mt-0.5 text-[11px] text-muted-foreground">
                配额 {{ auth.user.maxNodes || '不限' }} 节点 · 中继
                {{ formatBandwidthKbps(auth.user.relayKbpsCap) }}
              </p>
            </div>
            <Badge :variant="auth.isAdmin ? 'success' : 'secondary'" class="shrink-0">
              {{ auth.isAdmin ? '管理员' : '普通用户' }}
            </Badge>
          </div>
        </div>

        <div class="flex items-center gap-2">
          <Button
            variant="outline"
            size="sm"
            class="flex-1 text-xs"
            @click="passwordDialogOpen = true"
          >
            <KeyRound class="h-3.5 w-3.5" />
            修改密码
          </Button>
          <Button
            variant="ghost"
            size="sm"
            class="text-xs text-muted-foreground hover:text-destructive"
            @click="handleLogout"
          >
            <LogOut class="h-3.5 w-3.5" />
            退出
          </Button>
        </div>
      </div>
    </aside>

    <!-- Main Content Column -->
    <div class="flex min-w-0 flex-1 flex-col">
      <!-- Topbar -->
      <header
        class="sticky top-0 z-30 flex h-16 items-center justify-between border-b border-border bg-card/80 px-4 backdrop-blur-md sm:px-6"
      >
        <div class="flex items-center gap-3">
          <Button
            variant="ghost"
            size="icon"
            class="lg:hidden"
            @click="mobileSidebarOpen = true"
          >
            <Menu class="h-5 w-5" />
          </Button>
          <div>
            <h1 class="text-base font-semibold tracking-tight text-foreground">
              {{ currentPageTitle }}
            </h1>
          </div>
        </div>

        <div class="flex items-center gap-2.5">
          <div
            v-if="auth.session?.serverPublicKey"
            class="hidden md:flex items-center gap-1.5 rounded-lg border border-border bg-muted/40 px-2.5 py-1 text-xs text-muted-foreground"
            :title="`服务端 Ed25519 验签公钥: ${auth.session.serverPublicKey}`"
          >
            <span class="h-1.5 w-1.5 rounded-full bg-emerald-500" />
            <span>Ed25519 票据验签已就绪</span>
          </div>

          <Button
            variant="outline"
            size="icon"
            :title="theme === 'dark' ? '切换浅色主题' : '切换深色主题'"
            @click="toggleTheme"
          >
            <Sun v-if="theme === 'dark'" class="h-4 w-4 text-amber-400" />
            <Moon v-else class="h-4 w-4 text-slate-600" />
          </Button>
        </div>
      </header>

      <!-- Page Body -->
      <main class="flex-1 p-4 sm:p-6 lg:p-8 max-w-[1440px] w-full mx-auto">
        <RouterView />
      </main>
    </div>

    <ChangePasswordDialog v-model:open="passwordDialogOpen" />
  </div>
</template>
