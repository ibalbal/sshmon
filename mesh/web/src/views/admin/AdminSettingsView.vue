<script setup lang="ts">
import { onMounted, ref } from 'vue'
import {
  BellRing,
  CheckCircle2,
  Globe,
  KeyRound,
  RefreshCw,
  Save,
  ShieldAlert,
  Sliders,
  Upload,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { ServerSettings } from '@/types/api'
import { formatBandwidthKbps } from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Badge } from '@/components/ui/badge'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'

const { toast } = useToast()

const form = ref<ServerSettings>({
  allowOpenRegistration: true,
  defaultMaxNodes: 20,
  defaultRelayKbpsCap: 4096,
  publicServerUrl: '',
  stunPort1: 3478,
  stunPort2: 3479,
  apnsEnabled: false,
  apnsTeamId: '',
  apnsKeyId: '',
  apnsBundleId: 'local.sshmon.ios',
  apnsEnvironment: 'production',
  apnsPrivateKey: '',
  apnsKeyConfigured: false,
})

const loading = ref(false)
const saving = ref(false)
const errorMsg = ref('')
const p8FileInput = ref<HTMLInputElement | null>(null)
const selectedP8FileName = ref('')

async function loadSettings() {
  loading.value = true
  errorMsg.value = ''
  try {
    const res = await api.admin.getSettings()
    form.value = {
      ...res,
      apnsBundleId: res.apnsBundleId || 'local.sshmon.ios',
      apnsEnvironment: res.apnsEnvironment || 'production',
      apnsPrivateKey: '',
    }
    selectedP8FileName.value = ''
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '读取系统配置失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadSettings)

function triggerP8Upload() {
  p8FileInput.value?.click()
}

async function handleP8FileSelected(event: Event) {
  const input = event.target as HTMLInputElement
  const file = input.files?.[0]
  if (!file) return
  try {
    const text = await file.text()
    form.value.apnsPrivateKey = text.trim()
    selectedP8FileName.value = file.name
    // Auto-fill Key ID from standard Apple AuthKey_XXXXXXXXXX.p8 filename when empty
    const match = file.name.match(/AuthKey_([A-Za-z0-9]{10})\.p8$/i)
    if (match && !form.value.apnsKeyId.trim()) {
      form.value.apnsKeyId = match[1].toUpperCase()
    }
  } catch {
    errorMsg.value = '读取本地 .p8 密钥文件失败'
  } finally {
    input.value = ''
  }
}

async function handleSave() {
  errorMsg.value = ''
  const port1 = Math.floor(Number(form.value.stunPort1) || 0)
  const port2 = Math.floor(Number(form.value.stunPort2) || 0)

  if (port1 < 1 || port1 > 65535 || port2 < 1 || port2 > 65535) {
    errorMsg.value = 'STUN 端口号必须介于 1 到 65535 之间'
    return
  }
  if (port1 === port2) {
    errorMsg.value = '主辅 STUN 端口不能相同（对称 NAT 映射检测需要两个独立 UDP 端口）'
    return
  }

  const apnsEnabled = Boolean(form.value.apnsEnabled)
  const apnsTeamId = form.value.apnsTeamId.trim()
  const apnsKeyId = form.value.apnsKeyId.trim()
  const apnsBundleId = form.value.apnsBundleId.trim()
  const apnsEnvironment = form.value.apnsEnvironment === 'sandbox' ? 'sandbox' : 'production'
  const newPrivateKey = (form.value.apnsPrivateKey ?? '').trim()

  if (apnsEnabled) {
    if (!apnsTeamId || !apnsKeyId || !apnsBundleId) {
      errorMsg.value = '启用 APNs 推送时，必须完整填写 Team ID、Key ID 与 iOS Bundle ID'
      return
    }
    if (!form.value.apnsKeyConfigured && !newPrivateKey) {
      errorMsg.value = '首次启用 APNs 推送时，请粘贴或导入 Apple .p8 签名私钥'
      return
    }
  }

  saving.value = true
  try {
    const payload: ServerSettings = {
      allowOpenRegistration: Boolean(form.value.allowOpenRegistration),
      defaultMaxNodes: Math.max(0, Math.floor(Number(form.value.defaultMaxNodes) || 0)),
      defaultRelayKbpsCap: Math.max(0, Math.floor(Number(form.value.defaultRelayKbpsCap) || 0)),
      publicServerUrl: form.value.publicServerUrl.trim(),
      stunPort1: port1,
      stunPort2: port2,
      apnsEnabled,
      apnsTeamId,
      apnsKeyId,
      apnsBundleId,
      apnsEnvironment,
      apnsKeyConfigured: form.value.apnsKeyConfigured,
    }
    if (newPrivateKey) {
      payload.apnsPrivateKey = newPrivateKey
    }

    const updated = await api.admin.updateSettings(payload)
    form.value = {
      ...updated,
      apnsBundleId: updated.apnsBundleId || 'local.sshmon.ios',
      apnsEnvironment: updated.apnsEnvironment || 'production',
      apnsPrivateKey: '',
    }
    selectedP8FileName.value = ''
    toast({
      title: '系统与推送策略已保存生效',
      description: '新注册配额、STUN 参数与官方 APNs 实时告警配置已更新',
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
  <form @submit.prevent="handleSave" class="space-y-6 max-w-4xl">
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div>
        <h2 class="text-lg font-semibold tracking-tight">系统全局参数、STUN 中继与 APNs 告警配置</h2>
        <p class="mt-0.5 text-xs text-muted-foreground">
          管理系统开放注册开关、新账号默认资源配额、公网信令地址、双端口 STUN 与官方 iOS APNs 7×24 实时推送
        </p>
      </div>
      <div class="flex items-center gap-2">
        <Button type="button" variant="outline" :disabled="loading" @click="loadSettings">
          <RefreshCw class="h-4 w-4" :class="loading ? 'animate-spin' : ''" />
          重新加载
        </Button>
        <Button type="submit" :disabled="saving || loading">
          <Save class="h-4 w-4" />
          {{ saving ? '保存中...' : '保存全局配置' }}
        </Button>
      </div>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Card 1: Registration & Default Quotas -->
    <Card>
      <CardHeader>
        <CardTitle class="flex items-center gap-2">
          <Sliders class="h-4 w-4 text-primary" />
          账号准入与新租户默认配额
        </CardTitle>
        <CardDescription>
          控制自助注册权限以及新注册普通用户的初始节点数量与中继转发带宽上限
        </CardDescription>
      </CardHeader>

      <CardContent class="space-y-5">
        <div class="flex items-center justify-between gap-4 rounded-xl border border-border bg-muted/30 p-4">
          <div class="space-y-1">
            <div class="text-sm font-medium text-foreground">
              允许开放自助注册 (allowOpenRegistration)
            </div>
            <p class="text-xs text-muted-foreground">
              关闭后，登录页与客户端将拒绝未受邀访客自行创建账号，仅允许管理员在后台手动开设账号。
            </p>
          </div>
          <Switch v-model="form.allowOpenRegistration" />
        </div>

        <div class="grid gap-5 sm:grid-cols-2">
          <div class="space-y-2">
            <Label for="default-max-nodes">新用户默认最大节点数 (defaultMaxNodes)</Label>
            <Input
              id="default-max-nodes"
              v-model="form.defaultMaxNodes"
              type="number"
              min="0"
            />
            <p class="text-xs text-muted-foreground">
              每个新注册账号默认允许接入的最大设备数（0 表示不限制）。
            </p>
          </div>

          <div class="space-y-2">
            <Label for="default-relay-kbps">新用户默认中继带宽上限 (defaultRelayKbpsCap)</Label>
            <Input
              id="default-relay-kbps"
              v-model="form.defaultRelayKbpsCap"
              type="number"
              min="0"
            />
            <p class="text-xs text-muted-foreground">
              当前折算：{{ formatBandwidthKbps(form.defaultRelayKbpsCap) }}（仅限走 /relay 中继的流量，P2P 直连不受限）。
            </p>
          </div>
        </div>
      </CardContent>
    </Card>

    <!-- Card 2: Public Endpoint & Dual-Port STUN -->
    <Card>
      <CardHeader>
        <CardTitle class="flex items-center gap-2">
          <Globe class="h-4 w-4 text-primary" />
          公网入口地址与双端口 STUN 服务配置
        </CardTitle>
        <CardDescription>
          用于签发 <code class="font-mono">sshmon://share/SM-XXXX-XXXX?server=...</code> 唤醒链接及客户端对称 NAT 步长探测
        </CardDescription>
      </CardHeader>

      <CardContent class="space-y-5">
        <div class="space-y-2">
          <Label for="public-server-url">服务端公网 URL (publicServerUrl)</Label>
          <Input
            id="public-server-url"
            v-model="form.publicServerUrl"
            placeholder="例如: https://mesh.example.com 或 http://203.0.113.10:8090"
            class="font-mono"
          />
          <p class="text-xs text-muted-foreground">
            客户端和共享链接将使用此地址连接信令 WebSocket 与加密中继端点；留空时默认根据请求 Host 推断。
          </p>
        </div>

        <div class="grid gap-5 sm:grid-cols-2">
          <div class="space-y-2">
            <Label for="stun-port-1">主 STUN UDP 端口 (stunPort1)</Label>
            <Input id="stun-port-1" v-model="form.stunPort1" type="number" min="1" max="65535" />
          </div>

          <div class="space-y-2">
            <Label for="stun-port-2">辅 STUN UDP 端口 (stunPort2)</Label>
            <Input id="stun-port-2" v-model="form.stunPort2" type="number" min="1" max="65535" />
          </div>
        </div>

        <Alert>
          <ShieldAlert class="h-4 w-4 text-primary" />
          <AlertDescription>
            部署提示：请确保云服务器安全组与防火墙同时放行上述两个 **UDP** 端口（默认 `3478` 与 `3479`），以便 `sshmon-netd` 比对两次映射端口差值识别 Easy Cone NAT 与顺序对称 NAT。
          </AlertDescription>
        </Alert>
      </CardContent>
    </Card>

    <!-- Card 3: Official Apple APNs 7x24 Push Notification Config -->
    <Card>
      <CardHeader>
        <div class="flex flex-wrap items-center justify-between gap-2">
          <CardTitle class="flex items-center gap-2">
            <BellRing class="h-4 w-4 text-primary" />
            Apple APNs 官方实时告警推送 (7×24 监控通知)
          </CardTitle>
          <Badge :variant="form.apnsKeyConfigured ? 'success' : 'secondary'">
            <CheckCircle2 v-if="form.apnsKeyConfigured" class="h-3.5 w-3.5" />
            <KeyRound v-else class="h-3.5 w-3.5" />
            {{ form.apnsKeyConfigured ? '已配置 .p8 签名私钥' : '未配置 .p8 私钥' }}
          </Badge>
        </div>
        <CardDescription>
          基于原生 HTTP/2 与 ES256 (`.p8` AuthKey) 签发 iOS / Apple Watch Time-Sensitive 紧急告警通知（CPU / 内存 / 磁盘过载、节点离线与恢复）
        </CardDescription>
      </CardHeader>

      <CardContent class="space-y-5">
        <div class="flex items-center justify-between gap-4 rounded-xl border border-border bg-muted/30 p-4">
          <div class="space-y-1">
            <div class="text-sm font-medium text-foreground">
              启用官方 Apple APNs 推送通道 (apnsEnabled)
            </div>
            <p class="text-xs text-muted-foreground">
              开启后，告警引擎将在指标越限或节点离线时通过 Apple 官方网关实时推送至用户已授权的 iPhone 与配对手表。
            </p>
          </div>
          <Switch v-model="form.apnsEnabled" />
        </div>

        <div class="grid gap-5 sm:grid-cols-2">
          <div class="space-y-2">
            <Label for="apns-team-id">Apple Team ID (apnsTeamId)</Label>
            <Input
              id="apns-team-id"
              v-model="form.apnsTeamId"
              placeholder="例如: A1B2C3D4E5"
              maxlength="32"
              class="font-mono"
            />
            <p class="text-xs text-muted-foreground">
              Apple Developer 账号的 10 位团队标识符 (`iss` 字段)。
            </p>
          </div>

          <div class="space-y-2">
            <Label for="apns-key-id">APNs Auth Key ID (apnsKeyId)</Label>
            <Input
              id="apns-key-id"
              v-model="form.apnsKeyId"
              placeholder="例如: 9XYZ876543"
              maxlength="32"
              class="font-mono"
            />
            <p class="text-xs text-muted-foreground">
              Apple Developer 后台生成的 `.p8` 推送密钥 10 位 Key ID (`kid` 字段)。
            </p>
          </div>

          <div class="space-y-2">
            <Label for="apns-bundle-id">iOS App Bundle ID (apnsBundleId)</Label>
            <Input
              id="apns-bundle-id"
              v-model="form.apnsBundleId"
              placeholder="例如: local.sshmon.ios"
              class="font-mono"
            />
            <p class="text-xs text-muted-foreground">
              默认 `apns-topic` 标识，需与 Xcode 签名的 iOS 主应用 Bundle Identifier 一致。
            </p>
          </div>

          <div class="space-y-2">
            <Label for="apns-environment">默认推送网关环境 (apnsEnvironment)</Label>
            <Select v-model="form.apnsEnvironment">
              <SelectTrigger id="apns-environment">
                <SelectValue placeholder="选择 APNs 环境" />
              </SelectTrigger>
              <SelectContent>
                <SelectItem value="production">生产环境 (api.push.apple.com)</SelectItem>
                <SelectItem value="sandbox">沙盒开发环境 (api.sandbox.push.apple.com)</SelectItem>
              </SelectContent>
            </Select>
            <p class="text-xs text-muted-foreground">
              Xcode 真机调试使用 `sandbox`，TestFlight 与 App Store 正式包使用 `production`。
            </p>
          </div>
        </div>

        <div class="space-y-2">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <Label for="apns-private-key">APNs `.p8` 签名私钥 (apnsPrivateKey · 只写保护)</Label>
            <div class="flex items-center gap-2">
              <span v-if="selectedP8FileName" class="text-xs font-mono text-muted-foreground">
                已载入: {{ selectedP8FileName }}
              </span>
              <input
                ref="p8FileInput"
                type="file"
                accept=".p8,.pem,text/plain"
                class="hidden"
                @change="handleP8FileSelected"
              />
              <Button type="button" variant="outline" size="sm" @click="triggerP8Upload">
                <Upload class="h-3.5 w-3.5" />
                导入 .p8 文件
              </Button>
            </div>
          </div>

          <textarea
            id="apns-private-key"
            v-model="form.apnsPrivateKey"
            rows="5"
            :placeholder="
              form.apnsKeyConfigured
                ? '服务端已安全保存 .p8 私钥（出于安全策略不回显）。留空保存将保留现有密钥；粘贴新 PEM 内容可轮换密钥。'
                : '-----BEGIN PRIVATE KEY-----\nMIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQg...\n-----END PRIVATE KEY-----'
            "
            class="flex min-h-[112px] w-full rounded-lg border border-input bg-background px-3 py-2 font-mono text-xs ring-offset-background placeholder:text-muted-foreground focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring focus-visible:ring-offset-1"
          />
          <p class="text-xs text-muted-foreground">
            安全策略：`.p8` 私钥采用只写模式存储，管理员读取接口仅返回 `apnsKeyConfigured` 布尔状态，绝不在网络响应中暴露私钥原文；ES256 Provider JWT 在服务端内存自动缓存 50 分钟并自动清理 `410 Unregistered` 失效设备令牌。
          </p>
        </div>
      </CardContent>
    </Card>
  </form>
</template>
