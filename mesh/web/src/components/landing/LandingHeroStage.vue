<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, reactive, ref, watch } from 'vue'
import { useRouter } from 'vue-router'
import {
  Activity,
  ArrowRight,
  Boxes,
  ChevronRight,
  Cpu,
  HardDrive,
  Layers,
  Minimize2,
  Pause,
  Play,
  ShieldCheck,
  Sparkles,
  SquareTerminal,
  Terminal,
  Thermometer,
  Wifi,
  Zap,
} from 'lucide-vue-next'
import { useAuthStore } from '@/stores/auth'

type StageMode = 'dock' | 'capsule' | 'terminal'

interface ContainerStat {
  name: string
  image: string
  cpu: string
  mem: string
  status: 'running' | 'busy'
}

interface SimulatedHost {
  id: string
  name: string
  region: string
  os: string
  spec: string
  kernel: string
  uptime: string
  loadAvg: string
  nic: string
  mount: string
  tunnelLabel: string
  rttMs: number
  status: 'healthy' | 'high'
  cpu: number
  mem: number
  memUsedGiB: number
  memTotalGiB: number
  tempC: number
  diskPct: number
  diskUsed: string
  diskTotal: string
  ioReadMB: number
  ioWriteMB: number
  netUpMB: number
  netDownMB: number
  cpuSeries: number[]
  memSeries: number[]
  netUpSeries: number[]
  netDownSeries: number[]
  containers: ContainerStat[]
}

interface TerminalEntry {
  id: number
  hostName: string
  command: string
  lines: Array<{ text: string; tone?: 'default' | 'emerald' | 'cyan' | 'amber' | 'muted' }>
}

const router = useRouter()
const auth = useAuthStore()

const stageMode = ref<StageMode>('dock')
const activeHostId = ref<string>('prod-tokyo-01')
const capsuleHovered = ref(false)
const capsuleAutoPlay = ref(true)
const terminalFocused = ref(false)
const commandInput = ref('')
const commandHistory = ref<string[]>(['uname -a && uptime', 'docker stats --no-stream', 'htop'])
const historyCursor = ref(-1)

const stageShellRef = ref<HTMLElement | null>(null)
const terminalScrollRef = ref<HTMLElement | null>(null)
const terminalInputRef = ref<HTMLInputElement | null>(null)
const prefersReducedMotion = ref(false)

const hosts = reactive<SimulatedHost[]>([
  {
    id: 'prod-tokyo-01',
    name: 'prod-tokyo-01',
    region: 'ap-northeast · 东京可用区 A',
    os: 'Debian 12.8 Bookworm',
    spec: '16 vCPU · 32 GiB ECC',
    kernel: 'Linux prod-tokyo-01 6.1.0-27-amd64 #1 SMP PREEMPT_DYNAMIC x86_64 GNU/Linux',
    uptime: '142 days, 18:42',
    loadAvg: '1.48, 1.32, 1.19',
    nic: 'ens5',
    mount: '/data',
    tunnelLabel: 'Easy Cone · 原生 QUIC',
    rttMs: 1.6,
    status: 'healthy',
    cpu: 24.8,
    mem: 61.4,
    memUsedGiB: 19.6,
    memTotalGiB: 32,
    tempC: 48,
    diskPct: 64,
    diskUsed: '640 GiB',
    diskTotal: '1.0 TiB',
    ioReadMB: 18.4,
    ioWriteMB: 31.2,
    netUpMB: 14.6,
    netDownMB: 28.9,
    cpuSeries: [21, 24, 23, 27, 25, 22, 26, 29, 25, 24, 28, 26, 23, 25, 27, 24, 22, 26, 25, 24.8],
    memSeries: [60, 60.4, 60.8, 61.1, 61.0, 61.2, 61.5, 61.3, 61.4, 61.6, 61.2, 61.3, 61.5, 61.4, 61.3, 61.5, 61.4, 61.3, 61.4, 61.4],
    netUpSeries: [11, 13, 15, 12, 18, 16, 14, 15, 19, 17, 13, 15, 16, 14, 18, 15, 13, 16, 15, 14.6],
    netDownSeries: [22, 26, 25, 31, 28, 24, 29, 34, 30, 27, 25, 32, 29, 26, 30, 28, 27, 31, 29, 28.9],
    containers: [
      { name: 'mesh-api-go', image: 'sshmon/server:v0.7', cpu: '6.4%', mem: '312 MiB', status: 'running' },
      { name: 'envoy-edge-tls', image: 'envoyproxy/envoy:v1.31', cpu: '8.2%', mem: '540 MiB', status: 'running' },
      { name: 'postgres-16-wal', image: 'postgres:16-alpine', cpu: '5.1%', mem: '8.4 GiB', status: 'running' },
      { name: 'redis-cluster-01', image: 'redis:7.4-alpine', cpu: '1.9%', mem: '1.8 GiB', status: 'running' },
    ],
  },
  {
    id: 'gpu-a100-cluster',
    name: 'gpu-a100-cluster',
    region: 'us-west · 硅谷算力节点',
    os: 'Ubuntu 24.04.1 LTS',
    spec: '64 C · 512 GiB · 4×A100',
    kernel: 'Linux gpu-a100-cluster 6.8.0-48-generic #48-Ubuntu SMP PREEMPT_DYNAMIC x86_64 GNU/Linux',
    uptime: '68 days, 09:15',
    loadAvg: '42.80, 39.65, 38.10',
    nic: 'mlx5_0',
    mount: '/nvme-models',
    tunnelLabel: 'QUIC 直连 · 多路复用',
    rttMs: 2.8,
    status: 'high',
    cpu: 84.6,
    mem: 78.2,
    memUsedGiB: 400.4,
    memTotalGiB: 512,
    tempC: 72,
    diskPct: 81,
    diskUsed: '3.24 TiB',
    diskTotal: '4.0 TiB',
    ioReadMB: 412.0,
    ioWriteMB: 128.5,
    netUpMB: 64.2,
    netDownMB: 92.8,
    cpuSeries: [76, 79, 82, 85, 84, 88, 86, 83, 87, 89, 85, 82, 84, 88, 86, 85, 87, 83, 85, 84.6],
    memSeries: [76, 76.5, 77, 77.2, 77.8, 78.0, 78.1, 77.9, 78.3, 78.5, 78.2, 78.0, 78.4, 78.3, 78.1, 78.2, 78.4, 78.3, 78.2, 78.2],
    netUpSeries: [52, 58, 61, 67, 63, 71, 68, 59, 65, 70, 62, 64, 69, 66, 60, 63, 68, 65, 63, 64.2],
    netDownSeries: [78, 84, 91, 96, 88, 94, 99, 87, 92, 97, 90, 86, 95, 93, 89, 91, 96, 94, 91, 92.8],
    containers: [
      { name: 'vllm-qwen2.5-72b', image: 'vllm/vllm-openai:v0.6', cpu: '58.4%', mem: '248.0 GiB', status: 'busy' },
      { name: 'triton-reranker', image: 'nvcr.io/nvidia/triton:24.09', cpu: '16.8%', mem: '64.2 GiB', status: 'busy' },
      { name: 'ray-head-scheduler', image: 'rayproject/ray:2.38', cpu: '5.6%', mem: '24.5 GiB', status: 'running' },
      { name: 'dcgm-exporter', image: 'nvcr.io/nvidia/k8s/dcgm:3.3', cpu: '1.2%', mem: '420 MiB', status: 'running' },
    ],
  },
  {
    id: 'hk-edge-gw',
    name: 'hk-edge-gw',
    region: 'ap-east · 香港 BGP 边界网关',
    os: 'Alpine Linux 3.20',
    spec: '8 vCPU · 16 GiB · 10GbE',
    kernel: 'Linux hk-edge-gw 6.6.58-0-virt #1-Alpine SMP PREEMPT_DYNAMIC x86_64 Linux',
    uptime: '219 days, 04:51',
    loadAvg: '2.14, 2.05, 1.92',
    nic: 'eth0',
    mount: '/',
    tunnelLabel: 'Easy Cone · 极速穿透',
    rttMs: 1.4,
    status: 'healthy',
    cpu: 36.4,
    mem: 43.8,
    memUsedGiB: 7.0,
    memTotalGiB: 16,
    tempC: 51,
    diskPct: 42,
    diskUsed: '84 GiB',
    diskTotal: '200 GiB',
    ioReadMB: 6.2,
    ioWriteMB: 14.8,
    netUpMB: 48.5,
    netDownMB: 56.2,
    cpuSeries: [32, 35, 38, 34, 36, 41, 39, 35, 37, 40, 36, 33, 38, 37, 35, 39, 36, 34, 37, 36.4],
    memSeries: [43, 43.2, 43.5, 43.4, 43.8, 44.0, 43.7, 43.6, 43.9, 43.8, 43.7, 43.9, 44.1, 43.8, 43.6, 43.7, 43.9, 43.8, 43.7, 43.8],
    netUpSeries: [41, 45, 52, 48, 44, 53, 50, 46, 49, 55, 47, 43, 51, 49, 45, 48, 52, 47, 49, 48.5],
    netDownSeries: [49, 54, 60, 55, 52, 62, 58, 53, 57, 63, 54, 51, 59, 56, 52, 55, 61, 57, 55, 56.2],
    containers: [
      { name: 'sshmon-netd-connector', image: 'sshmon/netd:v0.7', cpu: '9.1%', mem: '96 MiB', status: 'running' },
      { name: 'quic-ingress-router', image: 'caddy:2.8-alpine', cpu: '14.6%', mem: '428 MiB', status: 'running' },
      { name: 'coredns-split-horizon', image: 'coredns/coredns:1.11', cpu: '3.8%', mem: '112 MiB', status: 'running' },
      { name: 'promtail-audit', image: 'grafana/promtail:3.2', cpu: '2.4%', mem: '184 MiB', status: 'running' },
    ],
  },
  {
    id: 'homelab-nas',
    name: 'homelab-nas',
    region: 'cn-shanghai · 家宽 CGNAT 内网',
    os: 'TrueNAS Scale 24.10',
    spec: '12 C · 64 GiB · RAIDZ2',
    kernel: 'Linux homelab-nas 6.6.44-production+truenas #1 SMP PREEMPT_DYNAMIC x86_64 GNU/Linux',
    uptime: '94 days, 22:07',
    loadAvg: '0.92, 1.08, 1.15',
    nic: 'enp4s0',
    mount: '/mnt/tank',
    tunnelLabel: '对称 NAT 步长打洞',
    rttMs: 3.2,
    status: 'high',
    cpu: 16.2,
    mem: 72.5,
    memUsedGiB: 46.4,
    memTotalGiB: 64,
    tempC: 44,
    diskPct: 89,
    diskUsed: '28.5 TiB',
    diskTotal: '32.0 TiB',
    ioReadMB: 84.6,
    ioWriteMB: 62.1,
    netUpMB: 8.4,
    netDownMB: 19.7,
    cpuSeries: [14, 15, 18, 16, 13, 17, 19, 15, 14, 16, 18, 15, 14, 17, 16, 15, 18, 16, 15, 16.2],
    memSeries: [71.8, 72.0, 72.1, 72.3, 72.2, 72.4, 72.5, 72.4, 72.6, 72.5, 72.3, 72.4, 72.5, 72.6, 72.5, 72.4, 72.5, 72.6, 72.5, 72.5],
    netUpSeries: [6, 8, 9, 7, 11, 8, 7, 9, 10, 8, 6, 9, 8, 7, 10, 8, 9, 7, 8, 8.4],
    netDownSeries: [14, 18, 22, 19, 16, 24, 21, 17, 20, 23, 18, 15, 21, 19, 17, 20, 22, 18, 19, 19.7],
    containers: [
      { name: 'immich-ml-cuda', image: 'ghcr.io/immich-app/immich:v1.118', cpu: '6.8%', mem: '6.2 GiB', status: 'running' },
      { name: 'jellyfin-qsv', image: 'jellyfin/jellyfin:10.10', cpu: '4.2%', mem: '3.1 GiB', status: 'running' },
      { name: 'minio-s3-vault', image: 'quay.io/minio/minio:RELEASE', cpu: '2.1%', mem: '2.4 GiB', status: 'running' },
      { name: 'zfs-scrub-watcher', image: 'alpine:3.20', cpu: '0.8%', mem: '48 MiB', status: 'running' },
    ],
  },
])

const activeHost = computed<SimulatedHost>(
  () => hosts.find((h) => h.id === activeHostId.value) ?? hosts[0]!,
)

const activeHostIndex = computed(() =>
  Math.max(
    0,
    hosts.findIndex((h) => h.id === activeHostId.value),
  ),
)

const presetCommands = [
  { label: 'htop', cmd: 'htop' },
  { label: 'docker stats --no-stream', cmd: 'docker stats --no-stream' },
  { label: 'uname -a && uptime', cmd: 'uname -a && uptime' },
  { label: 'df -hT -x tmpfs', cmd: 'df -hT -x tmpfs' },
]

let nextEntryId = 1
const terminalEntries = ref<TerminalEntry[]>([])

function buildCommandOutput(
  host: SimulatedHost,
  rawCmd: string,
): Array<{ text: string; tone?: 'default' | 'emerald' | 'cyan' | 'amber' | 'muted' }> {
  const cmd = rawCmd.trim()
  if (cmd === 'htop' || cmd === 'top') {
    const cpuFilled = Math.max(2, Math.min(24, Math.round((host.cpu / 100) * 24)))
    const memFilled = Math.max(2, Math.min(24, Math.round((host.mem / 100) * 24)))
    const cpuBar = `${'|'.repeat(cpuFilled)}${'·'.repeat(24 - cpuFilled)}`
    const memBar = `${'|'.repeat(memFilled)}${'·'.repeat(24 - memFilled)}`
    return [
      {
        text: `  CPU [${cpuBar} ${host.cpu.toFixed(1)}%]   Tasks: 148, 312 thr; 2 running`,
        tone: host.cpu > 75 ? 'amber' : 'emerald',
      },
      {
        text: `  Mem [${memBar} ${host.memUsedGiB.toFixed(1)}G/${host.memTotalGiB}G]  Load average: ${host.loadAvg}`,
        tone: 'cyan',
      },
      {
        text: `  Swp [|······················· 0.12G/8.0G]   Uptime: ${host.uptime} · Temp: ${host.tempC}°C`,
        tone: 'muted',
      },
      {
        text: '  PID USER      PRI  NI  VIRT   RES   SHR S  CPU%  MEM%   TIME+  COMMAND',
        tone: 'muted',
      },
      ...host.containers.slice(0, 3).map((c, idx) => ({
        text: `${String(1842 + idx * 317).padStart(5, ' ')} root       20   0 4.21G  ${c.mem.padEnd(8, ' ')} 42M S  ${c.cpu.padStart(5, ' ')}  3.8%  19:4${idx}.12 ${c.name}`,
        tone: 'default' as const,
      })),
    ]
  }

  if (cmd.startsWith('docker stats') || cmd === 'docker ps') {
    return [
      {
        text: 'CONTAINER ID   NAME                    CPU %     MEM USAGE / LIMIT     NET I/O           PIDS',
        tone: 'muted',
      },
      ...host.containers.map((c, idx) => ({
        text: `a9f4${idx}8c2d1e0   ${c.name.padEnd(23, ' ')} ${c.cpu.padEnd(9, ' ')} ${c.mem.padEnd(11, ' ')}/ ${String(host.memTotalGiB).padEnd(3, ' ')}GiB   ${(host.netDownMB * (0.42 - idx * 0.08)).toFixed(1)}MB / ${(host.netUpMB * (0.38 - idx * 0.07)).toFixed(1)}MB   ${28 + idx * 14}`,
        tone: c.status === 'busy' ? ('amber' as const) : ('emerald' as const),
      })),
    ]
  }

  if (cmd.includes('uname') || cmd === 'uptime') {
    return [
      { text: host.kernel, tone: 'default' },
      {
        text: ` 20:48:12 up ${host.uptime},  1 user,  load average: ${host.loadAvg}`,
        tone: 'emerald',
      },
    ]
  }

  if (cmd.startsWith('df')) {
    return [
      {
        text: 'Filesystem     Type   Size  Used Avail Use% Mounted on (filtered: overlay, tmpfs, squashfs)',
        tone: 'muted',
      },
      {
        text: `/dev/nvme0n1p2 ext4   ${host.diskTotal.padEnd(5, ' ')} ${host.diskUsed.padEnd(5, ' ')}  --    ${host.diskPct}% ${host.mount}`,
        tone: host.diskPct >= 85 ? 'amber' : 'emerald',
      },
    ]
  }

  if (cmd === 'free -h' || cmd === 'free -m') {
    const freeGiB = Math.max(0.8, host.memTotalGiB - host.memUsedGiB)
    return [
      { text: '               total        used        free      shared  buff/cache   available', tone: 'muted' },
      {
        text: `Mem:           ${host.memTotalGiB}Gi      ${host.memUsedGiB.toFixed(1)}Gi      ${(freeGiB * 0.35).toFixed(1)}Gi       248Mi      ${(freeGiB * 0.65).toFixed(1)}Gi      ${freeGiB.toFixed(1)}Gi`,
        tone: 'cyan',
      },
    ]
  }

  if (cmd === 'whoami' || cmd === 'id') {
    return [
      {
        text: `uid=0(root) gid=0(root) groups=0(root),998(docker) · via SSH Mon ControlMaster (${host.tunnelLabel})`,
        tone: 'emerald',
      },
    ]
  }

  if (cmd === 'ls' || cmd === 'ls -la') {
    return [
      {
        text: 'drwxr-xr-x  6 root root 4096 Nov 26 20:15 .   compose.yaml   backups/   logs/   scripts/',
        tone: 'cyan',
      },
    ]
  }

  if (cmd === 'help') {
    return [
      {
        text: '可用交互演示命令: htop · docker stats --no-stream · uname -a && uptime · df -hT -x tmpfs · free -h · ls · whoami · clear',
        tone: 'emerald',
      },
    ]
  }

  return [
    {
      text: `[DEMO PTY · ${host.name}] 已解析指令 "${cmd}"（独立 SSH 会话 · RTT ${host.rttMs.toFixed(1)} ms · 输入 help 查看预设输出）`,
      tone: 'muted',
    },
  ]
}

function seedTerminalForHost(host: SimulatedHost) {
  terminalEntries.value = [
    {
      id: nextEntryId++,
      hostName: host.name,
      command: 'uname -a && uptime',
      lines: buildCommandOutput(host, 'uname -a && uptime'),
    },
    {
      id: nextEntryId++,
      hostName: host.name,
      command: 'docker stats --no-stream',
      lines: buildCommandOutput(host, 'docker stats --no-stream'),
    },
  ]
}

seedTerminalForHost(hosts[0]!)

function scrollToTerminalBottom() {
  void nextTick(() => {
    const el = terminalScrollRef.value
    if (el) {
      el.scrollTop = el.scrollHeight
    }
  })
}

function runTerminalCommand(raw?: string) {
  const cmd = (raw ?? commandInput.value).trim()
  if (!cmd) return

  if (raw === undefined) {
    commandInput.value = ''
  }

  if (commandHistory.value[commandHistory.value.length - 1] !== cmd) {
    commandHistory.value.push(cmd)
  }
  historyCursor.value = -1

  if (cmd === 'clear' || cmd === 'cls') {
    terminalEntries.value = []
    return
  }

  terminalEntries.value.push({
    id: nextEntryId++,
    hostName: activeHost.value.name,
    command: cmd,
    lines: buildCommandOutput(activeHost.value, cmd),
  })

  if (terminalEntries.value.length > 10) {
    terminalEntries.value.splice(0, terminalEntries.value.length - 10)
  }

  scrollToTerminalBottom()
}

function handleTerminalKeydown(e: KeyboardEvent) {
  if (e.key === 'ArrowUp') {
    e.preventDefault()
    if (!commandHistory.value.length) return
    if (historyCursor.value < 0) {
      historyCursor.value = commandHistory.value.length - 1
    } else if (historyCursor.value > 0) {
      historyCursor.value -= 1
    }
    commandInput.value = commandHistory.value[historyCursor.value] ?? ''
  } else if (e.key === 'ArrowDown') {
    e.preventDefault()
    if (historyCursor.value < 0) return
    if (historyCursor.value < commandHistory.value.length - 1) {
      historyCursor.value += 1
      commandInput.value = commandHistory.value[historyCursor.value] ?? ''
    } else {
      historyCursor.value = -1
      commandInput.value = ''
    }
  } else if (e.ctrlKey && e.key.toLowerCase() === 'l') {
    e.preventDefault()
    terminalEntries.value = []
  }
}

function selectHostByHover(hostId: string) {
  // Match real SSH Mon desktop app: when PTY holds keyboard focus, hover does not hijack target host
  if (stageMode.value === 'terminal' && terminalFocused.value) return
  activeHostId.value = hostId
}

function selectHostByClick(hostId: string) {
  const changed = activeHostId.value !== hostId
  activeHostId.value = hostId
  if (changed && stageMode.value === 'terminal') {
    terminalEntries.value.push({
      id: nextEntryId++,
      hostName: activeHost.value.name,
      command: 'uname -a && uptime',
      lines: buildCommandOutput(activeHost.value, 'uname -a && uptime'),
    })
    scrollToTerminalBottom()
  }
}

function cycleCapsuleHost(delta = 1) {
  const nextIdx = (activeHostIndex.value + delta + hosts.length) % hosts.length
  const target = hosts[nextIdx]
  if (target) {
    activeHostId.value = target.id
  }
}

function switchStageMode(mode: StageMode) {
  stageMode.value = mode
  if (mode === 'terminal') {
    void nextTick(() => {
      terminalInputRef.value?.focus({ preventScroll: true })
      scrollToTerminalBottom()
    })
  }
}

function toggleTerminalPane() {
  switchStageMode(stageMode.value === 'terminal' ? 'dock' : 'terminal')
}

// SVG Sparkline & Area Path Generator
function buildLinePath(series: number[], width = 260, height = 64, maxVal = 100): string {
  if (series.length < 2) return ''
  const stepX = width / (series.length - 1)
  return series
    .map((val, idx) => {
      const clamped = Math.max(0, Math.min(maxVal, val))
      const x = +(idx * stepX).toFixed(1)
      const y = +(height - (clamped / maxVal) * (height - 10) - 5).toFixed(1)
      return `${idx === 0 ? 'M' : 'L'} ${x} ${y}`
    })
    .join(' ')
}

function buildAreaPath(series: number[], width = 260, height = 64, maxVal = 100): string {
  const line = buildLinePath(series, width, height, maxVal)
  if (!line) return ''
  return `${line} L ${width} ${height} L 0 ${height} Z`
}

const netChartCeiling = computed(() => {
  const maxSample = Math.max(...activeHost.value.netUpSeries, ...activeHost.value.netDownSeries, 40)
  return Math.ceil(maxSample / 10) * 10 + 10
})

// 3D Stage Pointer Parallax
let rafId: number | null = null
function handleStagePointerMove(e: PointerEvent) {
  if (prefersReducedMotion.value || terminalFocused.value) return
  const el = stageShellRef.value
  if (!el) return
  const rect = el.getBoundingClientRect()
  if (rect.width < 640) return
  const nx = (e.clientX - rect.left) / rect.width - 0.5
  const ny = (e.clientY - rect.top) / rect.height - 0.5
  if (rafId !== null) cancelAnimationFrame(rafId)
  rafId = requestAnimationFrame(() => {
    el.style.setProperty('--rx', `${(-ny * 3.4).toFixed(2)}deg`)
    el.style.setProperty('--ry', `${(nx * 4.2).toFixed(2)}deg`)
  })
}

function resetStageParallax() {
  const el = stageShellRef.value
  if (!el) return
  el.style.setProperty('--rx', '0deg')
  el.style.setProperty('--ry', '0deg')
}

watch(terminalFocused, (focused) => {
  if (focused) resetStageParallax()
})

// Live Telemetry Simulation & Capsule Carousel Timers (Paused on document.hidden)
let telemetryTimer: ReturnType<typeof setInterval> | null = null
let carouselTimer: ReturnType<typeof setInterval> | null = null

function clamp(val: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, val))
}

function tickTelemetry() {
  if (document.hidden || prefersReducedMotion.value) return
  for (const h of hosts) {
    const cpuDelta = (Math.random() - 0.48) * (h.id === 'gpu-a100-cluster' ? 4.4 : 3.2)
    const memDelta = (Math.random() - 0.5) * 0.45
    const upDelta = (Math.random() - 0.48) * 3.8
    const downDelta = (Math.random() - 0.48) * 5.2

    const cpuFloor = h.id === 'gpu-a100-cluster' ? 72 : h.id === 'homelab-nas' ? 9 : 16
    const cpuCeil = h.id === 'gpu-a100-cluster' ? 96 : 62
    h.cpu = +clamp(h.cpu + cpuDelta, cpuFloor, cpuCeil).toFixed(1)
    h.mem = +clamp(h.mem + memDelta, 35, 91).toFixed(1)
    h.memUsedGiB = +((h.mem / 100) * h.memTotalGiB).toFixed(1)
    h.netUpMB = +clamp(h.netUpMB + upDelta, 3.2, 85).toFixed(1)
    h.netDownMB = +clamp(h.netDownMB + downDelta, 8.5, 118).toFixed(1)
    h.tempC = Math.round(clamp(h.tempC + (Math.random() - 0.5) * 1.3, 39, 81))

    h.cpuSeries.push(h.cpu)
    if (h.cpuSeries.length > 20) h.cpuSeries.shift()

    h.memSeries.push(h.mem)
    if (h.memSeries.length > 20) h.memSeries.shift()

    h.netUpSeries.push(h.netUpMB)
    if (h.netUpSeries.length > 20) h.netUpSeries.shift()

    h.netDownSeries.push(h.netDownMB)
    if (h.netDownSeries.length > 20) h.netDownSeries.shift()
  }
}

function tickCapsuleCarousel() {
  if (document.hidden || prefersReducedMotion.value) return
  if (stageMode.value === 'capsule' && capsuleAutoPlay.value && !capsuleHovered.value) {
    cycleCapsuleHost(1)
  }
}

onMounted(() => {
  const mq = window.matchMedia('(prefers-reduced-motion: reduce)')
  prefersReducedMotion.value = mq.matches
  const onMotionChange = (ev: MediaQueryListEvent) => {
    prefersReducedMotion.value = ev.matches
    if (ev.matches) resetStageParallax()
  }
  mq.addEventListener('change', onMotionChange)

  telemetryTimer = setInterval(tickTelemetry, 1450)
  carouselTimer = setInterval(tickCapsuleCarousel, 4200)

  onBeforeUnmount(() => {
    mq.removeEventListener('change', onMotionChange)
  })
})

onBeforeUnmount(() => {
  if (telemetryTimer) clearInterval(telemetryTimer)
  if (carouselTimer) clearInterval(carouselTimer)
  if (rafId !== null) cancelAnimationFrame(rafId)
})
</script>

<template>
  <section id="stage" class="relative pt-14 pb-20 sm:pt-20 sm:pb-28">
    <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8">
      <!-- Hero Headline & CTA Header -->
      <div class="mx-auto max-w-4xl text-center">
        <div
          class="mb-6 inline-flex items-center gap-2.5 rounded-full border border-emerald-400/25 bg-emerald-500/10 px-3.5 py-1.5 text-xs font-medium text-emerald-300 shadow-[0_0_28px_-8px_rgba(16,185,129,0.45)]"
        >
          <span class="relative flex size-2">
            <span
              class="absolute inline-flex h-full w-full animate-ping rounded-full bg-emerald-400 opacity-75"
            />
            <span class="relative inline-flex size-2 rounded-full bg-emerald-400" />
          </span>
          <span>SSH Mon v0.7 · 原生 OpenSSH 复用引擎 + 类 Tailscale 零信任穿透网格</span>
        </div>

        <h1
          class="text-3xl font-bold tracking-tight sm:text-5xl lg:text-[3.55rem] lg:leading-[1.12]"
        >
          <span class="sm-headline-gradient">零 Agent 跨网直连</span>
          <span class="mx-2 text-zinc-600 max-sm:hidden">·</span>
          <br class="sm:hidden" />
          <span class="sm-headline-emerald">全栈服务器实时脉搏</span>
        </h1>

        <p
          class="mx-auto mt-5 max-w-2xl text-sm leading-relaxed text-slate-400 sm:text-base sm:leading-7"
        >
          目标 Linux 服务器无需植入任何监控 Agent 或开放公网 SSH 端口。依托系统级
          <span class="sm-mono text-slate-200">ControlMaster</span> 双通道采样、双端口 STUN
          步长预测打洞与 <span class="sm-mono text-emerald-300">Ed25519</span>
          签名票据，在桌面悬浮坞、手机、手表与云端工作台无缝掌控全网主机与内网子网。
        </p>

        <!-- Auth-Aware Dual CTAs -->
        <div class="mt-8 flex flex-wrap items-center justify-center gap-3.5">
          <template v-if="auth.isAuthenticated">
            <button
              type="button"
              class="sm-btn-primary h-11 px-6 text-sm"
              @click="router.push('/my-nodes')"
            >
              <span>进入云端工作台</span>
              <ArrowRight class="size-4" />
            </button>
            <a href="#topology" class="sm-btn-glass h-11 px-5 text-sm">
              <Zap class="size-4 text-emerald-400" />
              <span>探索 QUIC 穿透拓扑</span>
            </a>
          </template>
          <template v-else>
            <button
              type="button"
              class="sm-btn-primary h-11 px-6 text-sm"
              @click="router.push('/login?tab=register')"
            >
              <span>立即开启工作台</span>
              <ArrowRight class="size-4" />
            </button>
            <button
              type="button"
              class="sm-btn-glass h-11 px-5 text-sm"
              @click="router.push('/login')"
            >
              <ShieldCheck class="size-4 text-emerald-400" />
              <span>控制台登录（支持 Passkey）</span>
            </button>
          </template>
        </div>

        <!-- Live Telemetry Trust Strip -->
        <div
          class="mx-auto mt-9 grid max-w-3xl grid-cols-2 gap-2.5 rounded-2xl border border-white/[0.07] bg-white/[0.02] p-2.5 sm:grid-cols-4"
        >
          <div class="rounded-xl bg-white/[0.02] px-3 py-2.5 text-left">
            <div class="sm-mono text-base font-semibold text-emerald-300 sm:text-lg">0 Agent</div>
            <div class="mt-0.5 text-[11px] text-slate-400">纯系统 SSH 免入侵采集</div>
          </div>
          <div class="rounded-xl bg-white/[0.02] px-3 py-2.5 text-left">
            <div class="sm-mono text-base font-semibold text-cyan-300 sm:text-lg">1.6 ms</div>
            <div class="mt-0.5 text-[11px] text-slate-400">单 UDP 端口原生 QUIC 直连</div>
          </div>
          <div class="rounded-xl bg-white/[0.02] px-3 py-2.5 text-left">
            <div class="sm-mono text-base font-semibold text-slate-100 sm:text-lg">12.0 s</div>
            <div class="mt-0.5 text-[11px] text-slate-400">慢采集无感休眠与瞬时唤醒</div>
          </div>
          <div class="rounded-xl bg-white/[0.02] px-3 py-2.5 text-left">
            <div class="sm-mono text-base font-semibold text-amber-300 sm:text-lg">Ed25519</div>
            <div class="mt-0.5 text-[11px] text-slate-400">Passkey 生物验签 + 最小权限票据</div>
          </div>
        </div>
      </div>

      <!-- Interactive 3D-Parallax Live Product Stage -->
      <div class="sm-stage-perspective mt-12 sm:mt-14">
        <div
          ref="stageShellRef"
          class="sm-stage-shell mx-auto max-w-6xl overflow-hidden"
          @pointermove="handleStagePointerMove"
          @pointerleave="resetStageParallax"
        >
          <!-- Stage Window Chrome & Mode Switcher -->
          <div
            class="flex flex-col gap-3 border-b border-white/[0.08] bg-[#0a0d13]/90 px-4 py-3 sm:flex-row sm:items-center sm:justify-between sm:px-5"
          >
            <div class="flex items-center gap-3">
              <div class="flex items-center gap-1.5" aria-hidden="true">
                <span class="size-2.5 rounded-full bg-rose-500/75" />
                <span class="size-2.5 rounded-full bg-amber-400/75" />
                <span class="size-2.5 rounded-full bg-emerald-400/80" />
              </div>
              <div class="h-3.5 w-px bg-white/10" />
              <div class="flex items-center gap-2 text-xs text-slate-300">
                <Sparkles class="size-3.5 text-emerald-400" />
                <span class="font-medium">实时交互舞台</span>
                <span
                  class="sm-mono hidden rounded border border-emerald-400/25 bg-emerald-500/10 px-1.5 py-0.5 text-[10px] text-emerald-300 md:inline-block"
                >
                  DEMO · 点击主机或切换形态直接把玩
                </span>
              </div>
            </div>

            <!-- 3-Way Stage Mode Switcher -->
            <div
              role="tablist"
              aria-label="悬浮窗与终端形态切换"
              class="inline-flex flex-wrap items-center gap-1 rounded-xl border border-white/[0.08] bg-[#06080c] p-1"
            >
              <button
                type="button"
                role="tab"
                :aria-selected="stageMode === 'dock'"
                class="inline-flex items-center gap-1.5 rounded-lg px-2.5 py-1.5 text-xs font-medium transition"
                :class="
                  stageMode === 'dock'
                    ? 'bg-emerald-500/18 text-emerald-300 shadow-[inset_0_0_0_1px_rgba(52,211,153,0.35)]'
                    : 'text-slate-400 hover:text-slate-200'
                "
                @click="switchStageMode('dock')"
              >
                <Layers class="size-3.5" />
                <span>展开监控坞</span>
              </button>

              <button
                type="button"
                role="tab"
                :aria-selected="stageMode === 'capsule'"
                class="inline-flex items-center gap-1.5 rounded-lg px-2.5 py-1.5 text-xs font-medium transition"
                :class="
                  stageMode === 'capsule'
                    ? 'bg-emerald-500/18 text-emerald-300 shadow-[inset_0_0_0_1px_rgba(52,211,153,0.35)]'
                    : 'text-slate-400 hover:text-slate-200'
                "
                @click="switchStageMode('capsule')"
              >
                <Activity class="size-3.5" />
                <span>单行胶囊轮播 (252×40)</span>
              </button>

              <button
                type="button"
                role="tab"
                :aria-selected="stageMode === 'terminal'"
                class="inline-flex items-center gap-1.5 rounded-lg px-2.5 py-1.5 text-xs font-medium transition"
                :class="
                  stageMode === 'terminal'
                    ? 'bg-emerald-500/18 text-emerald-300 shadow-[inset_0_0_0_1px_rgba(52,211,153,0.35)]'
                    : 'text-slate-400 hover:text-slate-200'
                "
                @click="switchStageMode('terminal')"
              >
                <SquareTerminal class="size-3.5" />
                <span>合并监控 + SSH 终端双栏态</span>
              </button>
            </div>
          </div>

          <!-- ==================== MODE: CAPSULE (252x40) SHOWCASE ==================== -->
          <div
            v-if="stageMode === 'capsule'"
            class="relative bg-[radial-gradient(ellipse_at_top,rgba(16,185,129,0.11),transparent_62%)] p-4 sm:p-6"
            @mouseenter="capsuleHovered = true"
            @mouseleave="capsuleHovered = false"
          >
            <!-- macOS Desktop Floating Pill Context Bar -->
            <div class="mb-5 flex flex-wrap items-center justify-between gap-2 text-xs text-slate-400">
              <div class="flex items-center gap-2">
                <span
                  class="sm-mono rounded-md border border-white/10 bg-white/[0.04] px-2 py-0.5 text-[11px] text-slate-300"
                >
                  NSPanel · 252 × 40 pt 原生置顶胶囊
                </span>
                <span>收起桌面浮窗后默认每 5 秒平滑轮播，鼠标悬停即刻暂停并展开下方共享详情</span>
              </div>

              <div class="flex items-center gap-2">
                <button
                  type="button"
                  class="inline-flex items-center gap-1.5 rounded-lg border border-white/10 bg-white/[0.04] px-2.5 py-1 text-[11px] text-slate-300 hover:border-emerald-400/35 hover:text-white"
                  @click="capsuleAutoPlay = !capsuleAutoPlay"
                >
                  <Pause v-if="capsuleAutoPlay && !capsuleHovered" class="size-3 text-emerald-400" />
                  <Play v-else class="size-3 text-amber-300" />
                  <span>
                    {{
                      !capsuleAutoPlay
                        ? '轮播已手动固定'
                        : capsuleHovered
                          ? '悬停中 · 已暂停轮播'
                          : '自动轮播运行中'
                    }}
                  </span>
                </button>
              </div>
            </div>

            <!-- Authentic 252 x 40 Single-Line Capsule -->
            <div class="flex flex-col items-center">
              <div
                class="group relative flex h-[40px] w-[252px] items-center justify-between rounded-full border border-emerald-400/35 bg-[#0b0f17]/95 px-3 shadow-[0_16px_40px_-10px_rgba(0,0,0,0.9),0_0_28px_-6px_rgba(16,185,129,0.35)] select-none"
              >
                <!-- Drag Grip + Status Dot + Hostname -->
                <div class="flex min-w-0 items-center gap-2">
                  <span
                    class="grid grid-cols-2 gap-[2px] opacity-40"
                    title="4pt 防误触拖动手柄"
                    aria-hidden="true"
                  >
                    <span class="size-[2.5px] rounded-full bg-slate-300" />
                    <span class="size-[2.5px] rounded-full bg-slate-300" />
                    <span class="size-[2.5px] rounded-full bg-slate-300" />
                    <span class="size-[2.5px] rounded-full bg-slate-300" />
                  </span>
                  <span
                    class="size-2 shrink-0 rounded-full"
                    :class="activeHost.cpu > 75 || activeHost.diskPct >= 85 ? 'bg-amber-400' : 'bg-emerald-400'"
                  />
                  <span class="sm-mono truncate text-xs font-semibold text-slate-100">
                    {{ activeHost.name }}
                  </span>
                </div>

                <!-- Integer CPU / MEM Readout + Cycle Trigger -->
                <div class="flex shrink-0 items-center gap-2">
                  <span class="sm-mono text-[11px] text-emerald-300">
                    C {{ Math.round(activeHost.cpu) }}%
                  </span>
                  <span class="sm-mono text-[11px] text-cyan-300">
                    M {{ Math.round(activeHost.mem) }}%
                  </span>
                  <button
                    type="button"
                    class="inline-flex size-5 items-center justify-center rounded-full bg-white/[0.06] text-slate-300 transition hover:bg-emerald-500/25 hover:text-emerald-200"
                    title="切换下一台服务器"
                    aria-label="切换下一台服务器"
                    @click="cycleCapsuleHost(1)"
                  >
                    <ChevronRight class="size-3.5" />
                  </button>
                </div>
              </div>

              <!-- Quick Host Pills under Capsule -->
              <div class="mt-3 flex flex-wrap items-center justify-center gap-1.5">
                <button
                  v-for="h in hosts"
                  :key="h.id"
                  type="button"
                  class="sm-mono rounded-full px-2.5 py-0.5 text-[11px] transition"
                  :class="
                    h.id === activeHost.id
                      ? ' border border-emerald-400/40 bg-emerald-500/15 text-emerald-300'
                      : 'border border-white/5 bg-white/[0.03] text-slate-400 hover:text-slate-200'
                  "
                  @click="selectHostByClick(h.id)"
                >
                  {{ h.name }}
                </button>
              </div>
            </div>

            <!-- Shared Hover Detail Card Preview Below Capsule -->
            <div
              class="mx-auto mt-5 max-w-4xl rounded-2xl border border-white/[0.08] bg-[#0b0e15]/95 p-4 sm:p-5"
            >
              <div class="flex flex-wrap items-center justify-between gap-3 border-b border-white/[0.07] pb-3.5">
                <div class="flex items-center gap-2.5">
                  <span
                    class="size-2.5 rounded-full"
                    :class="activeHost.cpu > 75 || activeHost.diskPct >= 85 ? 'bg-amber-400' : 'bg-emerald-400'"
                  />
                  <span class="sm-mono text-sm font-semibold text-white">{{ activeHost.name }}</span>
                  <span class="text-xs text-slate-400">{{ activeHost.region }}</span>
                  <span
                    class="sm-mono rounded border border-cyan-400/25 bg-cyan-500/10 px-1.5 py-0.5 text-[10px] text-cyan-300"
                  >
                    {{ activeHost.tunnelLabel }} · {{ activeHost.rttMs.toFixed(1) }} ms
                  </span>
                </div>
                <button
                  type="button"
                  class="inline-flex items-center gap-1.5 rounded-lg border border-emerald-400/35 bg-emerald-500/12 px-3 py-1.5 text-xs font-medium text-emerald-300 transition hover:bg-emerald-500/22"
                  @click="switchStageMode('terminal')"
                >
                  <Terminal class="size-3.5" />
                  <span>加宽展开交互式 SSH 终端</span>
                </button>
              </div>

              <div class="mt-4 grid gap-3 sm:grid-cols-3">
                <div class="rounded-xl border border-white/[0.06] bg-white/[0.02] p-3">
                  <div class="flex items-center justify-between text-xs text-slate-400">
                    <span>CPU / 核心温度</span>
                    <span class="sm-mono text-amber-300">{{ activeHost.tempC }}°C</span>
                  </div>
                  <div class="sm-mono mt-1 text-xl font-semibold text-emerald-300">
                    {{ activeHost.cpu.toFixed(1) }}%
                  </div>
                  <svg viewBox="0 0 220 44" class="mt-2 h-10 w-full overflow-visible">
                    <path
                      :d="buildAreaPath(activeHost.cpuSeries, 220, 44, 100)"
                      fill="rgba(16, 185, 129, 0.16)"
                    />
                    <path
                      :d="buildLinePath(activeHost.cpuSeries, 220, 44, 100)"
                      fill="none"
                      stroke="#34d399"
                      stroke-width="1.8"
                    />
                  </svg>
                </div>

                <div class="rounded-xl border border-white/[0.06] bg-white/[0.02] p-3">
                  <div class="flex items-center justify-between text-xs text-slate-400">
                    <span>MemAvailable 内存</span>
                    <span class="sm-mono text-slate-300">
                      {{ activeHost.memUsedGiB }}/{{ activeHost.memTotalGiB }} GiB
                    </span>
                  </div>
                  <div class="sm-mono mt-1 text-xl font-semibold text-cyan-300">
                    {{ activeHost.mem.toFixed(1) }}%
                  </div>
                  <svg viewBox="0 0 220 44" class="mt-2 h-10 w-full overflow-visible">
                    <path
                      :d="buildAreaPath(activeHost.memSeries, 220, 44, 100)"
                      fill="rgba(34, 211, 238, 0.14)"
                    />
                    <path
                      :d="buildLinePath(activeHost.memSeries, 220, 44, 100)"
                      fill="none"
                      stroke="#22d3ee"
                      stroke-width="1.8"
                    />
                  </svg>
                </div>

                <div class="rounded-xl border border-white/[0.06] bg-white/[0.02] p-3">
                  <div class="flex items-center justify-between text-xs text-slate-400">
                    <span>网卡 {{ activeHost.nic }} · 挂载 {{ activeHost.mount }}</span>
                    <span
                      class="sm-mono"
                      :class="activeHost.diskPct >= 85 ? 'text-amber-300' : 'text-slate-300'"
                    >
                      磁盘 {{ activeHost.diskPct }}%
                    </span>
                  </div>
                  <div class="sm-mono mt-1 flex items-baseline gap-2.5 text-sm font-semibold">
                    <span class="text-emerald-300">↑ {{ activeHost.netUpMB.toFixed(1) }} MB/s</span>
                    <span class="text-cyan-300">↓ {{ activeHost.netDownMB.toFixed(1) }} MB/s</span>
                  </div>
                  <div class="mt-3 h-2 overflow-hidden rounded-full bg-white/[0.07]">
                    <div
                      class="h-full rounded-full transition-all duration-500"
                      :class="activeHost.diskPct >= 85 ? 'bg-amber-400' : 'bg-emerald-400'"
                      :style="{ width: `${activeHost.diskPct}%` }"
                    />
                  </div>
                  <div class="sm-mono mt-1.5 text-[11px] text-slate-400">
                    已过滤 overlay / tmpfs · {{ activeHost.diskUsed }} / {{ activeHost.diskTotal }}
                  </div>
                </div>
              </div>
            </div>
          </div>

          <!-- ==================== MODE: DOCK OR MERGED TERMINAL ==================== -->
          <div
            v-else
            class="grid grid-cols-1 divide-y divide-white/[0.08] lg:divide-x lg:divide-y-0"
            :class="
              stageMode === 'terminal'
                ? 'lg:grid-cols-[300px_minmax(0,1fr)]'
                : 'lg:grid-cols-[340px_minmax(0,1fr)]'
            "
          >
            <!-- LEFT COLUMN: Unified Monitor Dock -->
            <div class="flex flex-col justify-between bg-[#080b10]/90 p-4">
              <div>
                <div class="mb-3 flex items-center justify-between">
                  <div class="flex items-center gap-2">
                    <span class="text-xs font-semibold tracking-wide text-slate-200">统一监控坞</span>
                    <span
                      class="sm-mono rounded-full border border-emerald-400/25 bg-emerald-500/10 px-2 py-0.5 text-[10px] text-emerald-300"
                    >
                      4 / 4 在线
                    </span>
                  </div>
                  <span class="text-[11px] text-slate-500">
                    {{ stageMode === 'terminal' ? '点击切换终端目标' : '悬停或点击查看详情' }}
                  </span>
                </div>

                <!-- Authentic Dock Table Header: 服务器 / 网络 / 资源 -->
                <div
                  class="mb-1.5 grid grid-cols-[minmax(0,1.25fr)_minmax(0,1fr)_66px] gap-2 px-2.5 text-[10px] font-medium tracking-wider text-slate-500 uppercase"
                >
                  <span>服务器</span>
                  <span>网络 / 磁盘</span>
                  <span class="text-right">资源</span>
                </div>

                <!-- 4 Simulated Host Rows -->
                <div class="space-y-1.5">
                  <button
                    v-for="h in hosts"
                    :key="h.id"
                    type="button"
                    class="group relative grid w-full grid-cols-[minmax(0,1.25fr)_minmax(0,1fr)_66px] items-center gap-2 rounded-xl border px-2.5 py-2.5 text-left transition-all duration-300"
                    :class="
                      h.id === activeHost.id
                        ? 'border-emerald-400/40 bg-emerald-500/[0.09] shadow-[inset_3px_0_0_#34d399,0_8px_24px_-12px_rgba(16,185,129,0.4)]'
                        : 'border-white/[0.05] bg-white/[0.015] hover:border-white/[0.14] hover:bg-white/[0.035]'
                    "
                    @mouseenter="selectHostByHover(h.id)"
                    @click="selectHostByClick(h.id)"
                  >
                    <!-- Col 1: Name & Status -->
                    <div class="min-w-0">
                      <div class="flex items-center gap-1.5">
                        <span
                          class="size-2 shrink-0 rounded-full"
                          :class="
                            h.cpu > 75 || h.diskPct >= 85
                              ? 'bg-amber-400 shadow-[0_0_8px_rgba(251,191,36,0.65)]'
                              : 'bg-emerald-400 shadow-[0_0_8px_rgba(52,211,153,0.65)]'
                          "
                        />
                        <span class="sm-mono truncate text-xs font-semibold text-slate-100">
                          {{ h.name }}
                        </span>
                      </div>
                      <div class="sm-mono mt-1 truncate pl-3.5 text-[10px] text-slate-400">
                        {{ h.rttMs.toFixed(1) }}ms · {{ h.mount }}
                      </div>
                    </div>

                    <!-- Col 2: Up/Down Side-by-Side + Disk Capacity Bar -->
                    <div class="min-w-0">
                      <div class="sm-mono flex items-center justify-between text-[10px]">
                        <span class="text-emerald-300">↑{{ h.netUpMB.toFixed(0) }}M</span>
                        <span class="text-cyan-300">↓{{ h.netDownMB.toFixed(0) }}M</span>
                      </div>
                      <div class="relative mt-1.5 h-3.5 overflow-hidden rounded bg-white/[0.07]">
                        <div
                          class="h-full rounded transition-all duration-500"
                          :class="h.diskPct >= 85 ? 'bg-amber-400/75' : 'bg-emerald-500/55'"
                          :style="{ width: `${h.diskPct}%` }"
                        />
                        <span
                          class="sm-mono absolute inset-0 flex items-center justify-center text-[9px] font-semibold text-white drop-shadow"
                        >
                          {{ h.diskPct }}%
                        </span>
                      </div>
                    </div>

                    <!-- Col 3: CPU / MEM Stacked -->
                    <div class="sm-mono text-right text-[11px] leading-tight">
                      <div
                        class="font-semibold"
                        :class="h.cpu > 75 ? 'text-amber-300' : 'text-slate-100'"
                      >
                        {{ h.cpu.toFixed(1) }}%
                      </div>
                      <div class="mt-1 text-[10px] text-cyan-300/90">{{ h.mem.toFixed(1) }}%</div>
                    </div>
                  </button>
                </div>
              </div>

              <!-- Compact Live Telemetry Strip When Terminal Pane Is Expanded -->
              <div
                v-if="stageMode === 'terminal'"
                class="mt-4 rounded-xl border border-white/[0.07] bg-white/[0.02] p-3"
              >
                <div class="flex items-center justify-between text-[11px] text-slate-400">
                  <span>左侧窄版实时监控 · 独立采集流</span>
                  <span class="sm-mono text-emerald-300">{{ activeHost.tempC }}°C</span>
                </div>
                <div class="mt-2 grid grid-cols-2 gap-2">
                  <div class="rounded-lg bg-black/35 px-2.5 py-1.5">
                    <div class="text-[10px] text-slate-400">CPU 实时</div>
                    <div class="sm-mono text-sm font-semibold text-emerald-300">
                      {{ activeHost.cpu.toFixed(1) }}%
                    </div>
                  </div>
                  <div class="rounded-lg bg-black/35 px-2.5 py-1.5">
                    <div class="text-[10px] text-slate-400">内存可用口径</div>
                    <div class="sm-mono text-sm font-semibold text-cyan-300">
                      {{ activeHost.mem.toFixed(1) }}%
                    </div>
                  </div>
                </div>
              </div>

              <!-- Dock Footer Meta -->
              <div
                v-else
                class="mt-4 flex items-center justify-between rounded-xl border border-white/[0.06] bg-white/[0.02] px-3 py-2 text-[11px] text-slate-400"
              >
                <span>全局呼出快捷键</span>
                <kbd
                  class="sm-mono rounded border border-white/15 bg-white/[0.06] px-1.5 py-0.5 text-[10px] text-slate-200"
                >
                  ⌥ ⌘ M
                </kbd>
              </div>
            </div>

            <!-- RIGHT COLUMN (A): Shared Live Detail Card (Dock Mode) -->
            <div v-if="stageMode === 'dock'" class="bg-[#0b0f16]/90 p-4 sm:p-6">
              <!-- Shared Detail Header -->
              <div
                class="flex flex-col gap-3 border-b border-white/[0.07] pb-4 sm:flex-row sm:items-center sm:justify-between"
              >
                <div>
                  <div class="flex flex-wrap items-center gap-2">
                    <h2 class="sm-mono text-base font-bold text-white sm:text-lg">
                      {{ activeHost.name }}
                    </h2>
                    <span
                      class="sm-mono rounded-md border border-emerald-400/25 bg-emerald-500/10 px-2 py-0.5 text-[11px] text-emerald-300"
                    >
                      {{ activeHost.tunnelLabel }} · {{ activeHost.rttMs.toFixed(1) }} ms
                    </span>
                    <span
                      class="sm-mono inline-flex items-center gap-1 rounded-md border border-white/10 bg-white/[0.04] px-2 py-0.5 text-[11px] text-slate-300"
                    >
                      <Thermometer class="size-3 text-amber-300" />
                      {{ activeHost.tempC }}°C
                    </span>
                  </div>
                  <p class="mt-1 text-xs text-slate-400">
                    {{ activeHost.region }} · {{ activeHost.os }} · {{ activeHost.spec }} · Uptime
                    <span class="sm-mono text-slate-300">{{ activeHost.uptime }}</span>
                  </p>
                </div>

                <!-- Interactive Terminal Expansion Trigger -->
                <button
                  type="button"
                  class="inline-flex shrink-0 items-center gap-1.5 self-start rounded-xl border border-emerald-400/40 bg-emerald-500/14 px-3.5 py-2 text-xs font-semibold text-emerald-200 shadow-[0_0_24px_-6px_rgba(16,185,129,0.45)] transition hover:bg-emerald-500/24 sm:self-auto"
                  @click="toggleTerminalPane"
                >
                  <Terminal class="size-3.5 text-emerald-300" />
                  <span>打开交互式 SSH 终端</span>
                </button>
              </div>

              <!-- CPU & Memory Side-by-Side Animated Curves -->
              <div class="mt-4 grid gap-3.5 sm:grid-cols-2">
                <!-- CPU Card -->
                <div class="rounded-xl border border-white/[0.07] bg-[#07090e]/85 p-3.5">
                  <div class="flex items-center justify-between">
                    <div class="flex items-center gap-1.5 text-xs font-medium text-slate-300">
                      <Cpu class="size-3.5 text-emerald-400" />
                      <span>整机 CPU 脉冲 (60s)</span>
                    </div>
                    <span
                      class="sm-mono text-base font-bold"
                      :class="activeHost.cpu > 75 ? 'text-amber-300' : 'text-emerald-300'"
                    >
                      {{ activeHost.cpu.toFixed(1) }}%
                    </span>
                  </div>
                  <div class="sm-mono mt-0.5 text-[11px] text-slate-500">
                    Load Avg: {{ activeHost.loadAvg }}
                  </div>
                  <svg viewBox="0 0 280 68" class="mt-2.5 h-16 w-full overflow-visible">
                    <defs>
                      <linearGradient id="smHeroCpuGrad" x1="0" y1="0" x2="0" y2="1">
                        <stop offset="0%" stop-color="#34d399" stop-opacity="0.32" />
                        <stop offset="100%" stop-color="#34d399" stop-opacity="0" />
                      </linearGradient>
                    </defs>
                    <line
                      x1="0"
                      y1="22"
                      x2="280"
                      y2="22"
                      stroke="rgba(255,255,255,0.05)"
                      stroke-dasharray="3 3"
                    />
                    <line
                      x1="0"
                      y1="45"
                      x2="280"
                      y2="45"
                      stroke="rgba(255,255,255,0.05)"
                      stroke-dasharray="3 3"
                    />
                    <path
                      :d="buildAreaPath(activeHost.cpuSeries, 280, 68, 100)"
                      fill="url(#smHeroCpuGrad)"
                    />
                    <path
                      :d="buildLinePath(activeHost.cpuSeries, 280, 68, 100)"
                      fill="none"
                      :stroke="activeHost.cpu > 75 ? '#fbbf24' : '#34d399'"
                      stroke-width="2"
                      stroke-linecap="round"
                      stroke-linejoin="round"
                    />
                  </svg>
                </div>

                <!-- Memory Card -->
                <div class="rounded-xl border border-white/[0.07] bg-[#07090e]/85 p-3.5">
                  <div class="flex items-center justify-between">
                    <div class="flex items-center gap-1.5 text-xs font-medium text-slate-300">
                      <Activity class="size-3.5 text-cyan-400" />
                      <span>内存占用 (MemAvailable)</span>
                    </div>
                    <span class="sm-mono text-base font-bold text-cyan-300">
                      {{ activeHost.mem.toFixed(1) }}%
                    </span>
                  </div>
                  <div class="sm-mono mt-0.5 text-[11px] text-slate-500">
                    {{ activeHost.memUsedGiB.toFixed(1) }} GiB / {{ activeHost.memTotalGiB }} GiB
                  </div>
                  <svg viewBox="0 0 280 68" class="mt-2.5 h-16 w-full overflow-visible">
                    <defs>
                      <linearGradient id="smHeroMemGrad" x1="0" y1="0" x2="0" y2="1">
                        <stop offset="0%" stop-color="#22d3ee" stop-opacity="0.28" />
                        <stop offset="100%" stop-color="#22d3ee" stop-opacity="0" />
                      </linearGradient>
                    </defs>
                    <line
                      x1="0"
                      y1="22"
                      x2="280"
                      y2="22"
                      stroke="rgba(255,255,255,0.05)"
                      stroke-dasharray="3 3"
                    />
                    <line
                      x1="0"
                      y1="45"
                      x2="280"
                      y2="45"
                      stroke="rgba(255,255,255,0.05)"
                      stroke-dasharray="3 3"
                    />
                    <path
                      :d="buildAreaPath(activeHost.memSeries, 280, 68, 100)"
                      fill="url(#smHeroMemGrad)"
                    />
                    <path
                      :d="buildLinePath(activeHost.memSeries, 280, 68, 100)"
                      fill="none"
                      stroke="#22d3ee"
                      stroke-width="2"
                      stroke-linecap="round"
                      stroke-linejoin="round"
                    />
                  </svg>
                </div>
              </div>

              <!-- Network Shared Dual Curve + Disk Bar Row -->
              <div class="mt-3.5 grid gap-3.5 sm:grid-cols-2">
                <!-- Network Card -->
                <div class="rounded-xl border border-white/[0.07] bg-[#07090e]/85 p-3.5">
                  <div class="flex items-center justify-between">
                    <div class="flex items-center gap-1.5 text-xs font-medium text-slate-300">
                      <Wifi class="size-3.5 text-emerald-400" />
                      <span>物理网卡</span>
                      <span
                        class="sm-mono rounded bg-white/[0.06] px-1.5 py-0.5 text-[10px] text-slate-300"
                      >
                        {{ activeHost.nic }}
                      </span>
                    </div>
                    <div class="sm-mono flex items-center gap-2.5 text-xs font-semibold">
                      <span class="text-emerald-300">↑ {{ activeHost.netUpMB.toFixed(1) }} MB/s</span>
                      <span class="text-cyan-300">↓ {{ activeHost.netDownMB.toFixed(1) }} MB/s</span>
                    </div>
                  </div>
                  <svg viewBox="0 0 280 54" class="mt-2.5 h-12 w-full overflow-visible">
                    <path
                      :d="buildAreaPath(activeHost.netDownSeries, 280, 54, netChartCeiling)"
                      fill="rgba(34, 211, 238, 0.1)"
                    />
                    <path
                      :d="buildLinePath(activeHost.netDownSeries, 280, 54, netChartCeiling)"
                      fill="none"
                      stroke="#22d3ee"
                      stroke-width="1.75"
                    />
                    <path
                      :d="buildLinePath(activeHost.netUpSeries, 280, 54, netChartCeiling)"
                      fill="none"
                      stroke="#34d399"
                      stroke-width="1.75"
                      stroke-dasharray="4 2"
                    />
                  </svg>
                </div>

                <!-- Disk Capacity & Block IO Card -->
                <div class="rounded-xl border border-white/[0.07] bg-[#07090e]/85 p-3.5">
                  <div class="flex items-center justify-between">
                    <div class="flex items-center gap-1.5 text-xs font-medium text-slate-300">
                      <HardDrive class="size-3.5 text-amber-300" />
                      <span>真实分区</span>
                      <span
                        class="sm-mono rounded bg-white/[0.06] px-1.5 py-0.5 text-[10px] text-slate-300"
                      >
                        {{ activeHost.mount }}
                      </span>
                    </div>
                    <span
                      class="sm-mono text-xs font-bold"
                      :class="activeHost.diskPct >= 85 ? 'text-amber-300' : 'text-emerald-300'"
                    >
                      {{ activeHost.diskUsed }} / {{ activeHost.diskTotal }} ({{ activeHost.diskPct }}%)
                    </span>
                  </div>

                  <div class="mt-3 h-2.5 overflow-hidden rounded-full bg-white/[0.07]">
                    <div
                      class="h-full rounded-full transition-all duration-500"
                      :class="
                        activeHost.diskPct >= 85
                          ? 'bg-gradient-to-r from-amber-500 to-amber-300'
                          : 'bg-gradient-to-r from-emerald-500 to-cyan-400'
                      "
                      :style="{ width: `${activeHost.diskPct}%` }"
                    />
                  </div>

                  <div class="sm-mono mt-2.5 flex items-center justify-between text-[11px] text-slate-400">
                    <span>块设备读写吞吐</span>
                    <span>
                      R {{ activeHost.ioReadMB.toFixed(1) }} MB/s · W
                      {{ activeHost.ioWriteMB.toFixed(1) }} MB/s
                    </span>
                  </div>
                </div>
              </div>

              <!-- Docker Container Ranks -->
              <div class="mt-3.5 rounded-xl border border-white/[0.07] bg-[#07090e]/85 p-3.5">
                <div class="mb-2.5 flex flex-wrap items-center justify-between gap-2">
                  <div class="flex items-center gap-1.5 text-xs font-medium text-slate-300">
                    <Boxes class="size-3.5 text-emerald-400" />
                    <span>Docker 容器资源排行</span>
                  </div>
                  <span class="sm-mono text-[10px] text-slate-500">
                    独立慢采集通道 · 关闭面板 12s 后自动休眠省电
                  </span>
                </div>

                <div class="grid gap-2 sm:grid-cols-2">
                  <div
                    v-for="c in activeHost.containers"
                    :key="c.name"
                    class="flex items-center justify-between rounded-lg border border-white/[0.05] bg-white/[0.02] px-3 py-2"
                  >
                    <div class="min-w-0">
                      <div class="flex items-center gap-1.5">
                        <span
                          class="size-1.5 rounded-full"
                          :class="c.status === 'busy' ? 'bg-amber-400' : 'bg-emerald-400'"
                        />
                        <span class="sm-mono truncate text-xs font-medium text-slate-200">
                          {{ c.name }}
                        </span>
                      </div>
                      <div class="sm-mono truncate pl-3 text-[10px] text-slate-500">
                        {{ c.image }}
                      </div>
                    </div>
                    <div class="sm-mono shrink-0 text-right text-[11px]">
                      <div :class="c.status === 'busy' ? 'text-amber-300' : 'text-emerald-300'">
                        {{ c.cpu }}
                      </div>
                      <div class="text-[10px] text-slate-400">{{ c.mem }}</div>
                    </div>
                  </div>
                </div>
              </div>
            </div>

            <!-- RIGHT COLUMN (B): Interactive Merged SwiftTerm PTY Sandbox (Terminal Mode) -->
            <div v-else class="flex flex-col bg-[#06080d] p-4 sm:p-5">
              <!-- Terminal Header -->
              <div
                class="flex flex-wrap items-center justify-between gap-2 border-b border-white/[0.08] pb-3"
              >
                <div class="flex items-center gap-2">
                  <span
                    class="inline-flex size-6 items-center justify-center rounded-md border border-emerald-400/30 bg-emerald-500/12 text-emerald-300"
                  >
                    <Terminal class="size-3.5" />
                  </span>
                  <div>
                    <div class="sm-mono flex items-center gap-2 text-xs font-semibold text-white">
                      <span>root@{{ activeHost.name }}</span>
                      <span
                        class="rounded border border-emerald-400/25 bg-emerald-500/10 px-1.5 py-0.2 text-[10px] text-emerald-300"
                      >
                        PTY 112×28 · UTF-8
                      </span>
                    </div>
                    <div class="text-[11px] text-slate-500">
                      私有 ControlMaster 独立会话 · 不阻塞左侧实时指标采样
                    </div>
                  </div>
                </div>

                <div class="flex items-center gap-2">
                  <button
                    type="button"
                    class="rounded-lg border border-white/10 bg-white/[0.04] px-2.5 py-1 text-[11px] text-slate-300 transition hover:border-white/20 hover:text-white"
                    @click="runTerminalCommand('clear')"
                  >
                    清屏 (⌘K)
                  </button>
                  <button
                    type="button"
                    class="inline-flex items-center gap-1 rounded-lg border border-white/12 bg-white/[0.05] px-2.5 py-1 text-[11px] font-medium text-slate-200 transition hover:border-emerald-400/35 hover:text-emerald-300"
                    @click="switchStageMode('dock')"
                  >
                    <Minimize2 class="size-3" />
                    <span>收起终端</span>
                  </button>
                </div>
              </div>

              <!-- Clickable Preset Command Chips -->
              <div class="mt-3 flex flex-wrap items-center gap-1.5">
                <span class="text-[11px] text-slate-500">快捷指令：</span>
                <button
                  v-for="preset in presetCommands"
                  :key="preset.cmd"
                  type="button"
                  class="sm-mono rounded-lg border border-emerald-400/20 bg-emerald-500/[0.08] px-2.5 py-1 text-[11px] text-emerald-300 transition hover:border-emerald-400/45 hover:bg-emerald-500/18"
                  @click="runTerminalCommand(preset.cmd)"
                >
                  $ {{ preset.label }}
                </button>
              </div>

              <!-- Terminal Output Scroll Area -->
              <div
                ref="terminalScrollRef"
                class="sm-mono mt-3 h-[280px] overflow-y-auto rounded-xl border border-white/[0.07] bg-[#040609] p-3.5 text-xs leading-relaxed"
                @click="terminalInputRef?.focus()"
              >
                <div class="mb-2.5 text-[11px] text-slate-500">
                  Connected via SSH Mon Mesh ({{ activeHost.tunnelLabel }} · Ed25519 HostKey SHA256:9fK4...xP2m verified)
                </div>

                <div v-for="entry in terminalEntries" :key="entry.id" class="mb-3 last:mb-1.5">
                  <div class="flex items-center gap-1.5 text-emerald-300">
                    <span class="text-emerald-400">root@{{ entry.hostName }}</span>
                    <span class="text-slate-500">:~#</span>
                    <span class="font-semibold text-white">{{ entry.command }}</span>
                  </div>
                  <div class="mt-1 space-y-0.5 pl-0.5">
                    <div
                      v-for="(line, lIdx) in entry.lines"
                      :key="lIdx"
                      class="whitespace-pre-wrap break-all"
                      :class="{
                        'text-slate-200': !line.tone || line.tone === 'default',
                        'text-emerald-300': line.tone === 'emerald',
                        'text-cyan-300': line.tone === 'cyan',
                        'text-amber-300': line.tone === 'amber',
                        'text-slate-500': line.tone === 'muted',
                      }"
                    >
                      {{ line.text }}
                    </div>
                  </div>
                </div>

                <!-- Interactive Keyboard Command Prompt -->
                <form
                  class="mt-2 flex items-center gap-1.5"
                  @submit.prevent="runTerminalCommand()"
                >
                  <label for="sm-hero-pty-input" class="shrink-0 text-emerald-400">
                    root@{{ activeHost.name }}<span class="text-slate-500">:~#</span>
                  </label>
                  <input
                    id="sm-hero-pty-input"
                    ref="terminalInputRef"
                    v-model="commandInput"
                    type="text"
                    autocomplete="off"
                    spellcheck="false"
                    placeholder="输入命令回车执行，例如 htop / free -h / help ..."
                    class="sm-mono min-w-0 flex-1 bg-transparent text-xs text-white placeholder:text-slate-600 focus:outline-none"
                    @focus="terminalFocused = true"
                    @blur="terminalFocused = false"
                    @keydown="handleTerminalKeydown"
                  />
                  <span v-if="!commandInput" class="sm-terminal-cursor" aria-hidden="true" />
                </form>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>
  </section>
</template>
