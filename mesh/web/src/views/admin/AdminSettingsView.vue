<script setup lang="ts">
import { computed, onMounted, reactive, ref } from 'vue'
import {
  AlertTriangle,
  Globe,
  Radio,
  RotateCcw,
  Save,
  ShieldCheck,
  Upload,
  X,
} from 'lucide-vue-next'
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

interface SettingsSnapshot {
  openSignup: boolean
  initNodeLimit: number
  initRelayKbps: number
  publicUrl: string
  stunPrimaryPort: number
  stunSecondaryPort: number
  pushActive: boolean
  teamId: string
  keyId: string
  bundleId: string
  environment: 'production' | 'sandbox'
}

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
  bundleId: 'com.sshmon.ios',
  environment: 'production' as string,
  pemInput: '',
  keyStoredOnServer: false,
})

function normalizeCurrentDraft(): SettingsSnapshot {
  return {
    openSignup: Boolean(draft.openSignup),
    initNodeLimit: Math.max(0, Math.floor(Number(draft.initNodeLimit) || 0)),
    initRelayKbps: Math.max(0, Math.floor(Number(draft.initRelayKbps) || 0)),
    publicUrl: draft.publicUrl.trim(),
    stunPrimaryPort: Math.floor(Number(draft.stunPrimaryPort) || 0),
    stunSecondaryPort: Math.floor(Number(draft.stunSecondaryPort) || 0),
    pushActive: Boolean(draft.pushActive),
    teamId: draft.teamId.trim(),
    keyId: draft.keyId.trim(),
    bundleId: draft.bundleId.trim(),
    environment: draft.environment === 'sandbox' ? 'sandbox' : 'production',
  }
}

const savedSnapshot = ref<SettingsSnapshot>(normalizeCurrentDraft())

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
  draft.bundleId = res.apnsBundleId || 'com.sshmon.ios'
  draft.environment = res.apnsEnvironment === 'sandbox' ? 'sandbox' : 'production'
  draft.pemInput = ''
  draft.keyStoredOnServer = Boolean(res.apnsKeyConfigured)
  savedSnapshot.value = normalizeCurrentDraft()
}

function discardChanges() {
  const snap = savedSnapshot.value
  draft.openSignup = snap.openSignup
  draft.initNodeLimit = snap.initNodeLimit
  draft.initRelayKbps = snap.initRelayKbps
  draft.publicUrl = snap.publicUrl
  draft.stunPrimaryPort = snap.stunPrimaryPort
  draft.stunSecondaryPort = snap.stunSecondaryPort
  draft.pushActive = snap.pushActive
  draft.teamId = snap.teamId
  draft.keyId = snap.keyId
  draft.bundleId = snap.bundleId
  draft.environment = snap.environment
  draft.pemInput = ''
  selectedP8FileName.value = ''
  errorMsg.value = ''
}

const dirtyFields = computed<string[]>(() => {
  const cur = normalizeCurrentDraft()
  const snap = savedSnapshot.value
  const changed: string[] = []

  if (cur.openSignup !== snap.openSignup) changed.push('开放注册策略')
  if (cur.initNodeLimit !== snap.initNodeLimit) changed.push('默认节点上限')
  if (cur.initRelayKbps !== snap.initRelayKbps) changed.push('默认中继限速')
  if (cur.publicUrl !== snap.publicUrl) changed.push('公网服务地址')
  if (cur.stunPrimaryPort !== snap.stunPrimaryPort) changed.push('STUN 主端口')
  if (cur.stunSecondaryPort !== snap.stunSecondaryPort) changed.push('STUN 辅助端口')
  if (cur.pushActive !== snap.pushActive) changed.push('APNs 推送开关')
  if (cur.environment !== snap.environment) changed.push('APNs 环境')
  if (cur.teamId !== snap.teamId) changed.push('Team ID')
  if (cur.keyId !== snap.keyId) changed.push('Key ID')
  if (cur.bundleId !== snap.bundleId) changed.push('Bundle ID')
  if (draft.pemInput.trim().length > 0) changed.push('.p8 签名私钥')

  return changed
})

const isDirty = computed(() => dirtyFields.value.length > 0)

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

// Public Signaling URL Health Pill analysis
const publicUrlHealth = computed(() => {
  const raw = draft.publicUrl.trim()
  if (!raw) {
    return {
      tone: 'muted' as const,
      label: '自动推断访问源 · 生产部署建议固定 https:// 域名',
      hostname:
        typeof window !== 'undefined' && window.location.hostname
          ? window.location.hostname
          : 'mesh.example.com',
    }
  }

  try {
    const parsed = new URL(raw)
    const host = parsed.hostname || 'mesh.example.com'
    const isLoopback =
      host === 'localhost' || host === '127.0.0.1' || host === '[::1]' || host === '::1'

    if (parsed.protocol === 'https:') {
      return {
        tone: 'emerald' as const,
        label: 'HTTPS 安全域 · 支持 Passkey 与 iOS ATS',
        hostname: host,
      }
    }

    if (parsed.protocol === 'http:' && isLoopback) {
      return {
        tone: 'sky' as const,
        label: '本地回环开发域 · 支持本地 Passkey 调试 (iOS 真机需 HTTPS)',
        hostname: host,
      }
    }

    if (parsed.protocol === 'http:') {
      return {
        tone: 'amber' as const,
        label: '非加密 HTTP 域 · 浏览器将拦截 Passkey 通行密钥且不满足 iOS ATS',
        hostname: host,
      }
    }

    return {
      tone: 'amber' as const,
      label: '协议需为 https:// 或 http://',
      hostname: host,
    }
  } catch {
    return {
      tone: 'amber' as const,
      label: '地址格式不完整 · 请输入如 https://mesh.example.com',
      hostname: 'mesh.example.com',
    }
  }
})

// UDP STUN Port Pair Health & Endpoint Preview
const stunPortPreview = computed(() => {
  const p1 = Math.floor(Number(draft.stunPrimaryPort) || 0)
  const p2 = Math.floor(Number(draft.stunSecondaryPort) || 0)
  const validRange = p1 >= 1 && p1 <= 65535 && p2 >= 1 && p2 <= 65535
  const distinct = p1 !== p2
  const valid = validRange && distinct
  const host = publicUrlHealth.value.hostname

  let statusLabel = '双端口独立采样就绪'
  if (!validRange) {
    statusLabel = '端口号越界 (需 1–65535)'
  } else if (!distinct) {
    statusLabel = '主辅端口冲突 · 步长预测需两个不同 UDP 端口'
  }

  return {
    p1: p1 || 3478,
    p2: p2 || 3479,
    valid,
    statusLabel,
    primaryEndpoint: `stun:${host}:${p1 || 3478}`,
    secondaryEndpoint: `stun:${host}:${p2 || 3479}`,
  }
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
    errorMsg.value =
      'STUN 主探测端口与辅助探测端口不能相同（对称型 NAT 步长采样需要两个独立 UDP 端口）'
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
  <form @submit.prevent="handleSave" class="space-y-6 pb-4">
    <!-- Page Header -->
    <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
      <div class="space-y-1">
        <div class="flex flex-wrap items-center gap-2">
          <h1 class="text-2xl font-semibold tracking-tight text-foreground">
            网关与 APNs 配置
          </h1>
          <Badge
            v-if="isDirty"
            variant="outline"
            class="border-amber-500/40 bg-amber-500/10 text-[11px] font-normal text-amber-700 dark:text-amber-300 tabular-nums"
          >
            {{ dirtyFields.length }} 项未保存更改
          </Badge>
        </div>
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
          用于签发跨号共享深链接、校验 WebAuthn 通行密钥安全源，并供组网守护进程执行双端口 RFC 5389 映射采样识别 NAT 步长。
        </p>
      </div>

      <Card class="lg:col-span-2 py-0 pb-6">
        <CardContent class="space-y-4 pt-6">
          <div class="space-y-2.5">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <Label for="cfg-public-url">公网服务地址</Label>

              <!-- Visual Health Pill for Public Signaling URL -->
              <Badge
                variant="outline"
                class="gap-1.5 text-[11px] font-normal"
                :class="
                  publicUrlHealth.tone === 'emerald'
                    ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-700 dark:text-emerald-400'
                    : publicUrlHealth.tone === 'amber'
                      ? 'border-amber-500/40 bg-amber-500/10 text-amber-700 dark:text-amber-300'
                      : publicUrlHealth.tone === 'sky'
                        ? 'border-sky-500/35 bg-sky-500/10 text-sky-700 dark:text-sky-300'
                        : 'text-muted-foreground'
                "
              >
                <ShieldCheck v-if="publicUrlHealth.tone === 'emerald'" class="size-3" />
                <AlertTriangle v-else-if="publicUrlHealth.tone === 'amber'" class="size-3" />
                <Globe v-else class="size-3" />
                {{ publicUrlHealth.label }}
              </Badge>
            </div>

            <Input
              id="cfg-public-url"
              v-model="draft.publicUrl"
              placeholder="例如: https://mesh.example.com 或 http://localhost:8090"
              class="font-mono text-sm"
            />
            <p class="text-xs text-muted-foreground">
              生成跨号共享链接与节点接入引导时使用；留空则按当前访问主机名自动推断。推荐配置 HTTPS 域名以同时满足 iOS 通行密钥 (Passkey) 与 ATS 安全传输要求。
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

          <!-- UDP STUN Port Pair Visual Preview -->
          <div class="space-y-2 rounded-lg border bg-muted/25 p-3 tabular-nums">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <span class="inline-flex items-center gap-1.5 text-xs font-medium text-foreground">
                <Radio class="size-3.5 text-emerald-500" />
                双端口 UDP STUN 探测端点预览
              </span>
              <Badge
                variant="outline"
                class="text-[11px] font-normal"
                :class="
                  stunPortPreview.valid
                    ? 'border-emerald-500/35 bg-emerald-500/10 text-emerald-700 dark:text-emerald-400'
                    : 'border-amber-500/40 bg-amber-500/10 text-amber-700 dark:text-amber-300'
                "
              >
                {{ stunPortPreview.statusLabel }}
              </Badge>
            </div>

            <div class="flex flex-wrap items-center gap-2 font-mono text-xs">
              <span class="rounded border bg-background px-2 py-1 text-foreground">
                UDP #1 · {{ stunPortPreview.primaryEndpoint }}
              </span>
              <span class="text-muted-foreground">↔</span>
              <span class="rounded border bg-background px-2 py-1 text-foreground">
                UDP #2 · {{ stunPortPreview.secondaryEndpoint }}
              </span>
            </div>

            <p class="text-xs text-muted-foreground">
              安全组放行提示：请在宿主机防火墙同时开放 UDP
              <span class="font-mono font-medium text-foreground">
                :{{ stunPortPreview.p1 }}
              </span>
              与
              <span class="font-mono font-medium text-foreground">
                :{{ stunPortPreview.p2 }}
              </span>
              双端口，确保客户端完成独立映射对比以提升直连打洞率。
            </p>
          </div>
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
                placeholder="com.sshmon.ios"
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

    <!-- Sticky Floating Unsaved-Changes Bar -->
    <Transition
      enter-active-class="transition duration-200 ease-out"
      enter-from-class="translate-y-3 opacity-0"
      enter-to-class="translate-y-0 opacity-100"
      leave-active-class="transition duration-150 ease-in"
      leave-from-class="translate-y-0 opacity-100"
      leave-to-class="translate-y-3 opacity-0"
    >
      <div
        v-if="isDirty"
        class="sticky bottom-4 z-30 flex flex-col gap-3 rounded-xl border border-amber-500/35 bg-card/95 px-4 py-3 shadow-lg backdrop-blur-md sm:flex-row sm:items-center sm:justify-between"
      >
        <div class="flex min-w-0 flex-wrap items-center gap-2 text-sm">
          <span class="size-2 shrink-0 animate-pulse rounded-full bg-amber-500" />
          <span class="font-medium text-foreground">
            存在未保存的网关配置更改
          </span>
          <Badge variant="secondary" class="font-mono text-[11px] tabular-nums">
            {{ dirtyFields.length }} 项
          </Badge>
          <span class="hidden truncate text-xs text-muted-foreground md:inline">
            （{{ dirtyFields.join('、') }}）
          </span>
        </div>

        <div class="flex shrink-0 items-center justify-end gap-2">
          <Button
            type="button"
            variant="outline"
            size="sm"
            :disabled="saving"
            @click="discardChanges"
          >
            <X class="size-3.5" />
            放弃修改
          </Button>
          <Button
            type="submit"
            size="sm"
            :disabled="saving || loading"
          >
            <Save class="size-3.5" />
            {{ saving ? '正在保存...' : '保存系统配置' }}
          </Button>
        </div>
      </div>
    </Transition>
  </form>
</template>
