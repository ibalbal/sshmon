<script setup lang="ts">
import { computed, onBeforeUnmount, ref, watch } from 'vue'
import { AlertTriangle, Plus } from 'lucide-vue-next'
import { teamApi } from '@/lib/teamApi'
import { RELAY_REGION_CODE_PATTERN, formatErrorMessage, isLicenseUpgradeError, validateRelayEndpointUrl } from '@/components/team/teamFormat'
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'

const props = defineProps<{
  open: boolean
}>()

const emit = defineEmits<{
  (e: 'update:open', value: boolean): void
  (e: 'created', regionCode: string): void
  (e: 'open-license'): void
}>()

const regionCode = ref('')
const displayName = ref('')
const endpointUrl = ref('')
const udpRelayHost = ref('')
const udpRelayPort = ref('0')
const weight = ref('100')
const rttMsHint = ref('0')
const submitting = ref(false)
const errorMsg = ref('')
const needsLicense = ref(false)
let submitGen = 0

watch(
  () => props.open,
  (isOpen) => {
    submitGen++
    submitting.value = false
    if (isOpen) {
      regionCode.value = ''
      displayName.value = ''
      endpointUrl.value = ''
      udpRelayHost.value = ''
      udpRelayPort.value = '0'
      weight.value = '100'
      rttMsHint.value = '0'
      errorMsg.value = ''
      needsLicense.value = false
    }
  },
)
onBeforeUnmount(() => {
  submitGen++
})

const normalizedCode = computed(() => regionCode.value.trim().toLowerCase())
const codeError = computed(() => {
  if (!regionCode.value) return ''
  if (!RELAY_REGION_CODE_PATTERN.test(normalizedCode.value)) {
    return '格式如 ap-east、us-west-1（小写字母开头，可含连字符与数字）'
  }
  return ''
})

const endpointCheck = computed(() =>
  endpointUrl.value ? validateRelayEndpointUrl(endpointUrl.value) : null,
)
const endpointError = computed(() =>
  endpointCheck.value && !endpointCheck.value.valid ? endpointCheck.value.message : '',
)

const parsedPort = computed(() => Number(udpRelayPort.value || 0))
const portError = computed(() => {
  if (!Number.isInteger(parsedPort.value) || parsedPort.value < 0 || parsedPort.value > 65535) {
    return 'UDP 端口需为 0 至 65535 整数（0 表示未启用）'
  }
  return ''
})

const parsedWeight = computed(() => Number(weight.value))
const weightError = computed(() => {
  if (!Number.isInteger(parsedWeight.value) || parsedWeight.value < 1 || parsedWeight.value > 1000) {
    return '调度权重需为 1 至 1000 整数'
  }
  return ''
})

const parsedRtt = computed(() => Number(rttMsHint.value || 0))
const rttError = computed(() => {
  if (!Number.isInteger(parsedRtt.value) || parsedRtt.value < 0 || parsedRtt.value > 60000) {
    return 'RTT 参考值需为 0 至 60000 ms'
  }
  return ''
})

const canSubmit = computed(
  () =>
    !submitting.value &&
    RELAY_REGION_CODE_PATTERN.test(normalizedCode.value) &&
    displayName.value.trim().length >= 1 &&
    displayName.value.trim().length <= 80 &&
    Boolean(endpointCheck.value?.valid) &&
    !portError.value &&
    !weightError.value &&
    !rttError.value,
)

function handleOpenChange(next: boolean) {
  if (!next && submitting.value) return
  emit('update:open', next)
}

async function handleSubmit() {
  if (!canSubmit.value || !endpointCheck.value?.valid) return
  const code = normalizedCode.value
  const gen = ++submitGen
  submitting.value = true
  errorMsg.value = ''
  needsLicense.value = false
  try {
    await teamApi.createAdminRelay({
      regionCode: code,
      displayName: displayName.value.trim(),
      endpointUrl: endpointCheck.value.normalized,
      udpRelayHost: udpRelayHost.value.trim() || undefined,
      udpRelayPort: parsedPort.value,
      weight: parsedWeight.value,
      healthy: true,
      rttMsHint: parsedRtt.value,
    })
    if (gen !== submitGen) return
    emit('created', code)
    emit('update:open', false)
  } catch (err) {
    if (gen !== submitGen) return
    needsLicense.value = isLicenseUpgradeError(err)
    errorMsg.value = formatErrorMessage(
      err,
      needsLicense.value
        ? '注册第 2 个及以上中继区域需要 Team 或 Enterprise 离线授权。'
        : '注册中继区域失败',
    )
  } finally {
    if (gen === submitGen) submitting.value = false
  }
}

function goLicense() {
  emit('update:open', false)
  emit('open-license')
}
</script>

<template>
  <Dialog :open="open" @update:open="handleOpenChange">
    <DialogContent class="sm:max-w-[490px]">
      <DialogHeader>
        <DialogTitle>注册多区域中继节点</DialogTitle>
        <DialogDescription>
          添加 AirTTY 零知识加密中继区域，服务端将校验公网可达性与 SSRF 安全规则。
        </DialogDescription>
      </DialogHeader>

      <form class="space-y-3.5 py-1" @submit.prevent="handleSubmit">
        <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <div class="space-y-1.5">
            <Label for="relay-region-code">区域代码</Label>
            <Input
              id="relay-region-code"
              :model-value="regionCode"
              class="mono"
              placeholder="ap-northeast"
              :aria-invalid="Boolean(codeError)"
              :disabled="submitting"
              @update:model-value="regionCode = String($event).toLowerCase()"
            />
            <p v-if="codeError" class="text-xs text-destructive">{{ codeError }}</p>
          </div>
          <div class="space-y-1.5">
            <Label for="relay-display-name">显示名称</Label>
            <Input
              id="relay-display-name"
              v-model="displayName"
              maxlength="80"
              placeholder="Tokyo · 亚太东北"
              :disabled="submitting"
            />
          </div>
        </div>

        <div class="space-y-1.5">
          <Label for="relay-endpoint-url">中继入口 URL</Label>
          <Input
            id="relay-endpoint-url"
            v-model="endpointUrl"
            class="mono"
            placeholder="wss://relay-tyo.example.com/relay"
            :aria-invalid="Boolean(endpointError)"
            :disabled="submitting"
          />
          <p v-if="endpointError" class="text-xs text-destructive">{{ endpointError }}</p>
          <p v-else class="text-xs text-muted-foreground">仅支持 https:// 或 wss://，禁止内嵌凭据与内网地址。</p>
        </div>

        <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <div class="space-y-1.5">
            <Label for="relay-udp-host">SMUR UDP 主机（可选）</Label>
            <Input
              id="relay-udp-host"
              v-model="udpRelayHost"
              class="mono"
              placeholder="relay-tyo.example.com"
              :disabled="submitting"
            />
          </div>
          <div class="space-y-1.5">
            <Label for="relay-udp-port">UDP 端口</Label>
            <Input
              id="relay-udp-port"
              v-model="udpRelayPort"
              type="number"
              min="0"
              max="65535"
              class="mono"
              :aria-invalid="Boolean(portError)"
              :disabled="submitting"
            />
            <p v-if="portError" class="text-xs text-destructive">{{ portError }}</p>
          </div>
        </div>

        <div class="grid grid-cols-1 gap-3 sm:grid-cols-2">
          <div class="space-y-1.5">
            <Label for="relay-weight">调度权重 (1-1000)</Label>
            <Input
              id="relay-weight"
              v-model="weight"
              type="number"
              min="1"
              max="1000"
              class="mono"
              :aria-invalid="Boolean(weightError)"
              :disabled="submitting"
            />
            <p v-if="weightError" class="text-xs text-destructive">{{ weightError }}</p>
          </div>
          <div class="space-y-1.5">
            <Label for="relay-rtt">RTT 参考值 (ms)</Label>
            <Input
              id="relay-rtt"
              v-model="rttMsHint"
              type="number"
              min="0"
              max="60000"
              class="mono"
              :aria-invalid="Boolean(rttError)"
              :disabled="submitting"
            />
            <p v-if="rttError" class="text-xs text-destructive">{{ rttError }}</p>
          </div>
        </div>

        <Alert
          v-if="errorMsg"
          :variant="needsLicense ? 'default' : 'destructive'"
          :class="
            needsLicense
              ? 'border-amber-500/35 bg-amber-500/10 text-amber-900 dark:text-amber-200'
              : ''
          "
        >
          <AlertTriangle v-if="needsLicense" class="size-4 text-amber-600 dark:text-amber-400" />
          <AlertTitle v-if="needsLicense">需要 Team / Enterprise 授权</AlertTitle>
          <AlertDescription class="flex flex-col gap-2">
            <span>{{ errorMsg }}</span>
            <Button
              v-if="needsLicense"
              type="button"
              variant="outline"
              size="xs"
              class="w-fit"
              @click="goLicense"
            >
              查看授权与配额
            </Button>
          </AlertDescription>
        </Alert>

        <DialogFooter class="gap-2 pt-1">
          <Button type="button" variant="outline" :disabled="submitting" @click="emit('update:open', false)">
            取消
          </Button>
          <Button type="submit" :disabled="!canSubmit">
            <Plus class="size-4" />
            {{ submitting ? '注册中...' : '注册区域' }}
          </Button>
        </DialogFooter>
      </form>
    </DialogContent>
  </Dialog>
</template>
