<script setup lang="ts">
import { computed } from 'vue'
import { Globe, KeyRound, ShieldCheck, Users } from 'lucide-vue-next'
import type {
  AuditChainVerification,
  ConnectorStatus,
  LicenseStatus,
  RelayRegionInfo,
  TeamSummary,
} from '@/types/team'
import { getLicenseTierMeta } from '@/components/team/teamFormat'
import { Card } from '@/components/ui/card'

export type GovernanceTab = 'members' | 'audit' | 'relays' | 'license'

const props = defineProps<{
  activeTeam: TeamSummary | null
  teamCount: number
  memberCount: number
  auditCount: number
  auditVerification: AuditChainVerification | null
  relays: RelayRegionInfo[]
  connectors: ConnectorStatus[]
  isAdmin: boolean
  license: LicenseStatus | null
  licenseUnavailable: boolean
}>()

const emit = defineEmits<{
  (e: 'select-tab', tab: GovernanceTab): void
}>()

const healthyRelayCount = computed(() => props.relays.filter((r) => r.healthy).length)
const bestRelayRtt = computed(() => {
  const rtts = props.relays
    .filter((r) => r.healthy && r.rttMsHint > 0)
    .map((r) => r.rttMsHint)
  return rtts.length > 0 ? Math.min(...rtts) : null
})
const configuredConnectorCount = computed(
  () => props.connectors.filter((c) => c.configured).length,
)

function select(tab: GovernanceTab) {
  emit('select-tab', tab)
}
</script>

<template>
  <section class="grid grid-cols-1 gap-3.5 sm:grid-cols-2 xl:grid-cols-4">
    <Card
      role="button"
      tabindex="0"
      class="cursor-pointer gap-1.5 border-t-2 border-t-indigo-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25 focus-visible:ring-2 focus-visible:ring-ring focus-visible:outline-none"
      @click="select('members')"
      @keydown.enter.prevent="select('members')"
      @keydown.space.prevent="select('members')"
    >
      <div class="flex items-center justify-between text-xs text-muted-foreground">
        <span class="font-medium">当前团队成员</span>
        <Users class="size-3.5 text-indigo-500" />
      </div>
      <div class="flex items-baseline gap-2 tabular-nums">
        <span class="text-xl font-semibold tracking-tight text-foreground">
          {{ activeTeam ? memberCount || activeTeam.memberCount : 0 }}
        </span>
        <span class="mono text-xs text-muted-foreground">
          {{ activeTeam ? `角色 ${activeTeam.myRole} · 共 ${teamCount} 个团队` : '尚未创建团队' }}
        </span>
      </div>
    </Card>

    <Card
      role="button"
      tabindex="0"
      class="cursor-pointer gap-1.5 border-t-2 border-t-emerald-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25 focus-visible:ring-2 focus-visible:ring-ring focus-visible:outline-none"
      @click="select('audit')"
      @keydown.enter.prevent="select('audit')"
      @keydown.space.prevent="select('audit')"
    >
      <div class="flex items-center justify-between text-xs text-muted-foreground">
        <span class="font-medium">SHA-256 审计链</span>
        <ShieldCheck class="size-3.5 text-emerald-500" />
      </div>
      <div class="flex items-baseline gap-2 tabular-nums">
        <span class="text-xl font-semibold tracking-tight text-foreground">
          {{ auditVerification ? (auditVerification.valid ? '已校验' : '异常') : auditCount }}
        </span>
        <span class="mono text-xs text-muted-foreground">
          {{
            auditVerification
              ? auditVerification.valid
                ? `head #${auditVerification.headSeq}`
                : `断裂 #${auditVerification.firstBrokenSeq}`
              : '已加载条目 · 点击校验'
          }}
        </span>
      </div>
    </Card>

    <Card
      role="button"
      tabindex="0"
      class="cursor-pointer gap-1.5 border-t-2 border-t-sky-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25 focus-visible:ring-2 focus-visible:ring-ring focus-visible:outline-none"
      @click="select('relays')"
      @keydown.enter.prevent="select('relays')"
      @keydown.space.prevent="select('relays')"
    >
      <div class="flex items-center justify-between text-xs text-muted-foreground">
        <span class="font-medium">多区域中继与连接器</span>
        <Globe class="size-3.5 text-sky-500" />
      </div>
      <div class="flex items-baseline gap-2 tabular-nums">
        <span class="text-xl font-semibold tracking-tight text-foreground">
          {{ healthyRelayCount }} / {{ relays.length }}
        </span>
        <span class="mono text-xs text-muted-foreground">
          {{ bestRelayRtt !== null ? `最低 ${bestRelayRtt} ms` : '健康区域' }} · 连接器 {{ configuredConnectorCount }}/2
        </span>
      </div>
    </Card>

    <Card
      role="button"
      tabindex="0"
      class="cursor-pointer gap-1.5 border-t-2 border-t-amber-500/70 px-4 py-3.5 transition-colors hover:bg-muted/25 focus-visible:ring-2 focus-visible:ring-ring focus-visible:outline-none"
      @click="select('license')"
      @keydown.enter.prevent="select('license')"
      @keydown.space.prevent="select('license')"
    >
      <div class="flex items-center justify-between text-xs text-muted-foreground">
        <span class="font-medium">离线授权与节点配额</span>
        <KeyRound class="size-3.5 text-amber-500" />
      </div>
      <div class="flex items-baseline gap-2 tabular-nums">
        <span class="text-xl font-semibold tracking-tight text-foreground">
          {{ !isAdmin ? '受限' : license ? `${license.activeNodes} / ${license.effectiveMaxNodes}` : '—' }}
        </span>
        <span class="mono text-xs text-muted-foreground">
          {{
            !isAdmin
              ? '仅管理员可见'
              : license
                ? getLicenseTierMeta(license.tier).label
                : licenseUnavailable
                  ? '接口未启用'
                  : '读取中'
          }}
        </span>
      </div>
    </Card>
  </section>
</template>
