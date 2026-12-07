<script setup lang="ts">
import { computed, onUnmounted, ref, watch } from 'vue'
import { Check, Copy, KeyRound, Plus, ShieldCheck, Webhook } from 'lucide-vue-next'
import type { ConnectorProvider, ConnectorStatus, TeamSummary } from '@/types/team'
import { useToast } from '@/composables/useToast'
import {
  canManageTeam,
  connectorWebhookUrl,
  copyToClipboard,
  formatRelativeUnixMs,
} from '@/components/team/teamFormat'
import ConnectorSecretDialog from '@/components/team/ConnectorSecretDialog.vue'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import { Skeleton } from '@/components/ui/skeleton'

interface ProviderDescriptor {
  provider: ConnectorProvider
  title: string
  signatureHeader: string
  description: string
}

const PROVIDERS: ProviderDescriptor[] = [
  {
    provider: 'slack',
    title: 'Slack',
    signatureHeader: 'X-Slack-Signature (v0 HMAC-SHA256)',
    description: '接收 /airtty status|triage|gate 只读巡检命令与事件摘要，自动防重放 (≤300s) 并写入团队审计链。',
  },
  {
    provider: 'linear',
    title: 'Linear',
    signatureHeader: 'Linear-Signature (HMAC-SHA256 hex)',
    description: '监听提及 @airtty triage 的 Issue / Comment 回调，返回脱敏巡检上下文并写入团队审计链。',
  },
]

const props = defineProps<{
  team: TeamSummary | null
  connectors: ConnectorStatus[]
  loading: boolean
  errorMsg: string
}>()

const emit = defineEmits<{
  (e: 'refresh'): void
  (e: 'create-team'): void
}>()

const { toast } = useToast()

const modalOpen = ref(false)
const activeProvider = ref<ConnectorProvider>('slack')
const copiedProvider = ref<string | null>(null)
let copyTimer: number | null = null

const canManage = computed(() => canManageTeam(props.team?.myRole))

const providerCards = computed(() =>
  PROVIDERS.map((meta) => {
    const matched = props.connectors.find((c) => c.provider === meta.provider)
    return {
      ...meta,
      configured: Boolean(matched?.configured),
      lastEventAtUnixMs: matched?.lastEventAtUnixMs ?? 0,
      lastStatus: matched?.lastStatus?.trim() || '',
      webhookUrl: props.team ? connectorWebhookUrl(meta.provider, props.team.id) : '',
    }
  }),
)

watch(
  () => props.team?.id,
  () => {
    modalOpen.value = false
  },
)

onUnmounted(() => {
  if (copyTimer !== null) {
    window.clearTimeout(copyTimer)
    copyTimer = null
  }
})

function openRotateModal(provider: ConnectorProvider) {
  if (!canManage.value) return
  activeProvider.value = provider
  modalOpen.value = true
}

async function handleCopyWebhook(provider: ConnectorProvider, url: string) {
  const ok = await copyToClipboard(url)
  if (!ok) {
    toast({ title: '复制 Webhook 地址失败', variant: 'destructive' })
    return
  }
  copiedProvider.value = provider
  if (copyTimer !== null) window.clearTimeout(copyTimer)
  copyTimer = window.setTimeout(() => {
    if (copiedProvider.value === provider) copiedProvider.value = null
  }, 1800)
  toast({ title: `已复制 ${provider === 'slack' ? 'Slack' : 'Linear'} 回调 URL`, variant: 'success' }, 1800)
}

function handleSecretSaved(provider: ConnectorProvider) {
  toast({
    title: `${provider === 'slack' ? 'Slack' : 'Linear'} 签名密钥已轮换`,
    description: '明文密钥已安全清除，服务端仅以受保护状态保存。',
    variant: 'success',
  })
  emit('refresh')
}
</script>

<template>
  <section class="space-y-4">
    <div>
      <h2 class="text-base font-semibold text-foreground">双向巡检连接器 (Slack / Linear)</h2>
      <p class="mt-0.5 text-sm text-muted-foreground">
        通过 HMAC-SHA256 签名验证入站 Webhook，明文密钥绝不会在任何 GET 响应或日志中回显。
      </p>
    </div>

    <div
      class="flex items-start gap-2.5 rounded-lg border border-emerald-500/25 bg-emerald-500/6 px-3.5 py-2.5 text-xs text-foreground dark:border-emerald-400/25"
    >
      <ShieldCheck class="mt-0.5 size-4 shrink-0 text-emerald-600 dark:text-emerald-400" />
      <p class="leading-relaxed">
        <strong>安全边界说明：</strong>
        Slack 与 Linear 连接器仅用于只读巡检、状态查询与审计入链，<strong>绝不会绕过 AirTTY 的 Ed25519 Tier C 强审批门禁</strong>。高危操作仍须由授权设备在本地完成密码学签名。
      </p>
    </div>

    <div
      v-if="!team"
      class="flex flex-col items-center justify-center rounded-lg border border-dashed px-6 py-10 text-center"
    >
      <Webhook class="mb-2 size-5 text-muted-foreground" />
      <p class="text-sm font-medium text-foreground">请先创建或选择团队以管理连接器</p>
      <Button class="mt-3" size="sm" variant="outline" @click="emit('create-team')">
        <Plus class="size-3.5" />
        新建团队
      </Button>
    </div>

    <template v-else>
      <Alert v-if="errorMsg" variant="destructive">
        <AlertDescription>{{ errorMsg }}</AlertDescription>
      </Alert>

      <div v-if="loading && connectors.length === 0" class="grid grid-cols-1 gap-4 lg:grid-cols-2">
        <Skeleton class="h-44 w-full rounded-lg" />
        <Skeleton class="h-44 w-full rounded-lg" />
      </div>

      <div v-else class="grid grid-cols-1 gap-4 lg:grid-cols-2">
        <div
          v-for="item in providerCards"
          :key="item.provider"
          class="flex flex-col justify-between gap-4 rounded-lg border bg-card/50 p-4"
        >
          <div class="space-y-2.5">
            <div class="flex items-center justify-between gap-2">
              <div>
                <h3 class="text-sm font-semibold text-foreground">{{ item.title }}</h3>
                <p class="mono text-[11px] text-muted-foreground">{{ item.signatureHeader }}</p>
              </div>
              <span
                :class="[
                  'inline-flex items-center rounded-full border px-2.5 py-0.5 text-xs font-medium',
                  item.configured
                    ? 'border-emerald-500/30 bg-emerald-500/12 text-emerald-700 dark:text-emerald-300'
                    : 'border-border bg-secondary text-secondary-foreground',
                ]"
              >
                {{ item.configured ? '已配置密钥' : '未配置' }}
              </span>
            </div>

            <p class="text-xs leading-relaxed text-muted-foreground">{{ item.description }}</p>

            <div class="space-y-1">
              <div class="text-[11px] font-medium text-muted-foreground">只读巡检 Webhook URL</div>
              <div class="flex items-center gap-1.5 rounded-md border bg-muted/40 px-2.5 py-1.5">
                <code class="mono min-w-0 flex-1 truncate text-[11px] text-foreground">{{ item.webhookUrl }}</code>
                <Button
                  type="button"
                  variant="ghost"
                  size="icon-xs"
                  :aria-label="`复制 ${item.title} Webhook URL`"
                  @click="handleCopyWebhook(item.provider, item.webhookUrl)"
                >
                  <Check v-if="copiedProvider === item.provider" class="size-3 text-emerald-600 dark:text-emerald-400" />
                  <Copy v-else class="size-3 text-muted-foreground" />
                </Button>
              </div>
            </div>
          </div>

          <div class="flex flex-wrap items-center justify-between gap-2 border-t pt-3">
            <div class="text-xs text-muted-foreground tabular-nums">
              最近事件：{{ formatRelativeUnixMs(item.lastEventAtUnixMs) }}
              <span v-if="item.lastStatus" class="mono text-foreground">· {{ item.lastStatus }}</span>
            </div>
            <Button v-if="canManage" type="button" variant="outline" size="sm" @click="openRotateModal(item.provider)">
              <KeyRound class="size-3.5" />
              {{ item.configured ? '轮换签名密钥' : '配置签名密钥' }}
            </Button>
            <span v-else class="text-xs text-muted-foreground">仅 owner / admin 可轮换</span>
          </div>
        </div>
      </div>

      <ConnectorSecretDialog
        v-model:open="modalOpen"
        :team-id="team.id"
        :provider="activeProvider"
        @saved="handleSecretSaved"
      />
    </template>
  </section>
</template>
