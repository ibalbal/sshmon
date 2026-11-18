<script setup lang="ts">
import { ref } from 'vue'
import { Plus, X, Network, ShieldCheck, Ban } from 'lucide-vue-next'
import type { SubnetMode } from '@/types/api'
import { parseRulesInput } from '@/lib/utils'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Badge } from '@/components/ui/badge'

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

function addDraftRules() {
  const parsed = parseRulesInput(draftRule.value)
  if (parsed.length === 0) return
  const merged = Array.from(new Set([...props.rules, ...parsed]))
  emit('update:rules', merged)
  draftRule.value = ''
}

function removeRule(rule: string) {
  emit(
    'update:rules',
    props.rules.filter((item) => item !== rule),
  )
}

function addSample(sample: string) {
  if (!props.rules.includes(sample)) {
    emit('update:rules', [...props.rules, sample])
  }
}

const modeOptions: Array<{
  value: SubnetMode
  title: string
  desc: string
  icon: typeof Ban
}> = [
  {
    value: 'none',
    title: '不允许连接其他内网机器',
    desc: '仅允许访问该节点本机授权能力，拒绝所有内网 TCP 转发',
    icon: Ban,
  },
  {
    value: 'lan_auto',
    title: '允许节点所在局域网段',
    desc: '自动放行节点物理网卡直连局域网 CIDR 内的主机访问',
    icon: Network,
  },
  {
    value: 'custom_list',
    title: '仅允许指定网段或 IP(:端口)',
    desc: '零信任最小权限白名单，精确到 IP、CIDR 或指定端口（如 :22）',
    icon: ShieldCheck,
  },
]
</script>

<template>
  <div class="space-y-3">
    <Label class="text-xs font-semibold">
      {{ context === 'share' ? '内网子网穿透授权范围 (Subnet Access)' : '子网路由转发范围 (Subnet Policy)' }}
    </Label>

    <div class="grid gap-2">
      <button
        v-for="opt in modeOptions"
        :key="opt.value"
        type="button"
        @click="emit('update:mode', opt.value)"
        class="flex items-start gap-3 rounded-lg border p-3 text-left transition-all"
        :class="
          mode === opt.value
            ? 'border-primary bg-primary/8 ring-1 ring-primary/40'
            : 'border-border bg-background/50 hover:bg-muted/50'
        "
      >
        <component
          :is="opt.icon"
          class="mt-0.5 h-4 w-4 shrink-0"
          :class="mode === opt.value ? 'text-primary' : 'text-muted-foreground'"
        />
        <div class="min-w-0 flex-1">
          <div class="text-sm font-medium text-foreground">{{ opt.title }}</div>
          <div class="mt-0.5 text-xs text-muted-foreground">{{ opt.desc }}</div>
        </div>
      </button>
    </div>

    <div
      v-if="mode === 'lan_auto' && lanSubnets.length > 0"
      class="rounded-lg border border-border bg-muted/40 p-3 text-xs"
    >
      <span class="text-muted-foreground">节点自动探测到的局域网段：</span>
      <div class="mt-1.5 flex flex-wrap gap-1.5">
        <Badge v-for="cidr in lanSubnets" :key="cidr" variant="secondary" class="font-mono">
          {{ cidr }}
        </Badge>
      </div>
    </div>

    <div
      v-if="mode === 'custom_list'"
      class="space-y-2.5 rounded-lg border border-border bg-muted/30 p-3.5"
    >
      <Label class="text-xs">允许访问的 CIDR / IP(:端口) 白名单规则</Label>
      <div class="flex gap-2">
        <Input
          v-model="draftRule"
          placeholder="例如: 192.168.1.50:22, 10.0.0.0/24 (支持逗号分隔批量粘贴)"
          class="font-mono text-xs"
          @keydown.enter.prevent="addDraftRules"
          @blur="addDraftRules"
        />
        <Button type="button" variant="secondary" size="sm" class="h-9 px-3" @click="addDraftRules">
          <Plus class="h-4 w-4" />
          添加
        </Button>
      </div>

      <div class="flex flex-wrap items-center gap-1.5 text-[11px] text-muted-foreground">
        <span>快捷示例：</span>
        <button
          v-for="sample in ['192.168.1.50:22', '192.168.1.0/24:22', '10.0.0.0/24']"
          :key="sample"
          type="button"
          class="rounded border border-border bg-background px-1.5 py-0.5 font-mono hover:border-primary/50 hover:text-foreground"
          @click="addSample(sample)"
        >
          + {{ sample }}
        </button>
      </div>

      <div v-if="rules.length > 0" class="flex flex-wrap gap-1.5 pt-1">
        <span
          v-for="rule in rules"
          :key="rule"
          class="inline-flex items-center gap-1.5 rounded-md border border-primary/30 bg-primary/10 px-2.5 py-1 font-mono text-xs text-foreground"
        >
          {{ rule }}
          <button
            type="button"
            class="rounded-xs text-muted-foreground hover:text-destructive"
            @click="removeRule(rule)"
          >
            <X class="h-3 w-3" />
          </button>
        </span>
      </div>
      <p v-else class="text-xs text-amber-500">
        当前白名单为空：请至少添加一条目标 IP 或 CIDR 规则，否则所有内网转发请求将被拒绝。
      </p>
    </div>
  </div>
</template>
