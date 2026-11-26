<script setup lang="ts">
import { computed, ref } from 'vue'
import { Lock, Network, Radar, Route, ShieldCheck, Zap } from 'lucide-vue-next'

type TopologyMode = 'cone' | 'symmetric' | 'relay'

interface ModeMeta {
  id: TopologyMode
  buttonLabel: string
  badge: string
  rtt: string
  protocol: string
  natStrategy: string
  securityBoundary: string
  summary: string
  accentTone: 'emerald' | 'cyan' | 'amber'
}

const activeMode = ref<TopologyMode>('cone')

const modes: ModeMeta[] = [
  {
    id: 'cone',
    buttonLabel: 'Easy Cone 直连 (1.6 ms · 原生 QUIC)',
    badge: 'UDP 单端口复用 · P2P 满速吞吐',
    rtt: '1.6 ms',
    protocol: 'QUIC v1 / UDP 单端口多路分流',
    natStrategy: 'STUN :3478/:3479 识别锥形映射，两端直接握手建连',
    securityBoundary: 'Ed25519 双向节点验签 + TLS 1.3 会话密钥直连',
    summary:
      '当任一端处于全锥形或受限锥形 NAT 时，sshmon-netd 通过单 UDP 端口完成外网地址映射交换，直接建立端到端原生 QUIC 隧道，彻底绕开中心服务器带宽限制。',
    accentTone: 'emerald',
  },
  {
    id: 'symmetric',
    buttonLabel: '对称 NAT 步长预测打洞 (3.2 ms · 端口步长碰撞)',
    badge: '双端口 Δp 采样 + 生日悖论探测',
    rtt: '3.2 ms',
    protocol: '0ms 中继抢通 → 预测窗口碰撞热切 QUIC',
    natStrategy: '对比 :3478 与 :3479 映射差值 Δp，并发探测预测端口窗口',
    securityBoundary: '握手包携带一次性防重放挑战签名，零伪造注入',
    summary:
      '面对运营商大内网 CGNAT 或企业级对称 NAT，双端口 STUN 精确测算端口递增步长 Δp，配合生日悖论小窗口并发碰撞打洞；首帧由中继 0ms 抢通，打洞成功后无感热切至直连。',
    accentTone: 'cyan',
  },
  {
    id: 'relay',
    buttonLabel: '443 零知识密文中继 (18.4 ms · Ed25519 端到端加密)',
    badge: '穿透严格 UDP 防火墙 · 盲密文转发',
    rtt: '18.4 ms',
    protocol: 'WebSocket over TLS 1.3 (:443 /relay)',
    natStrategy: '企业网阻断全部 UDP 时，自动回退 HTTPS 443 可信端口',
    securityBoundary: '中继服务端不持有节点私钥，仅转发 AEAD 端到端盲密文',
    summary:
      '在酒店、园区网或严格阻断 UDP 的隔离网络下，流量平滑伪装入标准 TLS 443 /relay 信道。所有监控流、PTY 终端与内网 TCP 载荷均在源端完成端到端加密，协调服务器零明文可见。',
    accentTone: 'amber',
  },
]

const currentMeta = computed<ModeMeta>(
  () => modes.find((m) => m.id === activeMode.value) ?? modes[0]!,
)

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
</script>

<template>
  <section id="topology" class="sm-reveal relative py-20 sm:py-28">
    <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8">
      <!-- Section Heading -->
      <div class="mx-auto max-w-3xl text-center">
        <div
          class="mb-3 inline-flex items-center gap-2 rounded-full border border-cyan-400/25 bg-cyan-500/10 px-3 py-1 text-xs font-medium text-cyan-300"
        >
          <Radar class="size-3.5" />
          <span>双端口 STUN 步长探测 · QUIC P2P 网格拓扑</span>
        </div>
        <h2 class="text-2xl font-bold tracking-tight text-white sm:text-4xl">
          跨越运营商 CGNAT 与企业防火墙的自愈穿透引擎
        </h2>
        <p class="mt-3.5 text-sm leading-relaxed text-slate-400 sm:text-base">
          切换下方三种真实网络工况，实时观察数据包如何在客户端、双端口 STUN（<span
            class="sm-mono text-slate-200"
            >:3478 / :3479</span
          >）与远端内网子网之间动态重路由。
        </p>
      </div>

      <!-- Topology Card -->
      <div
        class="sm-spotlight-card mt-10 p-4 sm:p-7"
        @pointermove="handleSpotlightMove"
        @pointerleave="handleSpotlightLeave"
      >
        <!-- Interactive Mode Buttons -->
        <div
          role="tablist"
          aria-label="NAT 穿透与中继路由模式切换"
          class="flex flex-wrap items-center justify-center gap-2.5 border-b border-white/[0.07] pb-5"
        >
          <button
            v-for="mode in modes"
            :key="mode.id"
            type="button"
            role="tab"
            :aria-selected="activeMode === mode.id"
            class="sm-mono inline-flex items-center gap-2 rounded-xl border px-3.5 py-2.5 text-xs font-medium transition-all duration-200 sm:text-[13px]"
            :class="
              activeMode === mode.id
                ? mode.accentTone === 'emerald'
                  ? 'border-emerald-400/50 bg-emerald-500/16 text-emerald-200 shadow-[0_0_28px_-8px_rgba(16,185,129,0.55)]'
                  : mode.accentTone === 'cyan'
                    ? 'border-cyan-400/50 bg-cyan-500/16 text-cyan-200 shadow-[0_0_28px_-8px_rgba(34,211,238,0.55)]'
                    : 'border-amber-400/50 bg-amber-500/16 text-amber-200 shadow-[0_0_28px_-8px_rgba(251,191,36,0.5)]'
                : 'border-white/[0.08] bg-white/[0.025] text-slate-400 hover:border-white/20 hover:text-slate-200'
            "
            @click="activeMode = mode.id"
          >
            <span
              class="size-2 rounded-full"
              :class="
                activeMode === mode.id
                  ? mode.accentTone === 'emerald'
                    ? 'bg-emerald-400'
                    : mode.accentTone === 'cyan'
                      ? 'bg-cyan-400'
                      : 'bg-amber-400'
                  : 'bg-slate-600'
              "
            />
            <span>{{ mode.buttonLabel }}</span>
          </button>
        </div>

        <!-- Animated SVG Packet-Beam Schematic -->
        <div
          class="mt-6 overflow-x-auto rounded-2xl border border-white/[0.06] bg-[#05070b]/95 p-3 sm:p-5"
        >
          <svg
            viewBox="0 0 1040 400"
            class="mx-auto h-auto min-w-[740px] w-full select-none"
            role="img"
            :aria-label="`当前穿透拓扑模式：${currentMeta.buttonLabel}`"
          >
            <defs>
              <linearGradient id="smBeamEmerald" x1="0" y1="0" x2="1" y2="0">
                <stop offset="0%" stop-color="#34d399" />
                <stop offset="50%" stop-color="#10b981" />
                <stop offset="100%" stop-color="#22d3ee" />
              </linearGradient>
              <linearGradient id="smBeamCyan" x1="0" y1="0" x2="1" y2="0">
                <stop offset="0%" stop-color="#22d3ee" />
                <stop offset="50%" stop-color="#34d399" />
                <stop offset="100%" stop-color="#22d3ee" />
              </linearGradient>
              <linearGradient id="smBeamAmber" x1="0" y1="0" x2="1" y2="0">
                <stop offset="0%" stop-color="#fbbf24" />
                <stop offset="50%" stop-color="#34d399" />
                <stop offset="100%" stop-color="#fbbf24" />
              </linearGradient>
              <filter id="smSvgGlow" x="-20%" y="-20%" width="140%" height="140%">
                <feGaussianBlur stdDeviation="3.5" result="blur" />
                <feMerge>
                  <feMergeNode in="blur" />
                  <feMergeNode in="SourceGraphic" />
                </feMerge>
              </filter>
            </defs>

            <!-- Subtle Background Coordinate Guides -->
            <g stroke="rgba(255,255,255,0.035)" stroke-width="1">
              <line x1="255" y1="24" x2="255" y2="376" stroke-dasharray="4 4" />
              <line x1="520" y1="24" x2="520" y2="376" stroke-dasharray="4 4" />
              <line x1="785" y1="24" x2="785" y2="376" stroke-dasharray="4 4" />
            </g>

            <!-- ============ CLIENT -> CLIENT EDGE LINKS ============ -->
            <g stroke="rgba(148,163,184,0.28)" stroke-width="1.5" fill="none">
              <path d="M 185 95 C 220 95, 225 198, 255 198" />
              <path d="M 185 198 L 255 198" />
              <path d="M 185 302 C 220 302, 225 198, 255 198" />
            </g>
            <g stroke="#34d399" stroke-width="1.8" fill="none" class="sm-beam-medium">
              <path d="M 185 95 C 220 95, 225 198, 255 198" />
              <path d="M 185 198 L 255 198" />
              <path d="M 185 302 C 220 302, 225 198, 255 198" />
            </g>

            <!-- ============ TOP PATH: DUAL-PORT STUN (:3478 / :3479) ============ -->
            <g fill="none">
              <!-- Base STUN Lines -->
              <path
                d="M 255 198 C 310 115, 365 72, 415 72"
                :stroke="activeMode === 'symmetric' ? 'rgba(34,211,238,0.45)' : 'rgba(148,163,184,0.2)'"
                stroke-width="1.6"
                stroke-dasharray="4 4"
              />
              <path
                d="M 785 198 C 730 115, 675 72, 625 72"
                :stroke="activeMode === 'symmetric' ? 'rgba(34,211,238,0.45)' : 'rgba(148,163,184,0.2)'"
                stroke-width="1.6"
                stroke-dasharray="4 4"
              />
              <!-- Second STUN Port (:3479) Step Delta Probe Arcs -->
              <path
                v-if="activeMode === 'symmetric'"
                d="M 255 198 C 325 140, 375 94, 415 94"
                stroke="#fbbf24"
                stroke-width="2"
                class="sm-beam-fast"
              />
              <path
                v-if="activeMode === 'symmetric'"
                d="M 785 198 C 715 140, 665 94, 625 94"
                stroke="#fbbf24"
                stroke-width="2"
                class="sm-beam-return"
              />
              <!-- Active STUN Discovery Beams -->
              <path
                v-if="activeMode !== 'relay'"
                d="M 255 198 C 310 115, 365 72, 415 72"
                stroke="#22d3ee"
                :stroke-width="activeMode === 'symmetric' ? 2.4 : 1.7"
                class="sm-beam-medium"
              />
              <path
                v-if="activeMode !== 'relay'"
                d="M 785 198 C 730 115, 675 72, 625 72"
                stroke="#22d3ee"
                :stroke-width="activeMode === 'symmetric' ? 2.4 : 1.7"
                class="sm-beam-return"
              />
            </g>

            <!-- ============ MIDDLE PATH: DIRECT QUIC / STEP COLLISION ============ -->
            <!-- Base Middle Track -->
            <line
              x1="255"
              y1="198"
              x2="785"
              y2="198"
              :stroke="
                activeMode === 'cone'
                  ? 'rgba(16,185,129,0.28)'
                  : activeMode === 'symmetric'
                    ? 'rgba(34,211,238,0.26)'
                    : 'rgba(244,63,94,0.22)'
              "
              :stroke-width="activeMode === 'relay' ? 1.5 : 3"
              :stroke-dasharray="activeMode === 'relay' ? '6 6' : undefined"
            />

            <!-- Active Easy Cone Direct QUIC Beam -->
            <g v-if="activeMode === 'cone'" filter="url(#smSvgGlow)">
              <line
                x1="255"
                y1="195"
                x2="785"
                y2="195"
                stroke="url(#smBeamEmerald)"
                stroke-width="3.4"
                stroke-linecap="round"
                class="sm-beam-fast"
              />
              <line
                x1="255"
                y1="202"
                x2="785"
                y2="202"
                stroke="#22d3ee"
                stroke-width="2.2"
                stroke-linecap="round"
                class="sm-beam-return"
              />
            </g>

            <!-- Active Symmetric NAT Multi-Port Prediction Fan & Collision -->
            <g v-if="activeMode === 'symmetric'">
              <path
                d="M 255 198 Q 385 168, 520 198 T 785 198"
                fill="none"
                stroke="rgba(34,211,238,0.35)"
                stroke-width="1.4"
                stroke-dasharray="4 4"
              />
              <path
                d="M 255 198 Q 385 228, 520 198 T 785 198"
                fill="none"
                stroke="rgba(251,191,36,0.35)"
                stroke-width="1.4"
                stroke-dasharray="4 4"
              />
              <g filter="url(#smSvgGlow)">
                <line
                  x1="255"
                  y1="198"
                  x2="785"
                  y2="198"
                  stroke="url(#smBeamCyan)"
                  stroke-width="3.2"
                  stroke-linecap="round"
                  class="sm-beam-fast"
                />
                <circle cx="520" cy="198" r="16" fill="rgba(34,211,238,0.22)" class="sm-pulse-ring" />
                <circle cx="520" cy="198" r="6" fill="#34d399" />
              </g>
            </g>

            <!-- Middle Badge Overlay -->
            <g v-if="activeMode === 'cone'" transform="translate(392, 162)">
              <rect
                width="256"
                height="26"
                rx="8"
                fill="#071510"
                stroke="rgba(52,211,153,0.45)"
              />
              <text
                x="128"
                y="17"
                text-anchor="middle"
                fill="#6ee7b7"
                font-size="11"
                font-family="var(--font-mono)"
              >
                原生 QUIC 直连隧道 · RTT 1.6 ms
              </text>
            </g>

            <g v-if="activeMode === 'symmetric'" transform="translate(370, 154)">
              <rect
                width="300"
                height="26"
                rx="8"
                fill="#07131a"
                stroke="rgba(34,211,238,0.5)"
              />
              <text
                x="150"
                y="17"
                text-anchor="middle"
                fill="#67e8f9"
                font-size="11"
                font-family="var(--font-mono)"
              >
                步长预测 Δp=+4 · [:49204 ↔ :61088] 碰撞贯通
              </text>
            </g>

            <g v-if="activeMode === 'relay'" transform="translate(392, 185)">
              <rect
                width="256"
                height="26"
                rx="8"
                fill="#190b10"
                stroke="rgba(251,113,133,0.4)"
              />
              <text
                x="128"
                y="17"
                text-anchor="middle"
                fill="#fda4af"
                font-size="11"
                font-family="var(--font-mono)"
              >
                企业防火墙阻断 UDP · 自动切入 443 中继
              </text>
            </g>

            <!-- ============ BOTTOM PATH: 443 ZERO-KNOWLEDGE RELAY ============ -->
            <g fill="none">
              <path
                d="M 255 198 C 310 285, 365 330, 405 330"
                :stroke="activeMode === 'relay' ? 'rgba(251,191,36,0.36)' : 'rgba(148,163,184,0.14)'"
                :stroke-width="activeMode === 'relay' ? 3 : 1.4"
                :stroke-dasharray="activeMode === 'relay' ? undefined : '4 5'"
              />
              <path
                d="M 635 330 C 675 330, 730 285, 785 198"
                :stroke="activeMode === 'relay' ? 'rgba(251,191,36,0.36)' : 'rgba(148,163,184,0.14)'"
                :stroke-width="activeMode === 'relay' ? 3 : 1.4"
                :stroke-dasharray="activeMode === 'relay' ? undefined : '4 5'"
              />

              <g v-if="activeMode === 'relay'" filter="url(#smSvgGlow)">
                <path
                  d="M 255 198 C 310 285, 365 330, 405 330"
                  stroke="url(#smBeamAmber)"
                  stroke-width="3.2"
                  stroke-linecap="round"
                  class="sm-beam-fast"
                />
                <path
                  d="M 635 330 C 675 330, 730 285, 785 198"
                  stroke="url(#smBeamAmber)"
                  stroke-width="3.2"
                  stroke-linecap="round"
                  class="sm-beam-fast"
                />
              </g>
            </g>

            <!-- ============ SERVER GATEWAY -> INTRANET CIDR SUBNETS ============ -->
            <g stroke="rgba(52,211,153,0.28)" stroke-width="1.8" fill="none">
              <path d="M 785 198 C 820 198, 825 112, 855 112" />
              <path d="M 785 198 C 820 198, 825 288, 855 288" />
            </g>
            <g stroke="#34d399" stroke-width="2.2" fill="none" class="sm-beam-fast">
              <path d="M 785 198 C 820 198, 825 112, 855 112" />
              <path d="M 785 198 C 820 198, 825 288, 855 288" />
            </g>

            <!-- ============ LEFT CLIENT CARDS ============ -->
            <!-- macOS -->
            <g transform="translate(22, 66)">
              <rect
                width="163"
                height="58"
                rx="12"
                fill="#0c1018"
                stroke="rgba(52,211,153,0.32)"
              />
              <circle cx="18" cy="22" r="4" fill="#34d399" />
              <text x="29" y="26" fill="#f8fafc" font-size="12" font-weight="600">
                macOS 悬浮监控坞
              </text>
              <text x="16" y="44" fill="#94a3b8" font-size="10.5" font-family="var(--font-mono)">
                NSPanel · UDP :51820
              </text>
            </g>

            <!-- iPhone -->
            <g transform="translate(22, 169)">
              <rect
                width="163"
                height="58"
                rx="12"
                fill="#0c1018"
                stroke="rgba(34,211,238,0.3)"
              />
              <circle cx="18" cy="22" r="4" fill="#22d3ee" />
              <text x="29" y="26" fill="#f8fafc" font-size="12" font-weight="600">
                iPhone 随身巡检
              </text>
              <text x="16" y="44" fill="#94a3b8" font-size="10.5" font-family="var(--font-mono)">
                5G CGNAT · Passkey
              </text>
            </g>

            <!-- Apple Watch -->
            <g transform="translate(22, 272)">
              <rect
                width="163"
                height="58"
                rx="12"
                fill="#0c1018"
                stroke="rgba(255,255,255,0.14)"
              />
              <circle cx="18" cy="22" r="4" fill="#34d399" />
              <text x="29" y="26" fill="#f8fafc" font-size="12" font-weight="600">
                Apple Watch 表盘
              </text>
              <text x="16" y="44" fill="#94a3b8" font-size="10.5" font-family="var(--font-mono)">
                smw_ 只读令牌直连
              </text>
            </g>

            <!-- Client Hub Junction -->
            <g transform="translate(255, 198)">
              <circle r="14" fill="#0b1318" stroke="#34d399" stroke-width="2" />
              <circle r="5" fill="#34d399" />
            </g>

            <!-- ============ CENTER TOP: DUAL-PORT STUN NODE ============ -->
            <g transform="translate(415, 38)">
              <rect
                width="210"
                height="72"
                rx="14"
                fill="#0b1019"
                :stroke="
                  activeMode === 'symmetric'
                    ? 'rgba(34,211,238,0.62)'
                    : 'rgba(255,255,255,0.14)'
                "
                stroke-width="1.4"
              />
              <text x="105" y="25" text-anchor="middle" fill="#f8fafc" font-size="12.5" font-weight="600">
                双端口 STUN 协调核
              </text>
              <text
                x="105"
                y="45"
                text-anchor="middle"
                fill="#67e8f9"
                font-size="11"
                font-family="var(--font-mono)"
              >
                UDP :3478 + :3479 · /ws/signal
              </text>
              <text
                x="105"
                y="61"
                text-anchor="middle"
                fill="#94a3b8"
                font-size="10"
                font-family="var(--font-mono)"
              >
                {{ activeMode === 'symmetric' ? '正在计算外网步长 Δp 并广播窗口' : '端点发现与公钥信令握手' }}
              </text>
            </g>

            <!-- ============ CENTER BOTTOM: 443 ZERO-KNOWLEDGE RELAY ============ -->
            <g transform="translate(405, 294)">
              <rect
                width="230"
                height="72"
                rx="14"
                :fill="activeMode === 'relay' ? '#161209' : '#0b0f16'"
                :stroke="
                  activeMode === 'relay'
                    ? 'rgba(251,191,36,0.65)'
                    : 'rgba(255,255,255,0.11)'
                "
                stroke-width="1.4"
              />
              <text
                x="115"
                y="25"
                text-anchor="middle"
                :fill="activeMode === 'relay' ? '#fef3c7' : '#cbd5e1'"
                font-size="12.5"
                font-weight="600"
              >
                TLS :443 零知识密文中继
              </text>
              <text
                x="115"
                y="45"
                text-anchor="middle"
                :fill="activeMode === 'relay' ? '#fbbf24' : '#64748b'"
                font-size="11"
                font-family="var(--font-mono)"
              >
                Ed25519 验签 · AEAD 端到端加密
              </text>
              <text
                x="115"
                y="61"
                text-anchor="middle"
                fill="#94a3b8"
                font-size="10"
                font-family="var(--font-mono)"
              >
                {{ activeMode === 'relay' ? '活跃转发盲密文 · 服务端无解密密钥' : '0ms 抢通与受限网络热备兜底' }}
              </text>
            </g>

            <!-- ============ RIGHT GATEWAY & CIDR SUBNETS ============ -->
            <!-- Target Gateway Junction -->
            <g transform="translate(785, 198)">
              <circle r="14" fill="#0b1318" stroke="#34d399" stroke-width="2" />
              <circle r="5" fill="#34d399" />
            </g>

            <!-- Top Right: Linux Node -->
            <g transform="translate(855, 76)">
              <rect
                width="165"
                height="72"
                rx="12"
                fill="#0c1119"
                stroke="rgba(52,211,153,0.4)"
              />
              <text x="14" y="25" fill="#f8fafc" font-size="12" font-weight="600">
                Linux 目标主机群
              </text>
              <text x="14" y="44" fill="#6ee7b7" font-size="10.5" font-family="var(--font-mono)">
                SM2 指标流 + 原生 PTY
              </text>
              <text x="14" y="60" fill="#94a3b8" font-size="10" font-family="var(--font-mono)">
                免暴露公网 22 端口
              </text>
            </g>

            <!-- Bottom Right: Intranet CIDR Subnet -->
            <g transform="translate(855, 252)">
              <rect
                width="165"
                height="76"
                rx="12"
                fill="#0c1119"
                stroke="rgba(34,211,238,0.38)"
              />
              <text x="14" y="24" fill="#f8fafc" font-size="12" font-weight="600">
                内网 CIDR 路由子网
              </text>
              <text x="14" y="43" fill="#67e8f9" font-size="10.5" font-family="var(--font-mono)">
                10.24.0.0/16 受控拨号
              </text>
              <text x="14" y="61" fill="#fbbf24" font-size="10" font-family="var(--font-mono)">
                硬阻断 127.0.0.0/8 回环
              </text>
            </g>
          </svg>
        </div>

        <!-- Dynamic Mode Explanation + 4 Telemetry Readouts -->
        <p class="mt-5 text-xs leading-relaxed text-slate-300 sm:text-sm">
          {{ currentMeta.summary }}
        </p>

        <div class="mt-5 grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
          <div class="rounded-xl border border-white/[0.07] bg-white/[0.02] p-3.5">
            <div class="flex items-center gap-1.5 text-xs text-slate-400">
              <Zap class="size-3.5 text-emerald-400" />
              <span>端到端链路 RTT</span>
            </div>
            <div
              class="sm-mono mt-1.5 text-xl font-bold"
              :class="
                currentMeta.accentTone === 'emerald'
                  ? 'text-emerald-300'
                  : currentMeta.accentTone === 'cyan'
                    ? 'text-cyan-300'
                    : 'text-amber-300'
              "
            >
              {{ currentMeta.rtt }}
            </div>
            <div class="mt-1 text-[11px] text-slate-500">{{ currentMeta.badge }}</div>
          </div>

          <div class="rounded-xl border border-white/[0.07] bg-white/[0.02] p-3.5">
            <div class="flex items-center gap-1.5 text-xs text-slate-400">
              <Network class="size-3.5 text-cyan-400" />
              <span>传输协议栈</span>
            </div>
            <div class="sm-mono mt-1.5 text-xs font-semibold leading-snug text-slate-100 sm:text-sm">
              {{ currentMeta.protocol }}
            </div>
          </div>

          <div class="rounded-xl border border-white/[0.07] bg-white/[0.02] p-3.5">
            <div class="flex items-center gap-1.5 text-xs text-slate-400">
              <Route class="size-3.5 text-emerald-400" />
              <span>NAT 穿透与调度策略</span>
            </div>
            <div class="mt-1.5 text-xs leading-snug text-slate-200">
              {{ currentMeta.natStrategy }}
            </div>
          </div>

          <div class="rounded-xl border border-white/[0.07] bg-white/[0.02] p-3.5">
            <div class="flex items-center gap-1.5 text-xs text-slate-400">
              <Lock class="size-3.5 text-amber-300" />
              <span>零信任密码学边界</span>
            </div>
            <div class="mt-1.5 flex items-start gap-1.5 text-xs leading-snug text-slate-200">
              <ShieldCheck class="mt-0.5 size-3.5 shrink-0 text-emerald-400" />
              <span>{{ currentMeta.securityBoundary }}</span>
            </div>
          </div>
        </div>
      </div>
    </div>
  </section>
</template>
