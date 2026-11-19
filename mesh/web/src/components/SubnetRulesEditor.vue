<script setup lang="ts">
import { computed, ref } from 'vue'
import { Ban, Network, Plus, ShieldCheck, X } from 'lucide-vue-next'
import type { SubnetMode } from '@/types/api'
import { parseRulesInput } from '@/lib/utils'

const props = withDefaults(
  defineProps<{
    mode: SubnetMode
    rules: string[]
    lanSubnets?: string[]
    context?: 'node' | 'share'
  }>(),
  {
    lanSubnets: () => [],
    context: 'node',
  },
)

const emit = defineEmits<{
  'update:mode': [mode: SubnetMode]
  'update:rules': [rules: string[]]
}>()

const draftRule = ref('')
const validationError = ref('')

function isValidPortSpec(portSpec: string): boolean {
  if (!portSpec) return false
  const parts = portSpec.split('-')
  if (parts.length > 2) return false
  const nums = parts.map((p) => {
    if (!/^\d{1,5}$/.test(p)) return -1
    const n = Number(p)
    return n >= 1 && n <= 65535 ? n : -1
  })
  if (nums.some((n) => n < 0)) return false
  if (nums.length === 2 && (nums[0] ?? 0) > (nums[1] ?? 0)) return false
  return true
}

function isValidIPv4(ip: string): boolean {
  const parts = ip.split('.')
  if (parts.length !== 4) return false
  return parts.every((part) => {
    if (!/^\d{1,3}$/.test(part)) return false
    const num = Number(part)
    return num >= 0 && num <= 255
  })
}

function isValidSubnetRule(raw: string): boolean {
  const rule = raw.trim()
  if (!rule) return false

  // Bracketed IPv6 with optional prefix and port: [fd00::1]:22 or [2406:da14::]/32:443
  if (rule.startsWith('[')) {
    const closeIdx = rule.indexOf(']')
    if (closeIdx <= 1) return false
    const ipv6Body = rule.slice(1, closeIdx)
    if (!/^[0-9a-fA-F:]+$/.test(ipv6Body) || !ipv6Body.includes(':')) return false
    let rest = rule.slice(closeIdx + 1)
    if (rest.startsWith('/')) {
      const colonIdx = rest.indexOf(':')
      const prefixStr = colonIdx >= 0 ? rest.slice(1, colonIdx) : rest.slice(1)
      if (!/^\d{1,3}$/.test(prefixStr) || Number(prefixStr) > 128) return false
      rest = colonIdx >= 0 ? rest.slice(colonIdx) : ''
    }
    if (rest.startsWith(':')) {
      return isValidPortSpec(rest.slice(1))
    }
    return rest === ''
  }

  // Unbracketed IPv6 or IPv6 CIDR (contains 2+ colons)
  const colonCount = (rule.match(/:/g) ?? []).length
  if (colonCount >= 2) {
    const [addrPart, prefixPart, extra] = rule.split('/')
    if (extra !== undefined || !addrPart) return false
    if (!/^[0-9a-fA-F:]+$/.test(addrPart)) return false
    if (prefixPart !== undefined) {
      if (!/^\d{1,3}$/.test(prefixPart) || Number(prefixPart) > 128) return false
    }
    return true
  }

  // IPv4 with optional /prefix and optional :port(-port)
  let hostAndCidr = rule
  let portPart: string | null = null
  const colonIdx = rule.indexOf(':')
  if (colonIdx >= 0) {
    hostAndCidr = rule.slice(0, colonIdx)
    portPart = rule.slice(colonIdx + 1)
    if (!isValidPortSpec(portPart)) return false
  }

  const slashParts = hostAndCidr.split('/')
  if (slashParts.length > 2) return false
  const ipPart = slashParts[0] ?? ''
  if (!isValidIPv4(ipPart)) return false

  if (slashParts.length === 2) {
    const prefixStr = slashParts[1] ?? ''
    if (!/^\d{1,2}$/.test(prefixStr)) return false
    const prefix = Number(prefixStr)
    if (prefix < 0 || prefix > 32) return false
  }

  return true
}

function handleInputUpdate(event: Event) {
  draftRule.value = (event.target as HTMLInputElement).value
  if (validationError.value) {
    validationError.value = ''
  }
}

function addDraftRules(explicitTrigger = true) {
  const raw = draftRule.value.trim()
  if (!raw) {
    if (!explicitTrigger) validationError.value = ''
    return
  }

  const parsed = parseRulesInput(raw)
  if (parsed.length === 0) return

  const validRules: string[] = []
  const invalidRules: string[] = []

  for (const item of parsed) {
    if (isValidSubnetRule(item)) {
      validRules.push(item)
    } else {
      invalidRules.push(item)
    }
  }

  if (validRules.length > 0) {
    const merged = Array.from(new Set([...props.rules, ...validRules]))
    emit('update:rules', merged)
  }

  if (invalidRules.length > 0) {
    draftRule.value = invalidRules.join(', ')
    validationError.value = `格式不合法（${invalidRules[0]}）：请输入有效 IP、CIDR 网段或 IP:端口，例如 10.24.0.0/24 或 192.168.1.50:22`
  } else {
    draftRule.value = ''
    validationError.value = ''
  }
}

function removeRule(rule: string) {
  emit(
    'update:rules',
    props.rules.filter((item) => item !== rule),
  )
}

function addSample(sample: string) {
  validationError.value = ''
  if (!props.rules.includes(sample)) {
    emit('update:rules', [...props.rules, sample])
  }
}

const presetSamples = computed(() => {
  const defaults = ['10.24.0.0/24', '192.168.1.0/24:22', '192.168.1.50:22']
  const combined = [...props.lanSubnets.slice(0, 2), ...defaults]
  return Array.from(new Set(combined)).slice(0, 4)
})

const modeOptions: Array<{
  value: SubnetMode
  title: string
  badge: string
  desc: string
  icon: typeof Ban
}> = [
  {
    value: 'none',
    title: '仅限本机访问（不转发内网）',
    badge: '默认隔离',
    desc: '仅允许访问该节点本机已授权能力，拒绝一切跨网段 TCP 路由转发',
    icon: Ban,
  },
  {
    value: 'lan_auto',
    title: '自动放行节点直连局域网段',
    badge: 'LAN 自动路由',
    desc: '自动识别并放行节点物理网卡所在直连局域网 CIDR 内的主机访问',
    icon: Network,
  },
  {
    value: 'custom_list',
    title: '零信任指定 CIDR 或 IP:端口白名单',
    badge: '最小权限',
    desc: '精确限定允许路由穿透的目标网段、单机 IP 或指定端口（如 :22）',
    icon: ShieldCheck,
  },
]
</script>

<template>
  <div class="space-y-2.5">
    <div class="flex items-center justify-between">
      <span class="text-[12px] font-semibold text-slate-800 dark:text-slate-200">
        {{ context === 'share' ? '内网子网穿透授权范围' : '内网子网路由转发策略' }}
      </span>
      <span
        v-if="mode === 'custom_list'"
        class="font-mono text-[11px] tabular-nums text-slate-500 dark:text-slate-400"
      >
        已配置 {{ rules.length }} 条白名单
      </span>
    </div>

    <!-- Crisp 1px Hairline Mode Selector -->
    <div class="grid gap-2">
      <button
        v-for="opt in modeOptions"
        :key="opt.value"
        type="button"
        @click="emit('update:mode', opt.value)"
        class="group flex items-start gap-3 rounded-[9px] border p-3 text-left transition-colors"
        :class="
          mode === opt.value
            ? 'border-slate-900 bg-slate-900/[0.025] dark:border-emerald-400/50 dark:bg-emerald-400/[0.06]'
            : 'border-slate-900/[0.08] bg-white hover:border-slate-900/[0.16] hover:bg-slate-50/70 dark:border-white/[0.08] dark:bg-[#141820] dark:hover:border-white/[0.15] dark:hover:bg-white/[0.025]'
        "
      >
        <span
          class="mt-0.5 flex h-4 w-4 shrink-0 items-center justify-center rounded-full border transition-colors"
          :class="
            mode === opt.value
              ? 'border-slate-900 bg-slate-900 dark:border-emerald-400 dark:bg-emerald-400'
              : 'border-slate-300 bg-white dark:border-slate-600 dark:bg-[#0B0E13]'
          "
        >
          <span
            v-if="mode === opt.value"
            class="h-1.5 w-1.5 rounded-full bg-white dark:bg-[#090B0E]"
          />
        </span>

        <div class="min-w-0 flex-1">
          <div class="flex flex-wrap items-center gap-2">
            <component
              :is="opt.icon"
              class="h-3.5 w-3.5 shrink-0"
              :class="
                mode === opt.value
                  ? 'text-slate-900 dark:text-emerald-400'
                  : 'text-slate-400 dark:text-slate-500'
              "
            />
            <span class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
              {{ opt.title }}
            </span>
            <span
              class="rounded px-1.5 py-0.5 text-[10.5px] font-medium whitespace-nowrap"
              :class="
                mode === opt.value
                  ? 'bg-slate-900 text-white dark:bg-emerald-400/20 dark:text-emerald-300'
                  : 'bg-slate-100 text-slate-500 dark:bg-white/[0.06] dark:text-slate-400'
              "
            >
              {{ opt.badge }}
            </span>
          </div>
          <p class="mt-0.5 text-[11.5px] leading-relaxed text-slate-500 dark:text-slate-400">
            {{ opt.desc }}
          </p>
        </div>
      </button>
    </div>

    <!-- Detected LAN Subnets Preview -->
    <div
      v-if="mode === 'lan_auto'"
      class="rounded-[9px] border border-slate-900/[0.075] bg-[#F8FAFC] px-3.5 py-2.5 text-[12px] dark:border-white/[0.075] dark:bg-[#0B0E13]"
    >
      <template v-if="lanSubnets.length > 0">
        <div class="text-[11.5px] text-slate-500 dark:text-slate-400">
          节点网卡已自动宣告的直连网段：
        </div>
        <div class="mt-1.5 flex flex-wrap gap-1.5">
          <span
            v-for="cidr in lanSubnets"
            :key="cidr"
            class="inline-flex items-center rounded border border-slate-900/[0.08] bg-white px-2 py-0.5 font-mono text-[11px] font-medium tabular-nums text-slate-800 dark:border-white/[0.09] dark:bg-[#141820] dark:text-slate-200"
          >
            CIDR {{ cidr }}
          </span>
        </div>
      </template>
      <div v-else class="text-[11.5px] text-slate-500 dark:text-slate-400">
        当前节点暂未上报直连局域网段，设备在线连接后将自动识别网卡 CIDR 并动态生效。
      </div>
    </div>

    <!-- Custom CIDR / IP(:Port) Whitelist Editor -->
    <div
      v-if="mode === 'custom_list'"
      class="space-y-2.5 rounded-[9px] border border-slate-900/[0.08] bg-[#F8FAFC] p-3.5 dark:border-white/[0.075] dark:bg-[#0B0E13]"
    >
      <div class="flex items-center justify-between gap-2">
        <label class="text-[12px] font-medium text-slate-700 dark:text-slate-300">
          允许路由访问的 CIDR 网段或目标 IP(:端口)
        </label>
        <button
          v-if="rules.length > 0"
          type="button"
          class="text-[11px] text-slate-500 hover:text-rose-600 dark:text-slate-400 dark:hover:text-rose-400 whitespace-nowrap"
          @click="emit('update:rules', [])"
        >
          清空全部
        </button>
      </div>

      <div class="flex items-center gap-2">
        <input
          :value="draftRule"
          type="text"
          placeholder="输入如 10.24.0.0/24 或 192.168.1.50:22（支持逗号批量粘贴）"
          class="h-[33px] flex-1 rounded-[7px] border bg-white px-3 font-mono text-[12px] tabular-nums text-slate-900 placeholder:font-sans placeholder:text-slate-400 focus:outline-none dark:bg-[#141820] dark:text-slate-100 dark:placeholder:text-slate-500"
          :class="
            validationError
              ? 'border-rose-500/60 focus:border-rose-500 dark:border-rose-400/60'
              : 'border-slate-900/[0.13] focus:border-slate-900 dark:border-white/[0.13] dark:focus:border-emerald-400'
          "
          @input="handleInputUpdate"
          @keydown.enter.prevent="addDraftRules(true)"
          @blur="addDraftRules(false)"
        />
        <button
          type="button"
          class="inline-flex h-[33px] items-center gap-1 rounded-[7px] border border-slate-900/[0.13] bg-white px-3 text-[12px] font-semibold text-slate-900 whitespace-nowrap transition-colors hover:bg-slate-50 dark:border-white/[0.13] dark:bg-[#141820] dark:text-slate-100 dark:hover:bg-white/[0.06]"
          @click="addDraftRules(true)"
        >
          <Plus class="h-3.5 w-3.5" />
          添加规则
        </button>
      </div>

      <p v-if="validationError" class="text-[11.5px] text-rose-600 dark:text-rose-400">
        {{ validationError }}
      </p>

      <!-- Preset Quick-Add Chips -->
      <div class="flex flex-wrap items-center gap-1.5 text-[11px] text-slate-500 dark:text-slate-400">
        <span class="whitespace-nowrap">快捷填入：</span>
        <button
          v-for="sample in presetSamples"
          :key="sample"
          type="button"
          class="inline-flex items-center rounded border border-slate-900/[0.08] bg-white px-2 py-0.5 font-mono text-[11px] tabular-nums text-slate-700 whitespace-nowrap transition-colors hover:border-slate-900/25 hover:text-slate-900 dark:border-white/[0.09] dark:bg-[#141820] dark:text-slate-300 dark:hover:border-emerald-400/40 dark:hover:text-emerald-300"
          @click="addSample(sample)"
        >
          + {{ sample }}
        </button>
      </div>

      <!-- Active Whitelist Rule Tags -->
      <div v-if="rules.length > 0" class="flex flex-wrap gap-1.5 pt-1">
        <span
          v-for="rule in rules"
          :key="rule"
          class="inline-flex items-center gap-1.5 rounded-[6px] border border-slate-900/[0.12] bg-white px-2.5 py-1 font-mono text-[11.5px] font-medium tabular-nums text-slate-800 shadow-[0_1px_1px_rgba(15,23,42,0.03)] dark:border-emerald-400/25 dark:bg-[#141820] dark:text-slate-100 dark:shadow-none"
        >
          <span>{{ rule }}</span>
          <button
            type="button"
            class="rounded p-0.5 text-slate-400 transition-colors hover:bg-rose-50 hover:text-rose-600 dark:hover:bg-rose-500/15 dark:hover:text-rose-400"
            :aria-label="`移除规则 ${rule}`"
            @click="removeRule(rule)"
          >
            <X class="h-3 w-3" />
          </button>
        </span>
      </div>
      <p v-else class="text-[11.5px] text-amber-600 dark:text-amber-400">
        白名单当前为空：请至少添加一条 CIDR 网段或 IP 规则，否则所有跨子网连接请求将被默认拦截。
      </p>
    </div>
  </div>
</template>
