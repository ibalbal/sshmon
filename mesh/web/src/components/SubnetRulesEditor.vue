<script setup lang="ts">
import { computed, ref } from 'vue'
import { Plus, X } from 'lucide-vue-next'
import type { SubnetMode } from '@/types/api'
import { parseRulesInput } from '@/lib/utils'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs'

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

function handleDraftChange(val: string | number) {
  draftRule.value = String(val)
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

const activeDescription = computed(() => {
  switch (props.mode) {
    case 'lan_auto':
      return '自动识别并放行节点物理网卡所在直连局域网 CIDR 内的主机访问。'
    case 'custom_list':
      return '零信任最小权限：仅放行下方白名单指定的 CIDR 网段、单机 IP 或目标端口。'
    default:
      return '仅允许访问该节点本机已授权能力，拒绝一切跨网段 TCP 路由转发。'
  }
})
</script>

<template>
  <div class="space-y-3">
    <div class="flex items-center justify-between gap-2">
      <Label class="text-sm font-medium text-foreground">
        {{ context === 'share' ? '内网子网穿透授权范围' : '内网子网路由转发策略' }}
      </Label>
      <span
        v-if="mode === 'custom_list'"
        class="font-mono text-xs tabular-nums text-muted-foreground"
      >
        已配置 {{ rules.length }} 条白名单
      </span>
    </div>

    <Tabs
      :model-value="mode"
      class="w-full gap-2.5"
      @update:model-value="(v) => emit('update:mode', String(v) as SubnetMode)"
    >
      <TabsList class="grid w-full grid-cols-3">
        <TabsTrigger value="none" class="text-xs">仅限本机</TabsTrigger>
        <TabsTrigger value="lan_auto" class="text-xs">LAN 自动路由</TabsTrigger>
        <TabsTrigger value="custom_list" class="text-xs">CIDR 白名单</TabsTrigger>
      </TabsList>
    </Tabs>

    <p class="text-xs leading-relaxed text-muted-foreground">
      {{ activeDescription }}
    </p>

    <!-- Detected LAN Subnets Preview -->
    <div v-if="mode === 'lan_auto'" class="space-y-2 pt-0.5">
      <template v-if="lanSubnets.length > 0">
        <div class="text-xs text-muted-foreground">已上报直连局域网段：</div>
        <div class="flex flex-wrap gap-1.5">
          <Badge
            v-for="cidr in lanSubnets"
            :key="cidr"
            variant="outline"
            class="font-mono text-[11px] font-normal tabular-nums"
          >
            {{ cidr }}
          </Badge>
        </div>
      </template>
      <p v-else class="text-xs text-muted-foreground">
        当前节点暂未上报直连局域网段，设备在线连接后将自动识别网卡 CIDR 并动态生效。
      </p>
    </div>

    <!-- Custom CIDR / IP(:Port) Whitelist Editor -->
    <div v-if="mode === 'custom_list'" class="space-y-3 pt-0.5">
      <div class="flex items-center gap-2">
        <Input
          :model-value="draftRule"
          type="text"
          placeholder="10.24.0.0/24 或 192.168.1.50:22"
          class="flex-1 font-mono text-xs tabular-nums placeholder:font-sans"
          :aria-invalid="Boolean(validationError)"
          @update:model-value="handleDraftChange"
          @keydown.enter.prevent="addDraftRules(true)"
          @blur="addDraftRules(false)"
        />
        <Button type="button" variant="outline" size="default" @click="addDraftRules(true)">
          <Plus class="size-4" />
          添加
        </Button>
      </div>

      <p v-if="validationError" class="text-xs text-destructive">
        {{ validationError }}
      </p>

      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="flex flex-wrap items-center gap-1.5 text-xs text-muted-foreground">
          <span>快捷填入：</span>
          <Button
            v-for="sample in presetSamples"
            :key="sample"
            type="button"
            variant="outline"
            size="xs"
            class="font-mono text-[11px] font-normal tabular-nums"
            @click="addSample(sample)"
          >
            + {{ sample }}
          </Button>
        </div>

        <Button
          v-if="rules.length > 0"
          type="button"
          variant="ghost"
          size="xs"
          class="text-muted-foreground hover:text-destructive"
          @click="emit('update:rules', [])"
        >
          清空全部
        </Button>
      </div>

      <div v-if="rules.length > 0" class="flex flex-wrap gap-1.5">
        <Badge
          v-for="rule in rules"
          :key="rule"
          variant="secondary"
          class="gap-1 py-1 pr-1 pl-2.5 font-mono text-xs font-normal tabular-nums"
        >
          <span>{{ rule }}</span>
          <Button
            type="button"
            variant="ghost"
            size="icon-xs"
            class="size-4 rounded-full text-muted-foreground hover:text-foreground"
            :aria-label="`移除规则 ${rule}`"
            @click="removeRule(rule)"
          >
            <X class="size-3" />
          </Button>
        </Badge>
      </div>
      <p v-else class="text-xs text-muted-foreground">
        白名单当前为空：请至少添加一条 CIDR 网段或 IP 规则，否则跨子网连接请求将被默认拦截。
      </p>
    </div>
  </div>
</template>
