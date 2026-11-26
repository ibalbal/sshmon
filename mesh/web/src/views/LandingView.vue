<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import {
  ArrowRight,
  Check,
  Copy,
  Menu,
  ShieldCheck,
  Terminal,
  X,
} from 'lucide-vue-next'
import '@/assets/landing.css'
import { useAuthStore } from '@/stores/auth'
import LandingHeroStage from '@/components/landing/LandingHeroStage.vue'
import LandingTopologyFlow from '@/components/landing/LandingTopologyFlow.vue'
import LandingBentoGrid from '@/components/landing/LandingBentoGrid.vue'

const router = useRouter()
const auth = useAuthStore()

const isScrolled = ref(false)
const mobileMenuOpen = ref(false)
const activeAnchor = ref('stage')
const landingRootRef = ref<HTMLElement | null>(null)

const navItems = [
  { id: 'stage', label: '实时舞台' },
  { id: 'topology', label: '穿透拓扑' },
  { id: 'capabilities', label: '全栈能力' },
  { id: 'security', label: '通行密钥与安全' },
  { id: 'ecosystem', label: '多端生态' },
]

function scrollToSection(id: string) {
  mobileMenuOpen.value = false
  activeAnchor.value = id
  const target = document.getElementById(id)
  if (target) {
    target.scrollIntoView({ behavior: 'smooth', block: 'start' })
  }
}

// Quick Deploy Command Tabs
type DeployPresetId = 'sqlite' | 'prod' | 'macos'
const activeDeployTab = ref<DeployPresetId>('sqlite')
const copied = ref(false)
let copyResetTimer: ReturnType<typeof setTimeout> | null = null

const deployPresets: Record<
  DeployPresetId,
  { label: string; subtitle: string; code: string }
> = {
  sqlite: {
    label: '单机极速启动 (SQLite WAL)',
    subtitle: '零外部数据库依赖 · 首个注册账号自动授予平台管理员权限',
    code: `./sshmon-server \\
  --listen :8090 \\
  --db-driver sqlite \\
  --db-dsn ./sshmon-mesh.db \\
  --stun-port-1 3478 \\
  --stun-port-2 3479 \\
  --static-dir ./web/dist \\
  --public-url https://mesh.example.com`,
  },
  prod: {
    label: '生产级 HTTPS + MySQL 8.0',
    subtitle: '原生托管 Web 控制台、WebAuthn Passkey 安全域与 443 零知识中继',
    code: `./sshmon-server \\
  --listen :443 \\
  --tls-cert /etc/ssl/mesh/fullchain.pem \\
  --tls-key /etc/ssl/mesh/privkey.pem \\
  --db-driver mysql \\
  --db-dsn "sshmon:secret@tcp(127.0.0.1:3306)/sshmon_mesh?charset=utf8mb4&parseTime=True&loc=UTC" \\
  --stun-port-1 3478 --stun-port-2 3479 \\
  --static-dir ./web/dist \\
  --public-url https://mesh.example.com`,
  },
  macos: {
    label: '构建 macOS 通用悬浮客户端',
    subtitle: '自动编译打包 sshmon-netd 守护核与 SwiftTerm 原生毛玻璃终端',
    code: `./scripts/build-universal.sh && open "build/SSH Mon.app"`,
  },
}

const currentDeploy = computed(() => deployPresets[activeDeployTab.value])

async function copyDeploySnippet() {
  const text = currentDeploy.value.code
  try {
    await navigator.clipboard.writeText(text)
  } catch {
    const ta = document.createElement('textarea')
    ta.value = text
    ta.style.position = 'fixed'
    ta.style.opacity = '0'
    document.body.appendChild(ta)
    ta.select()
    document.execCommand('copy')
    document.body.removeChild(ta)
  }
  copied.value = true
  if (copyResetTimer) clearTimeout(copyResetTimer)
  copyResetTimer = setTimeout(() => {
    copied.value = false
  }, 2200)
}

function handleSpotlightMove(e: PointerEvent) {
  const el = e.currentTarget as HTMLElement | null
  if (!el) return
  const rect = el.getBoundingClientRect()
  el.style.setProperty('--mx', `${(e.clientX - rect.left).toFixed(0)}px`)
  el.style.setProperty('--my', `${(e.clientY - rect.top).toFixed(0)}px`)
  el.style.setProperty('--spot-alpha', '1')
}

function handleSpotlightLeave(e: PointerEvent) {
  const el = e.currentTarget as HTMLElement | null
  if (!el) return
  el.style.setProperty('--spot-alpha', '0')
}

let revealObserver: IntersectionObserver | null = null
let sectionObserver: IntersectionObserver | null = null

function handleWindowScroll() {
  isScrolled.value = window.scrollY > 14
}

onMounted(() => {
  handleWindowScroll()
  window.addEventListener('scroll', handleWindowScroll, { passive: true })

  // Scroll-reveal IntersectionObserver
  const root = landingRootRef.value
  if (root && 'IntersectionObserver' in window) {
    revealObserver = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) {
            entry.target.classList.add('is-visible')
            revealObserver?.unobserve(entry.target)
          }
        }
      },
      { threshold: 0.1, rootMargin: '0px 0px -40px 0px' },
    )
    root.querySelectorAll('.sm-reveal').forEach((el) => revealObserver?.observe(el))

    // Active Navbar Anchor Observer
    sectionObserver = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting && entry.target.id) {
            activeAnchor.value = entry.target.id
          }
        }
      },
      { rootMargin: '-28% 0px -58% 0px', threshold: 0 },
    )
    for (const item of navItems) {
      const sec = document.getElementById(item.id)
      if (sec) sectionObserver.observe(sec)
    }
  } else if (root) {
    root.querySelectorAll('.sm-reveal').forEach((el) => el.classList.add('is-visible'))
  }
})

onBeforeUnmount(() => {
  window.removeEventListener('scroll', handleWindowScroll)
  revealObserver?.disconnect()
  sectionObserver?.disconnect()
  if (copyResetTimer) clearTimeout(copyResetTimer)
})
</script>

<template>
  <div ref="landingRootRef" class="sm-landing">
    <!-- Ambient Architectural Grid & Aurora Glow -->
    <div class="sm-grid-backdrop pointer-events-none absolute inset-x-0 top-0 h-[860px]" aria-hidden="true" />
    <div class="sm-aurora-top pointer-events-none absolute inset-x-0 top-0 h-[620px]" aria-hidden="true" />

    <!-- ==================== STICKY GLASS NAVBAR ==================== -->
    <header
      class="sm-glass-nav sticky top-0 z-50"
      :class="{ 'is-scrolled': isScrolled }"
    >
      <div class="mx-auto flex h-16 max-w-7xl items-center justify-between gap-4 px-4 sm:px-6 lg:px-8">
        <!-- Brand Mark: Triple-Slash Emerald + Version Badge -->
        <a
          href="#stage"
          class="flex items-center gap-2.5 focus:outline-none"
          @click.prevent="scrollToSection('stage')"
        >
          <span
            class="inline-flex size-8 items-center justify-center rounded-lg border border-emerald-400/30 bg-[#0b1118] shadow-[0_0_20px_-4px_rgba(16,185,129,0.45)]"
          >
            <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <path
                d="M3.2 13L6.4 3M7.2 13L10.4 3M11.2 13L14.4 3"
                class="stroke-emerald-400"
                stroke-width="1.9"
                stroke-linecap="round"
              />
            </svg>
          </span>
          <span class="text-base font-bold tracking-tight text-white">SSH Mon</span>
          <span
            class="sm-mono rounded-md border border-emerald-400/25 bg-emerald-500/10 px-1.5 py-0.5 text-[11px] font-medium text-emerald-300"
          >
            v0.7
          </span>
        </a>

        <!-- Desktop Section Anchors -->
        <nav aria-label="官网章节导航" class="hidden items-center gap-1 md:flex">
          <a
            v-for="item in navItems"
            :key="item.id"
            :href="`#${item.id}`"
            class="rounded-lg px-3 py-1.5 text-xs font-medium transition lg:text-[13px]"
            :class="
              activeAnchor === item.id
                ? 'bg-white/[0.07] text-emerald-300'
                : 'text-slate-400 hover:bg-white/[0.04] hover:text-slate-100'
            "
            @click.prevent="scrollToSection(item.id)"
          >
            {{ item.label }}
          </a>
        </nav>

        <!-- Auth-Aware Desktop CTA -->
        <div class="hidden items-center gap-2.5 md:flex">
          <template v-if="auth.isAuthenticated">
            <span
              class="sm-mono inline-flex items-center gap-1.5 rounded-full border border-emerald-400/25 bg-emerald-500/10 px-3 py-1 text-xs font-medium text-emerald-300"
            >
              <span class="size-1.5 rounded-full bg-emerald-400" />
              @{{ auth.user?.username }}
            </span>
            <button
              type="button"
              class="sm-btn-primary h-9 px-4 text-xs"
              @click="router.push('/my-nodes')"
            >
              <span>进入云端工作台 →</span>
            </button>
          </template>
          <template v-else>
            <button
              type="button"
              class="sm-btn-glass h-9 px-3.5 text-xs"
              @click="router.push('/login')"
            >
              控制台登录
            </button>
            <button
              type="button"
              class="sm-btn-primary h-9 px-4 text-xs"
              @click="router.push('/login?tab=register')"
            >
              <span>立即开启工作台 →</span>
            </button>
          </template>
        </div>

        <!-- Mobile Menu Toggle -->
        <button
          type="button"
          class="inline-flex size-9 items-center justify-center rounded-lg border border-white/10 bg-white/[0.04] text-slate-200 md:hidden"
          :aria-label="mobileMenuOpen ? '关闭导航菜单' : '打开导航菜单'"
          :aria-expanded="mobileMenuOpen"
          @click="mobileMenuOpen = !mobileMenuOpen"
        >
          <X v-if="mobileMenuOpen" class="size-4" />
          <Menu v-else class="size-4" />
        </button>
      </div>

      <!-- Mobile Dropdown Drawer -->
      <div
        v-if="mobileMenuOpen"
        class="border-t border-white/[0.08] bg-[#080b10]/98 px-4 pt-3 pb-5 md:hidden"
      >
        <nav class="flex flex-col gap-1">
          <a
            v-for="item in navItems"
            :key="item.id"
            :href="`#${item.id}`"
            class="rounded-lg px-3 py-2 text-sm font-medium"
            :class="
              activeAnchor === item.id
                ? 'bg-emerald-500/12 text-emerald-300'
                : 'text-slate-300 hover:bg-white/[0.04]'
            "
            @click.prevent="scrollToSection(item.id)"
          >
            {{ item.label }}
          </a>
        </nav>

        <div class="mt-4 flex flex-col gap-2.5 border-t border-white/[0.08] pt-4">
          <template v-if="auth.isAuthenticated">
            <div class="sm-mono text-xs text-emerald-300">
              当前已登录：@{{ auth.user?.username }}
            </div>
            <button
              type="button"
              class="sm-btn-primary h-10 w-full text-sm"
              @click="router.push('/my-nodes')"
            >
              进入云端工作台 →
            </button>
          </template>
          <template v-else>
            <button
              type="button"
              class="sm-btn-glass h-10 w-full text-sm"
              @click="router.push('/login')"
            >
              控制台登录
            </button>
            <button
              type="button"
              class="sm-btn-primary h-10 w-full text-sm"
              @click="router.push('/login?tab=register')"
            >
              立即开启工作台 →
            </button>
          </template>
        </div>
      </div>
    </header>

    <!-- ==================== MAIN SECTIONS ==================== -->
    <main class="relative z-10">
      <!-- 1. Hero + Interactive 3D-Parallax Live Product Stage -->
      <LandingHeroStage />

      <!-- 2. Interactive Dual-Port STUN & QUIC Mesh Topology Visualizer -->
      <LandingTopologyFlow />

      <!-- 3. Bento Feature Matrix, Passkey Security & Multi-Device Showcase -->
      <LandingBentoGrid />

      <!-- 4. Quick Deploy Command Card + Final CTA Banner -->
      <section class="sm-reveal relative py-20 sm:py-28">
        <div class="mx-auto max-w-5xl px-4 sm:px-6 lg:px-8">
          <div
            class="sm-spotlight-card p-6 sm:p-8"
            @pointermove="handleSpotlightMove"
            @pointerleave="handleSpotlightLeave"
          >
            <div class="flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
              <div>
                <div
                  class="inline-flex items-center gap-1.5 text-xs font-semibold text-emerald-300"
                >
                  <Terminal class="size-3.5" />
                  <span>单二进制私有化快速部署</span>
                </div>
                <h2 class="mt-1.5 text-xl font-bold text-white sm:text-2xl">
                  30 秒自建 <span class="sm-mono text-emerald-300">sshmon-server</span> 信令与控制中心
                </h2>
                <p class="mt-1 text-xs text-slate-400 sm:text-sm">
                  Go 单文件同时内嵌 HTTP API、WebSocket 信令、双端口 STUN 与 443 零知识加密中继，支持 SQLite WAL 与 MySQL 一键切换。
                </p>
              </div>

              <button
                type="button"
                class="inline-flex shrink-0 items-center gap-1.5 self-start rounded-xl border px-3.5 py-2 text-xs font-semibold transition sm:self-auto"
                :class="
                  copied
                    ? 'border-emerald-400/50 bg-emerald-500/20 text-emerald-200'
                    : 'border-white/12 bg-white/[0.05] text-slate-200 hover:border-emerald-400/35 hover:text-emerald-300'
                "
                @click="copyDeploySnippet"
              >
                <Check v-if="copied" class="size-3.5 text-emerald-300" />
                <Copy v-else class="size-3.5" />
                <span>{{ copied ? '已复制到剪贴板' : '一键复制启动命令' }}</span>
              </button>
            </div>

            <!-- Preset Switcher -->
            <div class="mt-5 flex flex-wrap gap-2">
              <button
                v-for="(preset, key) in deployPresets"
                :key="key"
                type="button"
                class="rounded-lg border px-3 py-1.5 text-xs font-medium transition"
                :class="
                  activeDeployTab === key
                    ? 'border-emerald-400/40 bg-emerald-500/15 text-emerald-200'
                    : 'border-white/[0.07] bg-white/[0.02] text-slate-400 hover:text-slate-200'
                "
                @click="activeDeployTab = key"
              >
                {{ preset.label }}
              </button>
            </div>

            <div class="mt-3 rounded-xl border border-white/[0.08] bg-[#04060a] p-4">
              <div class="mb-2 flex items-center justify-between text-[11px] text-slate-500">
                <span>{{ currentDeploy.subtitle }}</span>
                <span class="sm-mono text-emerald-400/80">zsh / bash</span>
              </div>
              <pre
                class="sm-mono overflow-x-auto text-xs leading-relaxed text-emerald-200 sm:text-[13px]"
              ><code>{{ currentDeploy.code }}</code></pre>
            </div>

            <!-- Final CTA Banner Inside Flagship Card -->
            <div
              class="mt-6 flex flex-col items-start justify-between gap-4 rounded-2xl border border-emerald-400/25 bg-[linear-gradient(135deg,rgba(16,185,129,0.14),rgba(34,211,238,0.06)_55%,rgba(6,7,9,0.8))] p-5 sm:flex-row sm:items-center"
            >
              <div>
                <div class="flex items-center gap-2 text-sm font-bold text-white sm:text-base">
                  <ShieldCheck class="size-4 text-emerald-300" />
                  <span>即刻开启零信任跨网监控与终端协同</span>
                </div>
                <p class="mt-1 text-xs text-slate-300">
                  注册账号后可直接绑定通行密钥（Passkey）、接入在线节点或兑换协作者签发的
                  <span class="sm-mono text-emerald-300">SM-XXXX-XXXX</span> 授权票据。
                </p>
              </div>

              <div class="flex shrink-0 flex-wrap items-center gap-2.5">
                <template v-if="auth.isAuthenticated">
                  <button
                    type="button"
                    class="sm-btn-primary h-10 px-5 text-xs sm:text-sm"
                    @click="router.push('/my-nodes')"
                  >
                    <span>进入 @{{ auth.user?.username }} 的工作台</span>
                    <ArrowRight class="size-4" />
                  </button>
                </template>
                <template v-else>
                  <button
                    type="button"
                    class="sm-btn-glass h-10 px-4 text-xs sm:text-sm"
                    @click="router.push('/login')"
                  >
                    控制台登录
                  </button>
                  <button
                    type="button"
                    class="sm-btn-primary h-10 px-5 text-xs sm:text-sm"
                    @click="router.push('/login?tab=register')"
                  >
                    <span>立即开启工作台</span>
                    <ArrowRight class="size-4" />
                  </button>
                </template>
              </div>
            </div>
          </div>
        </div>
      </section>
    </main>

    <!-- ==================== CLEAN ARCHITECTURAL FOOTER ==================== -->
    <footer class="relative z-10 border-t border-white/[0.07] bg-[#050608] py-10">
      <div
        class="mx-auto flex max-w-7xl flex-col items-start justify-between gap-6 px-4 sm:flex-row sm:items-center sm:px-6 lg:px-8"
      >
        <div class="flex flex-wrap items-center gap-3">
          <span
            class="inline-flex size-7 items-center justify-center rounded-lg border border-emerald-400/25 bg-[#0b1118]"
          >
            <svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <path
                d="M3.2 13L6.4 3M7.2 13L10.4 3M11.2 13L14.4 3"
                class="stroke-emerald-400"
                stroke-width="1.9"
                stroke-linecap="round"
              />
            </svg>
          </span>
          <span class="text-sm font-semibold text-slate-200">SSH Mon Mesh</span>
          <span class="text-xs text-slate-500">
            零 Agent 原生 SSH 实时脉搏 · QUIC 异地穿透 · Ed25519 &amp; Passkey 零信任工作台
          </span>
        </div>

        <div class="flex flex-wrap items-center gap-4 text-xs text-slate-500">
          <a
            v-for="item in navItems"
            :key="item.id"
            :href="`#${item.id}`"
            class="transition hover:text-emerald-300"
            @click.prevent="scrollToSection(item.id)"
          >
            {{ item.label }}
          </a>
        </div>
      </div>
    </footer>
  </div>
</template>
