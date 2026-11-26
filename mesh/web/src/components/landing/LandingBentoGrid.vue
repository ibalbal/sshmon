<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted, reactive, ref } from 'vue'
import {
  Bell,
  Check,
  Clock,
  Cpu,
  Fingerprint,
  KeyRound,
  Laptop,
  Monitor,
  QrCode,
  RefreshCw,
  Smartphone,
  Sparkles,
  Terminal,
  UserCheck,
  Watch,
  Zap,
} from 'lucide-vue-next'

// ==================== Spotlight Pointer Handler ====================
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

// ==================== Card 1: 12s Slow Collector Hibernation Simulator ====================
const panelOpen = ref(false)
const idleSeconds = ref(12)
const slowCollectorSleeping = computed(() => !panelOpen.value && idleSeconds.value >= 12)

function triggerHoverWake() {
  panelOpen.value = true
  idleSeconds.value = 0
}

function triggerCloseCollapse() {
  panelOpen.value = false
  idleSeconds.value = 8
}

function triggerInstantSleep() {
  panelOpen.value = false
  idleSeconds.value = 12
}

// ==================== Card 2: SM-XXXX-XXXX Ed25519 Ticket Builder ====================
const ticketPerms = reactive({
  monitor: true,
  cidr: true,
  pty: false,
})
const ticketTtl = ref<'24h' | '7d' | 'once'>('7d')
const shareCodeSeed = ref(0)

const shareCodePool = ['SM-8F2K-9X4M', 'SM-3Q7V-6N2P', 'SM-9L4D-2W8R', 'SM-5H9C-7K3T']

const currentShareCode = computed(
  () => shareCodePool[shareCodeSeed.value % shareCodePool.length] ?? 'SM-8F2K-9X4M',
)

const ticketSignature = computed(() => {
  const mask =
    (ticketPerms.monitor ? 4 : 0) +
    (ticketPerms.cidr ? 2 : 0) +
    (ticketPerms.pty ? 1 : 0) +
    shareCodeSeed.value * 7 +
    (ticketTtl.value === '24h' ? 11 : ticketTtl.value === '7d' ? 23 : 37)
  const hexA = ((mask * 0x9e3779b1) >>> 0).toString(16).padStart(8, '0')
  const hexB = (((mask + 19) * 0x85ebca6b) >>> 0).toString(16).padStart(8, '0')
  const hexC = (((mask + 41) * 0xc2b2ae35) >>> 0).toString(16).padStart(8, '0')
  return `ed25519:${hexA}${hexB}...${hexC}`
})

const enabledScopesText = computed(() => {
  const scopes: string[] = []
  if (ticketPerms.monitor) scopes.push('sm2:metrics')
  if (ticketPerms.cidr) scopes.push('cidr:10.24.0.0/16')
  if (ticketPerms.pty) scopes.push('ssh:pty-exec')
  return scopes.length ? scopes.join(' · ') : 'none (空权限拒绝签发)'
})

function rotateShareCode() {
  shareCodeSeed.value += 1
}

// ==================== Card 3: Passkey + 2FA QR Dual Shield ====================
const passkeyState = ref<'ready' | 'scanning' | 'verified'>('verified')
const requireNodeApproval = ref(true)
const totpRemainSec = ref(22)
const totpToken = ref('482 910')
let passkeyTimeout: ReturnType<typeof setTimeout> | null = null

function simulatePasskeyVerify() {
  if (passkeyState.value === 'scanning') return
  passkeyState.value = 'scanning'
  if (passkeyTimeout) clearTimeout(passkeyTimeout)
  passkeyTimeout = setTimeout(() => {
    passkeyState.value = 'verified'
  }, 1050)
}

// Deterministic decorative QR matrix (13x13) for visual 2FA showcase
const qrCells = computed(() => {
  const size = 13
  const cells: boolean[] = []
  for (let r = 0; r < size; r++) {
    for (let c = 0; c < size; c++) {
      const inTopLeft = r < 4 && c < 4
      const inTopRight = r < 4 && c >= size - 4
      const inBottomLeft = r >= size - 4 && c < 4
      if (inTopLeft || inTopRight || inBottomLeft) {
        const lr = r < 4 ? r : r - (size - 4)
        const lc = c < 4 ? c : c - (size - 4)
        const border = lr === 0 || lr === 3 || lc === 0 || lc === 3
        const center = lr >= 1 && lr <= 2 && lc >= 1 && lc <= 2
        cells.push(border || center)
      } else {
        cells.push((r * 17 + c * 31 + ((r ^ c) * 7)) % 3 !== 0)
      }
    }
  }
  return cells
})

// ==================== Card 4: Multi-Device Ecosystem Tabs ====================
type DeviceTab = 'macos' | 'iphone' | 'watch' | 'windows'
const activeDevice = ref<DeviceTab>('macos')

const deviceTabs: Array<{ id: DeviceTab; label: string; tag: string }> = [
  { id: 'macos', label: 'macOS 悬浮坞 & Widget', tag: 'NSPanel · WidgetKit' },
  { id: 'iphone', label: 'iPhone 时效性告警', tag: 'APNs Time-Sensitive' },
  { id: 'watch', label: 'Apple Watch 表盘复杂功能', tag: 'OLED · smw_ 令牌' },
  { id: 'windows', label: 'Windows 原生客户端', tag: 'sshmon-netd 守护核' },
]

// ==================== Shared Interval Timer (Paused on document.hidden) ====================
let sharedTickTimer: ReturnType<typeof setInterval> | null = null
const prefersReducedMotion = ref(false)

onMounted(() => {
  const mq = window.matchMedia('(prefers-reduced-motion: reduce)')
  prefersReducedMotion.value = mq.matches
  const onMotion = (ev: MediaQueryListEvent) => {
    prefersReducedMotion.value = ev.matches
  }
  mq.addEventListener('change', onMotion)

  sharedTickTimer = setInterval(() => {
    if (document.hidden || prefersReducedMotion.value) return

    // Update 12s hibernation countdown when collapsed
    if (!panelOpen.value && idleSeconds.value < 12) {
      idleSeconds.value += 1
    }

    // Update 30s TOTP countdown
    if (totpRemainSec.value <= 1) {
      totpRemainSec.value = 30
      const partA = String(Math.floor(100 + Math.random() * 899))
      const partB = String(Math.floor(100 + Math.random() * 899))
      totpToken.value = `${partA} ${partB}`
    } else {
      totpRemainSec.value -= 1
    }
  }, 1000)

  onBeforeUnmount(() => {
    mq.removeEventListener('change', onMotion)
  })
})

onBeforeUnmount(() => {
  if (sharedTickTimer) clearInterval(sharedTickTimer)
  if (passkeyTimeout) clearTimeout(passkeyTimeout)
})
</script>

<template>
  <div>
    <!-- ==================== SECTION: 全栈能力 (#capabilities) ==================== -->
    <section id="capabilities" class="sm-reveal relative py-20 sm:py-24">
      <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8">
        <div class="mx-auto max-w-3xl text-center">
          <div
            class="mb-3 inline-flex items-center gap-2 rounded-full border border-emerald-400/25 bg-emerald-500/10 px-3 py-1 text-xs font-medium text-emerald-300"
          >
            <Cpu class="size-3.5" />
            <span>零入侵采集架构 · 最小权限跨号共享</span>
          </div>
          <h2 class="text-2xl font-bold tracking-tight text-white sm:text-4xl">
            极致克制的远端开销，精确到比特的授权边界
          </h2>
          <p class="mt-3.5 text-sm leading-relaxed text-slate-400 sm:text-base">
            不向生产主机注入一行第三方 Agent 代码；所有跨团队协作均由可验证的
            <span class="sm-mono text-emerald-300">Ed25519</span> 离线签名票据严格约束。
          </p>
        </div>

        <div class="mt-12 grid gap-6 lg:grid-cols-12">
          <!-- Bento Card 1: Zero-Agent Native SSH & 12s Slow Collector Hibernation -->
          <article
            class="sm-spotlight-card flex flex-col justify-between p-6 lg:col-span-6"
            @pointermove="handleSpotlightMove"
            @pointerleave="handleSpotlightLeave"
          >
            <div>
              <div class="flex items-center justify-between gap-2">
                <span
                  class="inline-flex items-center gap-1.5 rounded-lg border border-emerald-400/25 bg-emerald-500/10 px-2.5 py-1 text-xs font-medium text-emerald-300"
                >
                  <Zap class="size-3.5" />
                  零 Agent 原生 SSH 采集
                </span>
                <span class="sm-mono text-xs text-slate-400">Slow Collector Hibernation</span>
              </div>

              <h3 class="mt-4 text-xl font-bold text-white">
                双通道复用分离 + 12 秒慢采集自动休眠
              </h3>
              <p class="mt-2 text-xs leading-relaxed text-slate-400 sm:text-sm">
                基础流持续保持 1s 级 CPU/内存/网卡采样与 30s 真实磁盘监控；当悬浮详情收起满
                <span class="sm-mono text-emerald-300">12s</span>，高开销的
                <span class="sm-mono text-slate-200">docker stats</span> 与
                <span class="sm-mono text-slate-200">/proc/[pid]</span>
                自动暂停，鼠标移入瞬间复用现有
                <span class="sm-mono text-slate-200">ControlMaster</span> 通道零握手唤醒。
              </p>

              <!-- Interactive 12s Hibernation Simulator -->
              <div class="mt-5 rounded-2xl border border-white/[0.08] bg-[#06080d]/90 p-4">
                <div class="flex flex-wrap items-center justify-between gap-2">
                  <div class="flex items-center gap-2 text-xs">
                    <span
                      class="size-2 rounded-full"
                      :class="slowCollectorSleeping ? 'bg-cyan-400' : 'bg-emerald-400'"
                    />
                    <span class="font-semibold text-slate-200">
                      {{
                        panelOpen
                          ? '悬浮详情展开中 · 双流全速采样'
                          : slowCollectorSleeping
                            ? '后台静默省电态 · 慢采集已自动休眠'
                            : `面板已收起 · ${12 - idleSeconds}s 后自动冻结慢采集`
                      }}
                    </span>
                  </div>

                  <div class="flex items-center gap-1.5">
                    <button
                      type="button"
                      class="rounded-lg border px-2.5 py-1 text-[11px] font-medium transition"
                      :class="
                        panelOpen
                          ? 'border-emerald-400/40 bg-emerald-500/18 text-emerald-200'
                          : 'border-white/10 bg-white/[0.04] text-slate-300 hover:text-white'
                      "
                      @click="triggerHoverWake"
                    >
                      模拟悬停唤醒
                    </button>
                    <button
                      type="button"
                      class="rounded-lg border px-2.5 py-1 text-[11px] font-medium transition"
                      :class="
                        !panelOpen && !slowCollectorSleeping
                          ? 'border-amber-400/40 bg-amber-500/16 text-amber-200'
                          : 'border-white/10 bg-white/[0.04] text-slate-300 hover:text-white'
                      "
                      @click="triggerCloseCollapse"
                    >
                      收起倒计时
                    </button>
                    <button
                      type="button"
                      class="rounded-lg border px-2.5 py-1 text-[11px] font-medium transition"
                      :class="
                        slowCollectorSleeping
                          ? 'border-cyan-400/40 bg-cyan-500/16 text-cyan-200'
                          : 'border-white/10 bg-white/[0.04] text-slate-300 hover:text-white'
                      "
                      @click="triggerInstantSleep"
                    >
                      12s 休眠态
                    </button>
                  </div>
                </div>

                <!-- Two Multiplexed Channels Status -->
                <div class="mt-3.5 space-y-2">
                  <div
                    class="flex items-center justify-between rounded-xl border border-emerald-400/20 bg-emerald-500/[0.06] px-3 py-2 text-xs"
                  >
                    <div>
                      <div class="font-medium text-emerald-200">基础复用流 (Fast Stream)</div>
                      <div class="sm-mono text-[11px] text-slate-400">
                        /proc/stat · MemAvailable · df -Pk (过滤 overlay/tmpfs)
                      </div>
                    </div>
                    <span class="sm-mono font-semibold text-emerald-300">常驻 · 0.04% CPU</span>
                  </div>

                  <div
                    class="flex items-center justify-between rounded-xl border px-3 py-2 text-xs transition-all duration-300"
                    :class="
                      slowCollectorSleeping
                        ? 'border-cyan-400/25 bg-cyan-500/[0.06]'
                        : 'border-amber-400/25 bg-amber-500/[0.07]'
                    "
                  >
                    <div>
                      <div
                        class="font-medium"
                        :class="slowCollectorSleeping ? 'text-cyan-200' : 'text-amber-200'"
                      >
                        慢采集复用流 (Docker & 进程排行)
                      </div>
                      <div class="sm-mono text-[11px] text-slate-400">
                        {{
                          slowCollectorSleeping
                            ? '已挂起 docker stats 轮询 · ControlMaster 保活待命'
                            : '活跃拉取容器 CPU/内存与 Top 进程快照'
                        }}
                      </div>
                    </div>
                    <span
                      class="sm-mono font-semibold"
                      :class="slowCollectorSleeping ? 'text-cyan-300' : 'text-amber-300'"
                    >
                      {{ slowCollectorSleeping ? 'HIBERNATED · 0%' : 'ACTIVE · 0.72%' }}
                    </span>
                  </div>
                </div>
              </div>
            </div>

            <!-- Bottom Engineering Safeguards -->
            <div class="mt-4 grid grid-cols-2 gap-2.5 text-xs">
              <div class="rounded-xl border border-white/[0.06] bg-white/[0.02] px-3 py-2.5">
                <div class="font-medium text-slate-200">跳板并发限流防封禁</div>
                <div class="mt-0.5 text-[11px] text-slate-400">
                  全局 3 路 / 单跳板 2 路 + 250ms 错峰，杜绝触发堡垒机 Fail2Ban
                </div>
              </div>
              <div class="rounded-xl border border-white/[0.06] bg-white/[0.02] px-3 py-2.5">
                <div class="font-medium text-slate-200">应用私有 known_hosts</div>
                <div class="mt-0.5 text-[11px] text-slate-400">
                  不污染全局 SSH 配置，重装系统支持面板内一键重置主机指纹
                </div>
              </div>
            </div>
          </article>

          <!-- Bento Card 2: SM-XXXX-XXXX Ed25519 Signed Ticket Builder -->
          <article
            class="sm-spotlight-card flex flex-col justify-between p-6 lg:col-span-6"
            @pointermove="handleSpotlightMove"
            @pointerleave="handleSpotlightLeave"
          >
            <div>
              <div class="flex items-center justify-between gap-2">
                <span
                  class="inline-flex items-center gap-1.5 rounded-lg border border-cyan-400/25 bg-cyan-500/10 px-2.5 py-1 text-xs font-medium text-cyan-300"
                >
                  <KeyRound class="size-3.5" />
                  跨号最小权限票据
                </span>
                <button
                  type="button"
                  class="inline-flex items-center gap-1 rounded-lg border border-white/10 bg-white/[0.04] px-2.5 py-1 text-[11px] text-slate-300 transition hover:border-emerald-400/35 hover:text-emerald-300"
                  @click="rotateShareCode"
                >
                  <RefreshCw class="size-3" />
                  <span>轮换演示票据码</span>
                </button>
              </div>

              <h3 class="mt-4 text-xl font-bold text-white">
                <span class="sm-mono text-emerald-300">SM-XXXX-XXXX</span> 离线验签授权码
              </h3>
              <p class="mt-2 text-xs leading-relaxed text-slate-400 sm:text-sm">
                无需暴露 SSH 密码或私钥即可将单台服务器或指定子网临时共享给外部协作者。切换下方开关，实时预览写入
                <span class="sm-mono text-slate-200">Ed25519</span> 签名载荷的最小权限范围：
              </p>

              <!-- Interactive Permission Switches -->
              <div class="mt-4 grid gap-2 sm:grid-cols-3">
                <button
                  type="button"
                  role="switch"
                  :aria-checked="ticketPerms.monitor"
                  class="flex items-center justify-between rounded-xl border px-3 py-2.5 text-left text-xs transition"
                  :class="
                    ticketPerms.monitor
                      ? 'border-emerald-400/40 bg-emerald-500/12 text-emerald-200'
                      : 'border-white/[0.08] bg-white/[0.02] text-slate-400'
                  "
                  @click="ticketPerms.monitor = !ticketPerms.monitor"
                >
                  <div>
                    <div class="font-semibold">实时监控</div>
                    <div class="text-[10px] opacity-75">只读 SM2 指标</div>
                  </div>
                  <span
                    class="inline-flex h-5 w-9 items-center rounded-full p-0.5 transition"
                    :class="ticketPerms.monitor ? 'bg-emerald-500' : 'bg-zinc-700'"
                  >
                    <span
                      class="size-4 rounded-full bg-white transition-transform"
                      :class="ticketPerms.monitor ? 'translate-x-4' : 'translate-x-0'"
                    />
                  </span>
                </button>

                <button
                  type="button"
                  role="switch"
                  :aria-checked="ticketPerms.cidr"
                  class="flex items-center justify-between rounded-xl border px-3 py-2.5 text-left text-xs transition"
                  :class="
                    ticketPerms.cidr
                      ? 'border-cyan-400/40 bg-cyan-500/12 text-cyan-200'
                      : 'border-white/[0.08] bg-white/[0.02] text-slate-400'
                  "
                  @click="ticketPerms.cidr = !ticketPerms.cidr"
                >
                  <div>
                    <div class="font-semibold">CIDR 路由</div>
                    <div class="text-[10px] opacity-75">10.24.0.0/16</div>
                  </div>
                  <span
                    class="inline-flex h-5 w-9 items-center rounded-full p-0.5 transition"
                    :class="ticketPerms.cidr ? 'bg-cyan-500' : 'bg-zinc-700'"
                  >
                    <span
                      class="size-4 rounded-full bg-white transition-transform"
                      :class="ticketPerms.cidr ? 'translate-x-4' : 'translate-x-0'"
                    />
                  </span>
                </button>

                <button
                  type="button"
                  role="switch"
                  :aria-checked="ticketPerms.pty"
                  class="flex items-center justify-between rounded-xl border px-3 py-2.5 text-left text-xs transition"
                  :class="
                    ticketPerms.pty
                      ? 'border-amber-400/45 bg-amber-500/14 text-amber-200'
                      : 'border-white/[0.08] bg-white/[0.02] text-slate-400'
                  "
                  @click="ticketPerms.pty = !ticketPerms.pty"
                >
                  <div>
                    <div class="font-semibold">PTY 终端</div>
                    <div class="text-[10px] opacity-75">交互式 Shell</div>
                  </div>
                  <span
                    class="inline-flex h-5 w-9 items-center rounded-full p-0.5 transition"
                    :class="ticketPerms.pty ? 'bg-amber-500' : 'bg-zinc-700'"
                  >
                    <span
                      class="size-4 rounded-full bg-white transition-transform"
                      :class="ticketPerms.pty ? 'translate-x-4' : 'translate-x-0'"
                    />
                  </span>
                </button>
              </div>

              <!-- Live Signed Ticket Preview -->
              <div class="mt-4 rounded-2xl border border-emerald-400/25 bg-[#05080d] p-4">
                <div class="flex flex-wrap items-center justify-between gap-2 border-b border-white/[0.07] pb-3">
                  <div>
                    <div class="text-[10px] tracking-wider text-slate-500 uppercase">
                      CROSS-TENANT SIGNED GRANT TICKET
                    </div>
                    <div class="sm-mono mt-0.5 text-lg font-bold tracking-wider text-emerald-300">
                      {{ currentShareCode }}
                    </div>
                  </div>

                  <!-- TTL Selector -->
                  <div class="inline-flex rounded-lg border border-white/10 bg-white/[0.03] p-0.5 text-[11px]">
                    <button
                      v-for="opt in (['24h', '7d', 'once'] as const)"
                      :key="opt"
                      type="button"
                      class="sm-mono rounded-md px-2 py-0.5 transition"
                      :class="
                        ticketTtl === opt
                          ? 'bg-emerald-500/20 text-emerald-300'
                          : 'text-slate-400 hover:text-slate-200'
                      "
                      @click="ticketTtl = opt"
                    >
                      {{ opt === '24h' ? '24h' : opt === '7d' ? '7 天' : '单次兑换' }}
                    </button>
                  </div>
                </div>

                <div class="sm-mono mt-3 space-y-1.5 text-xs">
                  <div class="flex items-center justify-between gap-2">
                    <span class="text-slate-500">scopes:</span>
                    <span class="truncate text-slate-200">{{ enabledScopesText }}</span>
                  </div>
                  <div class="flex items-center justify-between gap-2">
                    <span class="text-slate-500">loopback_guard:</span>
                    <span class="text-emerald-300">deny 127.0.0.0/8 &amp; ::1 (强制生效)</span>
                  </div>
                  <div class="flex items-center justify-between gap-2">
                    <span class="text-slate-500">signature:</span>
                    <span class="truncate text-cyan-300">{{ ticketSignature }}</span>
                  </div>
                </div>
              </div>
            </div>

            <div
              class="mt-4 flex items-center justify-between rounded-xl border border-white/[0.06] bg-white/[0.02] px-3.5 py-2.5 text-xs text-slate-400"
            >
              <span>目标节点本地守护核直接校验公钥签名，随时支持单键吊销即时断流</span>
              <span class="sm-mono shrink-0 text-emerald-300">0 信任越权</span>
            </div>
          </article>
        </div>
      </div>
    </section>

    <!-- ==================== SECTION: 通行密钥与安全 (#security) ==================== -->
    <section id="security" class="sm-reveal relative py-20 sm:py-24">
      <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8">
        <div class="mx-auto max-w-3xl text-center">
          <div
            class="mb-3 inline-flex items-center gap-2 rounded-full border border-emerald-400/25 bg-emerald-500/10 px-3 py-1 text-xs font-medium text-emerald-300"
          >
            <Fingerprint class="size-3.5" />
            <span>W3C WebAuthn 通行密钥 · TOTP 双保险防线</span>
          </div>
          <h2 class="text-2xl font-bold tracking-tight text-white sm:text-4xl">
            iOS「密码」App 通行密钥 + 2FA 二维码双保险
          </h2>
          <p class="mt-3.5 text-sm leading-relaxed text-slate-400 sm:text-base">
            原生实现 RFC 8949 CBOR 与 COSE 公钥验签（<span class="sm-mono text-slate-200"
              >ES256 / Ed25519 / RS256</span
            >），无缝衔接 iCloud 钥匙串生物识别、硬件安全密钥与动态口令应急救援。
          </p>
        </div>

        <div class="mt-12 grid gap-6 lg:grid-cols-12">
          <!-- Passkey Biometric Interactive Card -->
          <article
            class="sm-spotlight-card p-6 lg:col-span-7"
            @pointermove="handleSpotlightMove"
            @pointerleave="handleSpotlightLeave"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <span
                class="inline-flex items-center gap-1.5 rounded-lg border border-emerald-400/25 bg-emerald-500/10 px-2.5 py-1 text-xs font-medium text-emerald-300"
              >
                <Fingerprint class="size-3.5" />
                FIDO2 / Passkey 无密码直登
              </span>
              <span class="sm-mono text-xs text-slate-400">
                Apple「密码」· Windows Hello · 1Password · YubiKey
              </span>
            </div>

            <h3 class="mt-4 text-xl font-bold text-white">
              Face ID / Touch ID 一瞥即登，天然免疫钓鱼站点
            </h3>
            <p class="mt-2 text-xs leading-relaxed text-slate-400 sm:text-sm">
              私钥永不离开设备安全隔区（Secure Enclave），严格校验浏览器
              <span class="sm-mono text-slate-200">Origin</span> 与
              <span class="sm-mono text-slate-200">rpId</span> SHA-256 摘要，并针对 iCloud
              钥匙串跨设备同步自动兼容 <span class="sm-mono text-emerald-300">signCount = 0</span>
              防误拦截。
            </p>

            <!-- Interactive Biometric Simulation Stage -->
            <div
              class="mt-5 grid items-center gap-4 rounded-2xl border border-white/[0.08] bg-[#06090f] p-4 sm:grid-cols-[180px_minmax(0,1fr)]"
            >
              <div
                class="relative flex flex-col items-center justify-center overflow-hidden rounded-2xl border border-emerald-400/25 bg-[#091214] p-5"
              >
                <div
                  v-if="passkeyState === 'scanning'"
                  class="sm-faceid-scan pointer-events-none absolute inset-x-0 top-0 h-8 bg-gradient-to-b from-emerald-400/35 to-transparent"
                />
                <div
                  class="flex size-14 items-center justify-center rounded-2xl border transition-all duration-300"
                  :class="
                    passkeyState === 'scanning'
                      ? 'border-cyan-400/60 bg-cyan-500/15 text-cyan-300'
                      : 'border-emerald-400/50 bg-emerald-500/15 text-emerald-300 shadow-[0_0_28px_-4px_rgba(16,185,129,0.5)]'
                  "
                >
                  <Fingerprint class="size-7" />
                </div>
                <span class="sm-mono mt-2.5 text-[11px] font-medium text-emerald-300">
                  {{ passkeyState === 'scanning' ? 'Face ID 硬件签名中...' : 'Passkey 已验签通过' }}
                </span>
              </div>

              <div class="space-y-2.5">
                <div class="flex items-center justify-between rounded-xl border border-white/[0.06] bg-white/[0.025] px-3 py-2 text-xs">
                  <span class="text-slate-300">iCloud 钥匙串多端同步凭证</span>
                  <span class="sm-mono rounded bg-emerald-500/15 px-1.5 py-0.5 text-[10px] text-emerald-300">
                    BE=1 · BS=1 已同步
                  </span>
                </div>
                <div class="flex items-center justify-between rounded-xl border border-white/[0.06] bg-white/[0.025] px-3 py-2 text-xs">
                  <span class="text-slate-300">密码学曲线与挑战生命周期</span>
                  <span class="sm-mono text-[11px] text-cyan-300">ES256 P-256 · 120s 单次消费</span>
                </div>
                <button
                  type="button"
                  class="inline-flex w-full items-center justify-center gap-2 rounded-xl border border-emerald-400/35 bg-emerald-500/14 px-3.5 py-2 text-xs font-semibold text-emerald-200 transition hover:bg-emerald-500/22"
                  @click="simulatePasskeyVerify"
                >
                  <Sparkles class="size-3.5 text-emerald-300" />
                  <span>点击模拟 Face ID / Touch ID 挑战验签</span>
                </button>
              </div>
            </div>
          </article>

          <!-- 2FA QR + Node Approval Isolation Card -->
          <article
            class="sm-spotlight-card flex flex-col justify-between p-6 lg:col-span-5"
            @pointermove="handleSpotlightMove"
            @pointerleave="handleSpotlightLeave"
          >
            <div>
              <div class="flex items-center justify-between gap-2">
                <span
                  class="inline-flex items-center gap-1.5 rounded-lg border border-amber-400/25 bg-amber-500/10 px-2.5 py-1 text-xs font-medium text-amber-300"
                >
                  <QrCode class="size-3.5" />
                  TOTP 二维码 + 节点审批隔离
                </span>
                <span class="sm-mono text-xs text-slate-400">RFC 6238</span>
              </div>

              <h3 class="mt-4 text-xl font-bold text-white">
                扫码即绑动态口令与管理员应急救援
              </h3>
              <p class="mt-2 text-xs leading-relaxed text-slate-400">
                支持密码 + 6 位动态口令双重校验；设备遗失时可由平台管理员审计后安全重置 2FA，兼顾铁壁防护与企业可运维性。
              </p>

              <!-- Simulated QR + Live Rotating 6-Digit Code -->
              <div
                class="mt-4 flex items-center gap-4 rounded-2xl border border-white/[0.08] bg-[#06090f] p-3.5"
              >
                <div
                  class="grid shrink-0 grid-cols-13 gap-[2px] rounded-xl border border-white/10 bg-white p-2"
                  aria-hidden="true"
                >
                  <span
                    v-for="(filled, idx) in qrCells"
                    :key="idx"
                    class="size-[5px] rounded-[1px]"
                    :class="filled ? 'bg-zinc-950' : 'bg-transparent'"
                  />
                </div>

                <div class="min-w-0 flex-1">
                  <div class="text-[11px] text-slate-400">实时 6 位动态验证码</div>
                  <div class="sm-mono mt-0.5 text-2xl font-bold tracking-widest text-emerald-300">
                    {{ totpToken }}
                  </div>
                  <div class="mt-2 h-1.5 overflow-hidden rounded-full bg-white/[0.08]">
                    <div
                      class="h-full rounded-full bg-emerald-400 transition-all duration-700"
                      :style="{ width: `${(totpRemainSec / 30) * 100}%` }"
                    />
                  </div>
                  <div class="sm-mono mt-1 flex items-center gap-1 text-[10px] text-slate-500">
                    <Clock class="size-3" />
                    <span>{{ totpRemainSec }}s 后自动轮换窗口</span>
                  </div>
                </div>
              </div>
            </div>

            <!-- Interactive New-Device Approval Toggle -->
            <button
              type="button"
              role="switch"
              :aria-checked="requireNodeApproval"
              class="mt-4 flex w-full items-center justify-between rounded-xl border border-white/[0.08] bg-white/[0.025] px-3.5 py-2.5 text-left text-xs transition hover:border-emerald-400/30"
              @click="requireNodeApproval = !requireNodeApproval"
            >
              <div class="flex items-center gap-2">
                <UserCheck class="size-4 text-emerald-400" />
                <div>
                  <div class="font-medium text-slate-200">新设备登录待审批隔离</div>
                  <div class="text-[11px] text-slate-400">
                    陌生守护核接入自动挂起，手工放行前零子网可达
                  </div>
                </div>
              </div>
              <span
                class="sm-mono shrink-0 rounded-md px-2 py-0.5 text-[11px] font-semibold"
                :class="
                  requireNodeApproval
                    ? 'bg-emerald-500/20 text-emerald-300'
                    : 'bg-zinc-800 text-slate-400'
                "
              >
                {{ requireNodeApproval ? '已开启拦截' : '自动放行' }}
              </span>
            </button>
          </article>
        </div>
      </div>
    </section>

    <!-- ==================== SECTION: 多端生态 (#ecosystem) ==================== -->
    <section id="ecosystem" class="sm-reveal relative py-20 sm:py-24">
      <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8">
        <div class="mx-auto max-w-3xl text-center">
          <div
            class="mb-3 inline-flex items-center gap-2 rounded-full border border-cyan-400/25 bg-cyan-500/10 px-3 py-1 text-xs font-medium text-cyan-300"
          >
            <Laptop class="size-3.5" />
            <span>Apple 全家桶 + Windows 跨平台原生协同</span>
          </div>
          <h2 class="text-2xl font-bold tracking-tight text-white sm:text-4xl">
            从桌面常驻毛玻璃浮窗，到抬腕即见的 OLED 仪表盘
          </h2>
          <p class="mt-3.5 text-sm leading-relaxed text-slate-400 sm:text-base">
            每一端均针对宿主操作系统人机交互指南深度打磨，共享同一套云端拓扑、告警阈值与零信任身份凭证。
          </p>
        </div>

        <div
          class="sm-spotlight-card mt-12 p-5 sm:p-7"
          @pointermove="handleSpotlightMove"
          @pointerleave="handleSpotlightLeave"
        >
          <!-- Interactive Device Tabs -->
          <div
            role="tablist"
            aria-label="多端生态设备预览"
            class="grid grid-cols-2 gap-2 border-b border-white/[0.08] pb-5 lg:grid-cols-4"
          >
            <button
              v-for="tab in deviceTabs"
              :key="tab.id"
              type="button"
              role="tab"
              :aria-selected="activeDevice === tab.id"
              class="flex flex-col items-start rounded-xl border px-3.5 py-2.5 text-left transition"
              :class="
                activeDevice === tab.id
                  ? 'border-emerald-400/45 bg-emerald-500/14 shadow-[0_0_24px_-8px_rgba(16,185,129,0.45)]'
                  : 'border-white/[0.07] bg-white/[0.02] hover:border-white/15'
              "
              @click="activeDevice = tab.id"
            >
              <div class="flex items-center gap-2 text-xs font-semibold text-white sm:text-sm">
                <Laptop v-if="tab.id === 'macos'" class="size-4 text-emerald-400" />
                <Smartphone v-else-if="tab.id === 'iphone'" class="size-4 text-cyan-400" />
                <Watch v-else-if="tab.id === 'watch'" class="size-4 text-emerald-400" />
                <Monitor v-else class="size-4 text-amber-300" />
                <span>{{ tab.label }}</span>
              </div>
              <span class="sm-mono mt-1 text-[11px] text-slate-400">{{ tab.tag }}</span>
            </button>
          </div>

          <!-- TAB 1: macOS Floating Dock & WidgetKit -->
          <div
            v-if="activeDevice === 'macos'"
            class="mt-6 grid items-center gap-6 lg:grid-cols-12"
          >
            <div class="space-y-4 lg:col-span-5">
              <h3 class="text-xl font-bold text-white">
                macOS 15+ 原生 NSPanel 悬浮坞与桌面小组件
              </h3>
              <p class="text-xs leading-relaxed text-slate-400 sm:text-sm">
                基于 Swift 6 与 AppKit 原生构建，不占用重型浏览器内存。默认一个监控坞统管全部服务器，支持独立常驻浮窗、<span
                  class="sm-mono text-slate-200"
                  >⌥⌘M</span
                >
                全局瞬时呼出与本地 SQLite 7 天历史归档。
              </p>
              <ul class="space-y-2 text-xs text-slate-300">
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>WidgetKit 小/中/大号桌面小组件，仅读取 App Group 脱敏快照（零凭据落盘）</span>
                </li>
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>内置 SwiftTerm 原生毛玻璃 PTY 终端，自动复用钥匙串凭据零重复输入</span>
                </li>
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>启动孤儿会话清道夫（SSHOrphanSweeper）自动回收异常残留进程</span>
                </li>
              </ul>
            </div>

            <div class="grid gap-3.5 sm:grid-cols-2 lg:col-span-7">
              <!-- Small Widget Mock -->
              <div class="rounded-3xl border border-white/10 bg-[#090d14] p-4 shadow-xl">
                <div class="flex items-center justify-between text-xs text-slate-400">
                  <span class="font-semibold text-white">prod-tokyo-01</span>
                  <span class="sm-mono text-[10px] text-emerald-300">刚刚更新</span>
                </div>
                <div class="mt-3 grid grid-cols-2 gap-2">
                  <div class="rounded-2xl bg-white/[0.04] p-2.5">
                    <div class="text-[10px] text-slate-400">CPU</div>
                    <div class="sm-mono text-lg font-bold text-emerald-300">24.8%</div>
                  </div>
                  <div class="rounded-2xl bg-white/[0.04] p-2.5">
                    <div class="text-[10px] text-slate-400">内存</div>
                    <div class="sm-mono text-lg font-bold text-cyan-300">61.4%</div>
                  </div>
                </div>
                <div class="sm-mono mt-3 text-[11px] text-slate-500">
                  WidgetKit 小号组件 · 超过 90s 自动标注过期态
                </div>
              </div>

              <!-- Large 5-Host Widget Mock -->
              <div class="rounded-3xl border border-white/10 bg-[#090d14] p-4 shadow-xl">
                <div class="mb-2.5 flex items-center justify-between text-xs">
                  <span class="font-semibold text-slate-200">桌面大号多机摘要组件</span>
                  <span class="sm-mono text-[10px] text-slate-400">App Group Snapshot</span>
                </div>
                <div class="space-y-1.5 text-xs">
                  <div
                    v-for="row in [
                      { n: 'prod-tokyo-01', c: '25%', m: '61%', ok: true },
                      { n: 'gpu-a100-cluster', c: '85%', m: '78%', ok: false },
                      { n: 'hk-edge-gw', c: '36%', m: '44%', ok: true },
                      { n: 'homelab-nas', c: '16%', m: '73%', ok: true },
                    ]"
                    :key="row.n"
                    class="flex items-center justify-between rounded-xl bg-white/[0.03] px-2.5 py-1.5"
                  >
                    <div class="flex items-center gap-1.5">
                      <span
                        class="size-1.5 rounded-full"
                        :class="row.ok ? 'bg-emerald-400' : 'bg-amber-400'"
                      />
                      <span class="sm-mono text-[11px] text-slate-200">{{ row.n }}</span>
                    </div>
                    <span class="sm-mono text-[11px] text-slate-400">
                      C {{ row.c }} · M {{ row.m }}
                    </span>
                  </div>
                </div>
              </div>
            </div>
          </div>

          <!-- TAB 2: iPhone APNs Time-Sensitive Alert -->
          <div
            v-else-if="activeDevice === 'iphone'"
            class="mt-6 grid items-center gap-6 lg:grid-cols-12"
          >
            <div class="space-y-4 lg:col-span-5">
              <h3 class="text-xl font-bold text-white">
                iPhone 时效性告警推送与移动零信任巡检
              </h3>
              <p class="text-xs leading-relaxed text-slate-400 sm:text-sm">
                当核心生产节点的 CPU、内存或真实分区（自动排除虚拟挂载）连续越过设定阈值，服务端通过
                Apple APNs <span class="sm-mono text-amber-300">time-sensitive</span>
                通道突破勿扰/专注模式即时送达。
              </p>
              <ul class="space-y-2 text-xs text-slate-300">
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>原生对接 iOS「密码」App 通行密钥，Face ID 秒级登录控制台</span>
                </li>
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>支持恢复迟滞带（低于阈值 5 个百分点连续采样才判定恢复），拒绝告警风暴</span>
                </li>
              </ul>
            </div>

            <div class="lg:col-span-7">
              <div
                class="mx-auto max-w-md rounded-[2rem] border border-white/12 bg-[#070a10] p-5 shadow-2xl"
              >
                <div class="mx-auto mb-4 h-5 w-28 rounded-full bg-black ring-1 ring-white/10" />
                <!-- APNs Time-Sensitive Notification Banner -->
                <div
                  class="rounded-2xl border border-amber-400/35 bg-amber-500/[0.09] p-3.5 shadow-lg"
                >
                  <div class="flex items-center justify-between text-[11px]">
                    <div class="flex items-center gap-1.5 font-semibold text-amber-300">
                      <Bell class="size-3.5" />
                      <span>SSH MON · 时效性通知</span>
                    </div>
                    <span class="sm-mono text-slate-400">现在</span>
                  </div>
                  <div class="mt-1.5 text-xs font-semibold text-white">
                    homelab-nas 真实分区 /mnt/tank 磁盘容量达 91.2%
                  </div>
                  <div class="mt-1 text-[11px] leading-relaxed text-slate-300">
                    已超过 90% 告警红线（29.2 TiB / 32.0 TiB），点击直达移动端节点详情排查容器日志占用。
                  </div>
                </div>

                <!-- Quick Mobile Node Strip -->
                <div class="mt-3 grid grid-cols-2 gap-2.5 text-xs">
                  <div class="rounded-xl border border-white/[0.07] bg-white/[0.03] p-3">
                    <div class="text-[11px] text-slate-400">在线 Mesh 节点</div>
                    <div class="sm-mono mt-1 text-base font-bold text-emerald-300">12 / 12 正常</div>
                  </div>
                  <div class="rounded-xl border border-white/[0.07] bg-white/[0.03] p-3">
                    <div class="text-[11px] text-slate-400">APNs 推送令牌</div>
                    <div class="sm-mono mt-1 text-base font-bold text-cyan-300">TLS 双向授信</div>
                  </div>
                </div>
              </div>
            </div>
          </div>

          <!-- TAB 3: Apple Watch OLED Instrument Complication -->
          <div
            v-else-if="activeDevice === 'watch'"
            class="mt-6 grid items-center gap-6 lg:grid-cols-12"
          >
            <div class="space-y-4 lg:col-span-5">
              <h3 class="text-xl font-bold text-white">
                Apple Watch 纯黑 OLED 表盘复杂功能与智能叠放
              </h3>
              <p class="text-xs leading-relaxed text-slate-400 sm:text-sm">
                专为腕上抬手一瞥设计：支持 Mac 局域共享与独立
                <span class="sm-mono text-emerald-300">smw_</span>
                只读观测令牌 HTTPS 直连。在工作台生成专属二维码，手机一扫即可安全下发配置。
              </p>
              <ul class="space-y-2 text-xs text-slate-300">
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>圆形仪表盘复杂功能（Complications）与 watchOS Smart Stack 实时卡片</span>
                </li>
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>smw_ 独立只读令牌权限严格受限，无法开启终端或拨号内网，遗失一键吊销</span>
                </li>
              </ul>
            </div>

            <div class="flex justify-center lg:col-span-7">
              <!-- OLED Watch Face Mockup -->
              <div
                class="w-72 rounded-[2.6rem] border-[3px] border-zinc-700/80 bg-black p-5 shadow-[0_24px_60px_rgba(0,0,0,0.95)]"
              >
                <div class="flex items-center justify-between text-[11px]">
                  <span class="sm-mono font-semibold text-emerald-400">SSH MON</span>
                  <span class="sm-mono text-slate-400">20:48</span>
                </div>
                <div class="sm-mono mt-1 text-xs font-bold text-white">prod-tokyo-01</div>

                <!-- 3 Circular OLED Gauges -->
                <div class="mt-4 grid grid-cols-3 gap-2 text-center">
                  <div class="rounded-2xl border border-emerald-400/30 bg-emerald-500/10 py-2.5">
                    <div class="sm-mono text-sm font-bold text-emerald-300">25%</div>
                    <div class="mt-0.5 text-[10px] text-slate-400">CPU</div>
                  </div>
                  <div class="rounded-2xl border border-cyan-400/30 bg-cyan-500/10 py-2.5">
                    <div class="sm-mono text-sm font-bold text-cyan-300">61%</div>
                    <div class="mt-0.5 text-[10px] text-slate-400">MEM</div>
                  </div>
                  <div class="rounded-2xl border border-amber-400/30 bg-amber-500/10 py-2.5">
                    <div class="sm-mono text-sm font-bold text-amber-300">48°</div>
                    <div class="mt-0.5 text-[10px] text-slate-400">TEMP</div>
                  </div>
                </div>

                <div
                  class="sm-mono mt-3.5 rounded-2xl border border-white/10 bg-zinc-950 px-3 py-2 text-[10px] text-slate-300"
                >
                  ↑ 14.6 MB/s · ↓ 28.9 MB/s · Token smw_9k2f...
                </div>
              </div>
            </div>
          </div>

          <!-- TAB 4: Windows Native Client -->
          <div v-else class="mt-6 grid items-center gap-6 lg:grid-cols-12">
            <div class="space-y-4 lg:col-span-5">
              <h3 class="text-xl font-bold text-white">
                Windows 原生桌面工作站与内网受控拨号器
              </h3>
              <p class="text-xs leading-relaxed text-slate-400 sm:text-sm">
                内置同源跨平台 <span class="sm-mono text-slate-200">sshmon-netd</span> 组网守护核，让
                Windows 研发与运维主机无需配置繁琐全局 VPN，即可按需映射远端私有子网数据库、K8s API
                与多标签 PTY 终端。
              </p>
              <ul class="space-y-2 text-xs text-slate-300">
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>应用层受控 TCP 拨号映射，不接管或污染宿主系统默认路由表</span>
                </li>
                <li class="flex items-center gap-2">
                  <Check class="size-4 shrink-0 text-emerald-400" />
                  <span>完整支持 Windows Hello 指纹 / PIN 通行密钥登录云端控制台</span>
                </li>
              </ul>
            </div>

            <div class="lg:col-span-7">
              <div class="rounded-2xl border border-white/12 bg-[#080b11] p-4 shadow-2xl">
                <div
                  class="flex items-center justify-between border-b border-white/[0.07] pb-2.5 text-xs"
                >
                  <div class="flex items-center gap-2">
                    <Terminal class="size-3.5 text-emerald-400" />
                    <span class="font-semibold text-slate-200">
                      SSH Mon for Windows · Subnet Dialer &amp; PTY
                    </span>
                  </div>
                  <span class="sm-mono text-[11px] text-emerald-300">sshmon-netd v0.7 Running</span>
                </div>

                <div class="mt-3 space-y-2 text-xs">
                  <div
                    class="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-emerald-400/25 bg-emerald-500/[0.07] px-3 py-2"
                  >
                    <span class="sm-mono text-slate-200">
                      127.0.0.1:15432 → 10.24.0.18:5432 (rds-prod-pg)
                    </span>
                    <span class="sm-mono text-[11px] text-emerald-300">QUIC 直连 · 1.9 ms</span>
                  </div>
                  <div
                    class="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-cyan-400/25 bg-cyan-500/[0.07] px-3 py-2"
                  >
                    <span class="sm-mono text-slate-200">
                      127.0.0.1:16443 → 10.24.0.10:6443 (k8s-apiserver)
                    </span>
                    <span class="sm-mono text-[11px] text-cyan-300">Ed25519 Ticket Verified</span>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </section>
  </div>
</template>
