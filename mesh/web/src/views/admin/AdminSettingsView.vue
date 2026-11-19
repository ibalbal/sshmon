<script setup lang="ts">
import { computed, onMounted, reactive, ref } from 'vue'
import { RotateCcw, Save, Upload, X } from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { ServerSettings } from '@/types/api'
import { formatBandwidthKbps } from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import { Card, CardContent } from '@/components/ui/card'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'
import { Separator } from '@/components/ui/separator'
import { Switch } from '@/components/ui/switch'

const { toast } = useToast()

const defaultRelayPresets = [
  { label: '4 Mbps', kbps: 4096 },
  { label: '10 Mbps', kbps: 10240 },
  { label: '50 Mbps', kbps: 51200 },
  { label: '不限速', kbps: 0 },
] as const

const draft = reactive({
  openSignup: true,
  initNodeLimit: 20 as number | string,
  initRelayKbps: 4096 as number | string,
  publicUrl: '',
  stunPrimaryPort: 3478 as number | string,
  stunSecondaryPort: 3479 as number | string,
  pushActive: false,
  teamId: '',
  keyId: '',
  bundleId: 'local.sshmon.ios',
  environment: 'production' as string,
  pemInput: '',
  keyStoredOnServer: false,
})

const loading = ref(false)
const saving = ref(false)
const errorMsg = ref('')
const p8FileInput = ref<HTMLInputElement | null>(null)
const selectedP8FileName = ref('')

function applyFromServer(res: ServerSettings) {
  draft.openSignup = Boolean(res.allowOpenRegistration)
  draft.initNodeLimit = Number(res.defaultMaxNodes ?? 20)
  draft.initRelayKbps = Number(res.defaultRelayKbpsCap ?? 4096)
  draft.publicUrl = res.publicServerUrl ?? ''
  draft.stunPrimaryPort = Number(res.stunPort1 || 3478)
  draft.stunSecondaryPort = Number(res.stunPort2 || 3479)
  draft.pushActive = Boolean(res.apnsEnabled)
  draft.teamId = res.apnsTeamId ?? ''
  draft.keyId = res.apnsKeyId ?? ''
  draft.bundleId = res.apnsBundleId || 'local.sshmon.ios'
  draft.environment = res.apnsEnvironment === 'sandbox' ? 'sandbox' : 'production'
  draft.pemInput = ''
  draft.keyStoredOnServer = Boolean(res.apnsKeyConfigured)
}

async function loadSettings() {
  loading.value = true
  errorMsg.value = ''
  try {
    const res = await api.admin.getSettings()
    applyFromServer(res)
    selectedP8FileName.value = ''
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '读取网关与推送配置失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadSettings)

const liveRelayPreview = computed(() => {
  const kbps = Math.max(0, Math.floor(Number(draft.initRelayKbps) || 0))
  return formatBandwidthKbps(kbps)
})

const p8KeyStatusLabel = computed(() => {
  if (draft.pemInput.trim()) return '待保存新 .p8 密钥'
  if (draft.keyStoredOnServer) return '.p8 私钥已托管'
  return '尚未导入 .p8 私钥'
})

function triggerP8Upload() {
  p8FileInput.value?.click()
}

function clearPendingPem() {
  draft.pemInput = ''
  selectedP8FileName.value = ''
}

async function handleP8FileSelected(event: Event) {
  const input = event.target as HTMLInputElement
  const file = input.files?.[0]
  if (!file) return
  try {
    const text = await file.text()
    draft.pemInput = text.trim()
    selectedP8FileName.value = file.name
    const match = file.name.match(/AuthKey_([A-Za-z0-9]{10})\.p8$/i)
    if (match?.[1] && !draft.keyId.trim()) {
      draft.keyId = match[1].toUpperCase()
    }
  } catch {
    errorMsg.value = '读取本地 .p8 密钥文件失败'
  } finally {
    input.value = ''
  }
}

async function handleSave() {
  errorMsg.value = ''
  const port1 = Math.floor(Number(draft.stunPrimaryPort) || 0)
  const port2 = Math.floor(Number(draft.stunSecondaryPort) || 0)

  if (port1 < 1 || port1 > 65535 || port2 < 1 || port2 > 65535) {
    errorMsg.value = 'STUN 探测端口号必须介于 1 到 65535 之间'
    return
  }
  if (port1 === port2) {
    errorMsg.value = 'STUN 主探测端口与辅助探测端口不能相同（对称型 NAT 步长采样需要两个独立 UDP 端口）'
    return
  }

  const pushActive = Boolean(draft.pushActive)
  const teamId = draft.teamId.trim()
  const keyId = draft.keyId.trim()
  const bundleId = draft.bundleId.trim()
  const environment = draft.environment === 'sandbox' ? 'sandbox' : 'production'
  const newPrivateKey = draft.pemInput.trim()

  if (pushActive) {
    if (!teamId || !keyId || !bundleId) {
      errorMsg.value = '启用 APNs 推送时，必须完整填写团队标识、密钥标识与应用包名'
      return
    }
    if (!draft.keyStoredOnServer && !newPrivateKey) {
      errorMsg.value = '首次启用 APNs 推送时，请粘贴或导入 Apple .p8 签名私钥'
      return
    }
  }

  saving.value = true
  try {
    const payload: ServerSettings = {
      allowOpenRegistration: Boolean(draft.openSignup),
      defaultMaxNodes: Math.max(0, Math.floor(Number(draft.initNodeLimit) || 0)),
      defaultRelayKbpsCap: Math.max(0, Math.floor(Number(draft.initRelayKbps) || 0)),
      publicServerUrl: draft.publicUrl.trim(),
      stunPort1: port1,
      stunPort2: port2,
      apnsEnabled: pushActive,
      apnsTeamId: teamId,
      apnsKeyId: keyId,
      apnsBundleId: bundleId,
      apnsEnvironment: environment,
      apnsKeyConfigured: draft.keyStoredOnServer,
    }
    if (newPrivateKey) {
      payload.apnsPrivateKey = newPrivateKey
    }

    const updated = await api.admin.updateSettings(payload)
    applyFromServer(updated)
    selectedP8FileName.value = ''
    toast({
      title: '系统配置已保存生效',
      description: '租户默认配额、公网 STUN 网关与 Apple APNs 推送参数已热更新',
      variant: 'success',
    })
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '保存系统配置失败'
  } finally {
    saving.value = false
  }
}
</script>

<template>
  <form @submit.prevent="handleSave" class="space-y-6">
    <!-- Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="space-y-1">
        <h1 class="text-2xl font-semibold tracking-tight text-foreground">
          网关与 APNs 配置
        </h1>
        <p class="text-sm text-muted-foreground">
          统一管理平台租户准入策略、公网信令与双端口 STUN 穿透地址，以及 Apple APNs 7×24 实时告警推送密钥。
        </p>
      </div>

      <Button type="submit" size="sm" :disabled="saving || loading">
        <Save class="size-3.5" />
        {{ saving ? '正在保存...' : '保存系统配置' }}
      </Button>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <Separator />

    <!-- Section 1: Tenant Admission & Default Quotas (1:2 Grid) -->
    <section class="grid grid-cols-1 gap-6 lg:grid-cols-3">
      <div class="space-y-1.5 lg:col-span-1">
        <h2 class="text-sm font-semibold text-foreground">
          租户准入与默认配额
        </h2>
        <p class="text-sm leading-relaxed text-muted-foreground">
          控制系统是否开放访客自助注册，并定义新开通普通租户的初始注册设备容量与密文中继令牌桶带宽上限。已有租户的独立配额不受默认值变更影响。
        </p>
      </div>

      <Card class="lg:col-span-2 py-0 pb-6">
        <CardContent class="space-y-4 pt-6">
          <div class="flex items-center justify-between gap-4">
            <div class="space-y-1">
              <Label for="cfg-open-signup" class="text-sm font-medium">
                允许开放自助注册
              </Label>
              <p class="text-xs text-muted-foreground">
                关闭后仅允许平台管理员在后台手动创建租户账号，登录页与客户端将隐藏公开注册入口。
              </p>
            </div>
            <Switch id="cfg-open-signup" v-model="draft.openSignup" />
          </div>

          <Separator />

          <div class="grid gap-4 sm:grid-cols-2 tabular-nums">
            <div class="space-y-2">
              <div class="flex h-5 items-center">
                <Label for="cfg-default-nodes">新租户默认节点上限 (台)</Label>
              </div>
              <Input
                id="cfg-default-nodes"
                v-model="draft.initNodeLimit"
                type="number"
                min="0"
                class="font-mono tabular-nums"
              />
              <p class="text-xs text-muted-foreground">
                填 0 表示默认不限制接入设备数量。
              </p>
            </div>

            <div class="space-y-2">
              <div class="flex h-5 items-center justify-between gap-2">
                <Label for="cfg-default-kbps">新租户默认中继带宽上限 (Kbps)</Label>
                <span class="shrink-0 font-mono text-xs text-muted-foreground tabular-nums">
                  {{ liveRelayPreview }}
                </span>
              </div>
              <Input
                id="cfg-default-kbps"
                v-model="draft.initRelayKbps"
                type="number"
                min="0"
                class="font-mono tabular-nums"
              />
              <div class="flex flex-wrap items-center gap-1.5 pt-0.5">
                <Button
                  v-for="preset in defaultRelayPresets"
                  :key="preset.kbps"
                  type="button"
                  size="xs"
                  :variant="Number(draft.initRelayKbps) === preset.kbps ? 'secondary' : 'outline'"
                  class="font-mono tabular-nums"
                  @click="draft.initRelayKbps = preset.kbps"
                >
                  {{ preset.label }}
                </Button>
              </div>
            </div>
          </div>
        </CardContent>
      </Card>
    </section>

    <Separator />

    <!-- Section 2: Public Signaling & Dual-Port STUN Gateway (1:2 Grid) -->
    <section class="grid grid-cols-1 gap-6 lg:grid-cols-3">
      <div class="space-y-1.5 lg:col-span-1">
        <h2 class="text-sm font-semibold text-foreground">
          公网信令与 STUN 穿透网关
        </h2>
        <p class="text-sm leading-relaxed text-muted-foreground">
          用于签发跨号共享深链接并供组网守护进程执行双端口 RFC 5389 映射采样，自动识别锥型 NAT 与顺序对称 NAT 步长。
        </p>
      </div>

      <Card class="lg:col-span-2 py-0 pb-6">
        <CardContent class="space-y-4 pt-6">
          <div class="space-y-2">
            <Label for="cfg-public-url">公网服务地址</Label>
            <Input
              id="cfg-public-url"
              v-model="draft.publicUrl"
              placeholder="例如: https://mesh.example.com 或 http://203.0.113.10:8090"
              class="font-mono text-sm"
            />
            <p class="text-xs text-muted-foreground">
              生成跨号共享链接与节点接入引导时使用；留空则按当前访问主机名自动推断。
            </p>
          </div>

          <Separator />

          <div class="grid gap-4 sm:grid-cols-2 tabular-nums">
            <div class="space-y-2">
              <Label for="cfg-stun-port-1">STUN 主探测端口 (UDP)</Label>
              <Input
                id="cfg-stun-port-1"
                v-model="draft.stunPrimaryPort"
                type="number"
                min="1"
                max="65535"
                class="font-mono tabular-nums"
              />
            </div>

            <div class="space-y-2">
              <Label for="cfg-stun-port-2">STUN 辅助探测端口 (UDP)</Label>
              <Input
                id="cfg-stun-port-2"
                v-model="draft.stunSecondaryPort"
                type="number"
                min="1"
                max="65535"
                class="font-mono tabular-nums"
              />
            </div>
          </div>

          <p class="text-xs text-muted-foreground tabular-nums">
            安全组放行提示：请在宿主机防火墙同时开放 UDP
            <span class="font-mono font-medium text-foreground">
              :{{ draft.stunPrimaryPort || 3478 }}
            </span>
            与
            <span class="font-mono font-medium text-foreground">
              :{{ draft.stunSecondaryPort || 3479 }}
            </span>
            双端口，确保客户端完成独立映射对比以提升直连打洞率。
          </p>
        </CardContent>
      </Card>
    </section>

    <Separator />

    <!-- Section 3: Apple APNs 7x24 Alert Push Gateway (1:2 Grid) -->
    <section class="grid grid-cols-1 gap-6 lg:grid-cols-3">
      <div class="space-y-3 lg:col-span-1">
        <div class="space-y-1.5">
          <h2 class="text-sm font-semibold text-foreground">
            Apple APNs 7×24 告警网关
          </h2>
          <p class="text-sm leading-relaxed text-muted-foreground">
            基于 HTTP/2 与 ES256 令牌签名直连 Apple 推送服务，在主机负载越限或节点离线时向 iPhone 与 Apple Watch 下发时效性告警通知。
          </p>
        </div>

        <Badge variant="outline" class="gap-1.5 font-normal">
          <span
            class="size-2 rounded-full"
            :class="
              draft.pemInput.trim()
                ? 'bg-amber-500'
                : draft.keyStoredOnServer
                  ? 'bg-emerald-500'
                  : 'bg-muted-foreground/40'
            "
          />
          {{ p8KeyStatusLabel }}
        </Badge>
      </div>

      <Card class="lg:col-span-2 py-0 pb-6">
        <CardContent class="space-y-4 pt-6">
          <!-- Enable APNs Switch -->
          <div class="flex items-center justify-between gap-4">
            <div class="space-y-1">
              <div class="flex items-center gap-2">
                <Label for="cfg-apns-enabled" class="text-sm font-medium">
                  启用 APNs 实时告警推送
                </Label>
                <Badge variant="outline" class="text-[11px] font-normal">
                  {{ draft.keyStoredOnServer ? '.p8 已就绪' : '待导入 .p8' }}
                </Badge>
              </div>
              <p class="text-xs text-muted-foreground">
                启用后云端迟滞告警引擎将自动向绑定设备推送越限触发与恢复通知。
              </p>
            </div>
            <Switch id="cfg-apns-enabled" v-model="draft.pushActive" />
          </div>

          <Separator />

          <!-- Official Select for APNs Environment -->
          <div class="space-y-2">
            <Label for="cfg-apns-env">推送网关环境</Label>
            <Select v-model="draft.environment">
              <SelectTrigger id="cfg-apns-env" class="w-full sm:w-80">
                <SelectValue placeholder="选择推送环境" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="production">正式生产环境 (Production)</SelectItem>
                <SelectItem value="sandbox">沙盒调试环境 (Sandbox)</SelectItem>
              </SelectContent>
            </Select>
            <p class="text-xs text-muted-foreground">
              App Store 与 TestFlight 正式包请选择正式生产环境；Xcode 本地真机联调请选择沙盒调试环境。
            </p>
          </div>

          <!-- Team ID / Key ID / Bundle ID -->
          <div class="grid gap-4 sm:grid-cols-3">
            <div class="space-y-2">
              <Label for="cfg-apns-team">团队标识 (Team ID)</Label>
              <Input
                id="cfg-apns-team"
                v-model="draft.teamId"
                placeholder="10 位团队标识"
                maxlength="32"
                class="font-mono text-sm"
              />
            </div>

            <div class="space-y-2">
              <Label for="cfg-apns-key">密钥标识 (Key ID)</Label>
              <Input
                id="cfg-apns-key"
                v-model="draft.keyId"
                placeholder="10 位密钥标识"
                maxlength="32"
                class="font-mono text-sm"
              />
            </div>

            <div class="space-y-2">
              <Label for="cfg-apns-bundle">应用包名 (Bundle ID)</Label>
              <Input
                id="cfg-apns-bundle"
                v-model="draft.bundleId"
                placeholder="local.sshmon.ios"
                class="font-mono text-sm"
              />
            </div>
          </div>

          <Separator />

          <!-- .p8 PEM Private Key Upload / Rotate -->
          <div class="space-y-2.5">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div class="flex items-center gap-2">
                <Label for="cfg-apns-pem">.p8 签名私钥 (只写托管)</Label>
                <Badge variant="outline" class="text-[11px] font-normal">
                  {{ p8KeyStatusLabel }}
                </Badge>
              </div>

              <div class="flex items-center gap-2">
                <span
                  v-if="selectedP8FileName"
                  class="font-mono text-xs text-muted-foreground"
                >
                  {{ selectedP8FileName }}
                </span>

                <Button
                  v-if="draft.pemInput"
                  type="button"
                  variant="ghost"
                  size="xs"
                  @click="clearPendingPem"
                >
                  <X class="size-3" />
                  清空
                </Button>

                <input
                  ref="p8FileInput"
                  type="file"
                  accept=".p8,.pem,text/plain"
                  class="hidden"
                  @change="handleP8FileSelected"
                />
                <Button
                  type="button"
                  variant="outline"
                  size="xs"
                  @click="triggerP8Upload"
                >
                  <Upload class="size-3.5" />
                  导入 .p8 文件
                </Button>
              </div>
            </div>

            <textarea
              id="cfg-apns-pem"
              v-model="draft.pemInput"
              rows="5"
              :placeholder="
                draft.keyStoredOnServer
                  ? '服务端已加密保存 .p8 私钥（安全策略不回显明文）。留空保存将保留现有私钥；粘贴新 PEM 内容或导入新 .p8 文件即可无缝轮换密钥。'
                  : '-----BEGIN PRIVATE KEY-----\nMIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQg...\n-----END PRIVATE KEY-----'
              "
              class="border-input placeholder:text-muted-foreground focus-visible:border-ring focus-visible:ring-ring/50 dark:bg-input/30 flex min-h-28 w-full rounded-md border bg-transparent px-3 py-2 font-mono text-xs leading-relaxed shadow-xs transition-[color,box-shadow] outline-none focus-visible:ring-3"
            />
            <p class="text-xs text-muted-foreground">
              只写保护机制：私钥提交后仅驻留服务端加密存储，读取接口永不返回私钥明文；ES256 签名令牌自动续期并清理失效推送设备。
            </p>
          </div>
        </CardContent>
      </Card>
    </section>

    <Separator />

    <!-- Bottom Action Row -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <p class="text-xs text-muted-foreground">
        所有网关与推送配置保存后立即在控制面热更新生效，无需重启服务进程。
      </p>

      <div class="flex items-center justify-end gap-2">
        <Button
          type="button"
          variant="outline"
          size="sm"
          :disabled="loading || saving"
          @click="loadSettings"
        >
          <RotateCcw class="size-3.5" />
          重新加载
        </Button>
        <Button type="submit" size="sm" :disabled="saving || loading">
          <Save class="size-3.5" />
          {{ saving ? '正在保存...' : '保存系统配置' }}
        </Button>
      </div>
    </div>
  </form>
</template>
