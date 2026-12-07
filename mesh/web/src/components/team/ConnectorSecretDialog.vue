<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { Eye, EyeOff, KeyRound } from 'lucide-vue-next'
import { teamApi } from '@/lib/teamApi'
import type { ConnectorProvider } from '@/types/team'
import {
  CONNECTOR_SECRET_MAX_BYTES,
  CONNECTOR_SECRET_MIN_BYTES,
  formatErrorMessage,
  utf8ByteLength,
} from '@/components/team/teamFormat'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'

const props = defineProps<{
  open: boolean
  teamId: string
  provider: ConnectorProvider
}>()

const emit = defineEmits<{
  (e: 'update:open', value: boolean): void
  (e: 'saved', provider: ConnectorProvider): void
}>()

const signingSecret = ref('')
const revealSecret = ref(false)
const saving = ref(false)
const saveError = ref('')
let submitGen = 0

const providerLabel = computed(() => (props.provider === 'slack' ? 'Slack' : 'Linear'))
const secretBytes = computed(() => utf8ByteLength(signingSecret.value))

const secretError = computed(() => {
  if (!signingSecret.value) return ''
  if (secretBytes.value < CONNECTOR_SECRET_MIN_BYTES) {
    return `签名密钥长度至少为 ${CONNECTOR_SECRET_MIN_BYTES} 字节 (UTF-8)`
  }
  if (secretBytes.value > CONNECTOR_SECRET_MAX_BYTES) {
    return `签名密钥 UTF-8 字节数不得超过 ${CONNECTOR_SECRET_MAX_BYTES} 字节`
  }
  return ''
})

const canSave = computed(
  () =>
    !saving.value &&
    Boolean(props.teamId) &&
    secretBytes.value >= CONNECTOR_SECRET_MIN_BYTES &&
    secretBytes.value <= CONNECTOR_SECRET_MAX_BYTES,
)

function clearSecret() {
  signingSecret.value = ''
  revealSecret.value = false
  saveError.value = ''
}

watch(
  () => [props.open, props.teamId, props.provider],
  () => {
    submitGen++
    saving.value = false
    clearSecret()
  },
)

onBeforeUnmount(() => {
  submitGen++
  clearSecret()
})

function handleOpenChange(next: boolean) {
  if (!next && saving.value) return
  emit('update:open', next)
}

async function handleSave() {
  if (!canSave.value) return
  const teamId = props.teamId
  const payload = signingSecret.value
  const provider = props.provider
  const gen = ++submitGen
  saving.value = true
  saveError.value = ''
  try {
    await teamApi.rotateConnectorSecret(teamId, provider, {
      signingSecret: payload,
    })
    if (gen !== submitGen) return
    clearSecret()
    emit('update:open', false)
    emit('saved', provider)
  } catch (err) {
    if (gen !== submitGen) return
    saveError.value = formatErrorMessage(err, '保存签名密钥失败')
  } finally {
    if (gen === submitGen) saving.value = false
  }
}
</script>

<template>
  <Dialog :open="open" @update:open="handleOpenChange">
    <DialogContent class="sm:max-w-[440px]">
      <DialogHeader>
        <DialogTitle>{{ providerLabel }} 签名密钥轮换</DialogTitle>
        <DialogDescription>
          保存后旧签名密钥立即失效，输入框内容将在提交完成后自动清空且不可回读。连接器仅执行只读巡检，绝不绕过 Ed25519 Tier C 审批。
        </DialogDescription>
      </DialogHeader>

      <form class="space-y-4 py-1" @submit.prevent="handleSave">
        <div class="space-y-1.5">
          <Label for="connector-signing-secret">Signing Secret</Label>
          <div class="relative">
            <Input
              id="connector-signing-secret"
              v-model="signingSecret"
              :type="revealSecret ? 'text' : 'password'"
              class="mono pr-9"
              placeholder="至少 16 字节 (UTF-8) 的 HMAC 签名密钥"
              autocomplete="new-password"
              spellcheck="false"
              :aria-invalid="Boolean(secretError)"
              :disabled="saving"
            />
            <Button
              type="button"
              variant="ghost"
              size="icon-xs"
              class="absolute top-1/2 right-1.5 -translate-y-1/2 text-muted-foreground"
              :aria-label="revealSecret ? '隐藏密钥' : '显示密钥'"
              @click="revealSecret = !revealSecret"
            >
              <EyeOff v-if="revealSecret" class="size-3.5" />
              <Eye v-else class="size-3.5" />
            </Button>
          </div>
          <p v-if="secretError" class="text-xs text-destructive">{{ secretError }}</p>
          <p v-else class="text-xs text-muted-foreground tabular-nums">
            已输入 {{ secretBytes }} / {{ CONNECTOR_SECRET_MAX_BYTES }} 字节（要求 {{ CONNECTOR_SECRET_MIN_BYTES }}-{{ CONNECTOR_SECRET_MAX_BYTES }} UTF-8 字节）
          </p>
        </div>

        <Alert v-if="saveError" variant="destructive">
          <AlertDescription>{{ saveError }}</AlertDescription>
        </Alert>

        <DialogFooter class="gap-2 pt-1">
          <Button type="button" variant="outline" :disabled="saving" @click="emit('update:open', false)">
            取消
          </Button>
          <Button type="submit" :disabled="!canSave">
            <KeyRound class="size-3.5" />
            {{ saving ? '保存中...' : '保存并清空输入' }}
          </Button>
        </DialogFooter>
      </form>
    </DialogContent>
  </Dialog>
</template>
