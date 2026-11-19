<script setup lang="ts">
import { computed, onMounted, reactive, ref } from 'vue'
import {
  CheckCircle2,
  KeyRound,
  RefreshCw,
  Save,
  Upload,
  X,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import type { ServerSettings } from '@/types/api'
import { formatBandwidthKbps } from '@/lib/utils'
import { useToast } from '@/composables/useToast'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Switch } from '@/components/ui/switch'
import { Alert, AlertDescription } from '@/components/ui/alert'

const { toast } = useToast()

const defaultRelayPresets = [
  { label: '4 Mbps', kbps: 4096 },
  { label: '10 Mbps', kbps: 10240 },
  { label: '50 Mbps', kbps: 51200 },
  { label: '不限速', kbps: 0 },
] as const

const draft = reactive({
  openSignup: true,
  initNodeLimit: 20,
  initRelayKbps: 4096,
  publicUrl: '',
  stunPrimaryPort: 3478,
  stunSecondaryPort: 3479,
  pushActive: false,
  teamId: '',
  keyId: '',
  bundleId: 'local.sshmon.ios',
  environment: 'production' as 'production' | 'sandbox',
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
    errorMsg.value = 'STUN 探测端口 1 与端口 2 不能相同（对称 NAT 映射检测需要两个独立 UDP 端口）'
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
      errorMsg.value = '启用 APNs 推送时，必须完整填写 Team ID、Key ID 与 Bundle ID'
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
    <!-- Editorial Page Header -->
    <div class="flex flex-col gap-3 border-b border-[#EEF1F5] dark:border-white/[0.06] pb-4 sm:flex-row sm:items-end sm:justify-between">
      <div>
        <h1 class="text-[21px] font-bold tracking-[-0.025em] text-slate-900 dark:text-slate-50">
          网关与 APNs 配置
        </h1>
        <p class="mt-0.5 text-[12.5px] text-slate-500 dark:text-slate-400">
          统一管理平台租户准入策略、公网信令与双端口 STUN 穿透地址，以及 Apple APNs 7×24 实时告警推送密钥。
        </p>
      </div>

      <div class="flex items-center gap-2">
        <button
          type="button"
          :disabled="loading || saving"
          @click="loadSettings"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#141820] px-3 text-[12.5px] font-medium text-slate-700 dark:text-slate-200 transition-colors hover:bg-slate-50 dark:hover:bg-[#1A202C] disabled:opacity-50 whitespace-nowrap"
        >
          <RefreshCw class="h-3.5 w-3.5" :class="loading ? 'animate-spin' : ''" />
          <span>重新加载</span>
        </button>

        <button
          type="submit"
          :disabled="saving || loading"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900 dark:border-slate-100 bg-slate-900 dark:bg-slate-100 px-3.5 text-[12.5px] font-semibold text-white dark:text-[#090B0E] shadow-[0_1px_2px_rgba(15,23,42,0.14)] dark:shadow-none transition-colors hover:bg-slate-800 dark:hover:bg-white disabled:opacity-50 whitespace-nowrap"
        >
          <Save class="h-3.5 w-3.5" />
          <span>{{ saving ? '正在保存...' : '保存系统配置' }}</span>
        </button>
      </div>
    </div>

    <Alert v-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- Section 1: Tenant Admission & Default Quotas (1:2 Grid) -->
    <section class="grid grid-cols-1 gap-6 lg:grid-cols-3">
      <div class="space-y-1.5 lg:col-span-1">
        <h2 class="text-[14.5px] font-semibold text-slate-900 dark:text-slate-100">
          租户准入与默认配额
        </h2>
        <p class="text-[12.5px] leading-relaxed text-slate-500 dark:text-slate-400">
          控制系统是否开放访客自助注册，并定义新开通普通租户的初始注册设备容量与中继令牌桶带宽上限。已有租户的独立配额不受默认值变更影响。
        </p>
      </div>

      <div
        class="lg:col-span-2 space-y-4 rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] p-5 shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
      >
        <div
          class="flex items-center justify-between gap-4 rounded-[9px] border border-slate-900/[0.06] dark:border-white/[0.06] bg-slate-50/70 dark:bg-[#0B0E13] px-4 py-3"
        >
          <div class="space-y-0.5">
            <div class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
              允许开放自助注册
            </div>
            <p class="text-[12px] text-slate-500 dark:text-slate-400">
              关闭后仅允许平台管理员在后台手动创建租户账号，登录页与客户端将隐藏公开注册入口。
            </p>
          </div>
          <Switch v-model="draft.openSignup" />
        </div>

        <div class="grid gap-4 sm:grid-cols-2 tabular-nums">
          <div class="space-y-1.5">
            <Label for="cfg-default-nodes">新租户默认节点上限</Label>
            <Input
              id="cfg-default-nodes"
              v-model="draft.initNodeLimit"
              type="number"
              min="0"
              class="font-mono tabular-nums"
            />
            <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
              单位：台（填 0 表示默认不限制接入设备数量）。
            </p>
          </div>

          <div class="space-y-1.5">
            <div class="flex items-center justify-between gap-2">
              <Label for="cfg-default-kbps">新租户默认中继带宽上限 Kbps</Label>
              <span class="font-mono text-[11px] font-semibold text-emerald-600 dark:text-emerald-400">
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
            <div class="flex flex-wrap items-center gap-1 pt-0.5">
              <button
                v-for="preset in defaultRelayPresets"
                :key="preset.kbps"
                type="button"
                @click="draft.initRelayKbps = preset.kbps"
                class="rounded-[5px] border px-2 py-0.5 font-mono text-[10.5px] transition-colors tabular-nums whitespace-nowrap"
                :class="
                  Number(draft.initRelayKbps) === preset.kbps
                    ? 'border-slate-900 dark:border-emerald-400 bg-slate-900 dark:bg-emerald-500/20 text-white dark:text-emerald-300 font-semibold'
                    : 'border-slate-200 dark:border-white/10 bg-slate-50 dark:bg-[#0B0E13] text-slate-600 dark:text-slate-300 hover:border-slate-400 dark:hover:border-white/25'
                "
              >
                {{ preset.label }}
              </button>
            </div>
          </div>
        </div>
      </div>
    </section>

    <div class="h-px bg-[#EEF1F5] dark:bg-white/[0.06]" />

    <!-- Section 2: Public Signaling & Dual-Port STUN Gateway (1:2 Grid) -->
    <section class="grid grid-cols-1 gap-6 lg:grid-cols-3">
      <div class="space-y-1.5 lg:col-span-1">
        <h2 class="text-[14.5px] font-semibold text-slate-900 dark:text-slate-100">
          公网信令与 STUN 穿透网关
        </h2>
        <p class="text-[12.5px] leading-relaxed text-slate-500 dark:text-slate-400">
          用于生成跨号共享深链接并供组网守护进程执行双端口 RFC 5389 映射检测，自动判别 Easy Cone 与顺序对称 NAT 步长。
        </p>
      </div>

      <div
        class="lg:col-span-2 space-y-4 rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] p-5 shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
      >
        <div class="space-y-1.5">
          <Label for="cfg-public-url">公网服务地址 URL</Label>
          <Input
            id="cfg-public-url"
            v-model="draft.publicUrl"
            placeholder="例如: https://mesh.sshmon.io 或 http://203.0.113.10:8090"
            class="font-mono text-[13px]"
          />
          <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
            签发 <code class="font-mono text-[11px]">sshmon://share/...</code> 链接与节点引导接入时使用；留空则按当前请求主机名自动推断。
          </p>
        </div>

        <div class="grid gap-4 sm:grid-cols-2 tabular-nums">
          <div class="space-y-1.5">
            <Label for="cfg-stun-port-1">STUN 探测端口 1</Label>
            <Input
              id="cfg-stun-port-1"
              v-model="draft.stunPrimaryPort"
              type="number"
              min="1"
              max="65535"
              class="font-mono tabular-nums"
            />
          </div>

          <div class="space-y-1.5">
            <Label for="cfg-stun-port-2">STUN 探测端口 2</Label>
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

        <div
          class="rounded-[8px] border border-slate-900/[0.06] dark:border-white/[0.06] bg-slate-50/70 dark:bg-[#0B0E13] px-3.5 py-2.5 text-[12px] text-slate-600 dark:text-slate-400 tabular-nums"
        >
          安全组放行提示：请在宿主机防火墙同时开放 UDP
          <code class="font-mono font-semibold text-slate-900 dark:text-slate-200">:{{ draft.stunPrimaryPort || 3478 }}</code>
          与
          <code class="font-mono font-semibold text-slate-900 dark:text-slate-200">:{{ draft.stunSecondaryPort || 3479 }}</code>
          双端口，确保客户端完成两次独立映射采样以提升直连打洞率。
        </div>
      </div>
    </section>

    <div class="h-px bg-[#EEF1F5] dark:bg-white/[0.06]" />

    <!-- Section 3: Apple APNs 7x24 Alert Gateway (1:2 Grid) -->
    <section class="grid grid-cols-1 gap-6 lg:grid-cols-3">
      <div class="space-y-2.5 lg:col-span-1">
        <div class="space-y-1.5">
          <h2 class="text-[14.5px] font-semibold text-slate-900 dark:text-slate-100">
            Apple APNs 7×24 告警网关
          </h2>
          <p class="text-[12.5px] leading-relaxed text-slate-500 dark:text-slate-400">
            基于 HTTP/2 与 ES256 令牌签名直连 Apple 官方推送网关，在主机 CPU/内存/磁盘越限或节点失联时向 iPhone 与 Apple Watch 发送时效性紧急告警。
          </p>
        </div>

        <div>
          <span
            v-if="draft.keyStoredOnServer"
            class="inline-flex items-center gap-1.5 rounded-full border border-emerald-500/25 bg-emerald-50 dark:bg-emerald-500/12 px-2.5 py-1 text-[11.5px] font-semibold text-emerald-700 dark:text-emerald-400"
          >
            <CheckCircle2 class="h-3.5 w-3.5" />
            <span>.p8 私钥状态：已在服务端加密就绪</span>
          </span>
          <span
            v-else
            class="inline-flex items-center gap-1.5 rounded-full border border-slate-200 dark:border-white/10 bg-slate-100 dark:bg-white/[0.06] px-2.5 py-1 text-[11.5px] font-medium text-slate-600 dark:text-slate-400"
          >
            <KeyRound class="h-3.5 w-3.5" />
            <span>.p8 私钥状态：尚未导入</span>
          </span>
        </div>
      </div>

      <div
        class="lg:col-span-2 space-y-4 rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-white dark:bg-[#141820] p-5 shadow-[0_1px_2px_rgba(15,23,42,0.035)] dark:shadow-none"
      >
        <!-- Enable APNs Switch + .p8 Status Pill -->
        <div
          class="flex flex-wrap items-center justify-between gap-3 rounded-[9px] border border-slate-900/[0.06] dark:border-white/[0.06] bg-slate-50/70 dark:bg-[#0B0E13] px-4 py-3"
        >
          <div class="space-y-0.5">
            <div class="flex items-center gap-2">
              <span class="text-[13px] font-semibold text-slate-900 dark:text-slate-100">
                启用 APNs 推送
              </span>
              <span
                v-if="draft.keyStoredOnServer"
                class="rounded-full border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/15 px-2 py-0.5 text-[10.5px] font-semibold text-emerald-700 dark:text-emerald-300"
              >
                .p8 已托管
              </span>
            </div>
            <p class="text-[12px] text-slate-500 dark:text-slate-400">
              启用后云端迟滞告警引擎将自动向绑定设备下发时效性告警与恢复通知。
            </p>
          </div>
          <Switch v-model="draft.pushActive" />
        </div>

        <!-- Concentric Environment Selector -->
        <div class="space-y-1.5">
          <Label>推送环境 Production / Sandbox</Label>
          <div
            class="inline-flex w-full sm:w-auto items-center gap-0.5 rounded-[8px] bg-slate-100 dark:bg-[#0B0E13] border border-transparent dark:border-white/[0.06] p-[3px]"
          >
            <button
              type="button"
              @click="draft.environment = 'production'"
              class="flex-1 sm:flex-initial rounded-[5px] px-3 py-1.5 text-[12px] transition-all whitespace-nowrap"
              :class="
                draft.environment === 'production'
                  ? 'bg-white dark:bg-[#1E2430] font-semibold text-slate-900 dark:text-slate-50 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:shadow-none'
                  : 'font-medium text-slate-600 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-200'
              "
            >
              Production · 正式生产环境
            </button>
            <button
              type="button"
              @click="draft.environment = 'sandbox'"
              class="flex-1 sm:flex-initial rounded-[5px] px-3 py-1.5 text-[12px] transition-all whitespace-nowrap"
              :class="
                draft.environment === 'sandbox'
                  ? 'bg-white dark:bg-[#1E2430] font-semibold text-slate-900 dark:text-slate-50 shadow-[0_1px_2px_rgba(15,23,42,0.06)] dark:shadow-none'
                  : 'font-medium text-slate-600 dark:text-slate-400 hover:text-slate-900 dark:hover:text-slate-200'
              "
            >
              Sandbox · 沙盒调试环境
            </button>
          </div>
          <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
            TestFlight 与 App Store 正式包请选择 Production；Xcode 本地真机联调请选择 Sandbox。
          </p>
        </div>

        <!-- Team ID / Key ID / Bundle ID -->
        <div class="grid gap-4 sm:grid-cols-3">
          <div class="space-y-1.5">
            <Label for="cfg-apns-team">Team ID</Label>
            <Input
              id="cfg-apns-team"
              v-model="draft.teamId"
              placeholder="10 位团队标识"
              maxlength="32"
              class="font-mono text-[13px]"
            />
          </div>

          <div class="space-y-1.5">
            <Label for="cfg-apns-key">Key ID</Label>
            <Input
              id="cfg-apns-key"
              v-model="draft.keyId"
              placeholder="10 位密钥标识"
              maxlength="32"
              class="font-mono text-[13px]"
            />
          </div>

          <div class="space-y-1.5">
            <Label for="cfg-apns-bundle">Bundle ID</Label>
            <Input
              id="cfg-apns-bundle"
              v-model="draft.bundleId"
              placeholder="local.sshmon.ios"
              class="font-mono text-[13px]"
            />
          </div>
        </div>

        <!-- .p8 PEM Private Key Upload / Replace -->
        <div class="space-y-2">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-2">
              <Label for="cfg-apns-pem">.p8 签名私钥 (PEM 只写托管)</Label>
              <span
                v-if="draft.keyStoredOnServer && !draft.pemInput"
                class="rounded-full border border-emerald-500/20 bg-emerald-50 dark:bg-emerald-500/12 px-2 py-0.5 text-[10.5px] font-semibold text-emerald-700 dark:text-emerald-400"
              >
                ● 当前密钥有效
              </span>
              <span
                v-else-if="draft.pemInput"
                class="rounded-full border border-amber-500/25 bg-amber-50 dark:bg-amber-500/12 px-2 py-0.5 text-[10.5px] font-semibold text-amber-700 dark:text-amber-300"
              >
                待保存替换新密钥
              </span>
            </div>

            <div class="flex items-center gap-2">
              <span
                v-if="selectedP8FileName"
                class="font-mono text-[11px] text-slate-500 dark:text-slate-400"
              >
                {{ selectedP8FileName }}
              </span>

              <button
                v-if="draft.pemInput"
                type="button"
                @click="clearPendingPem"
                class="inline-flex h-7 items-center gap-1 rounded-[6px] border border-slate-200 dark:border-white/10 bg-white dark:bg-[#0B0E13] px-2 text-[11.5px] font-medium text-slate-600 dark:text-slate-300 hover:bg-slate-50 whitespace-nowrap"
              >
                <X class="h-3 w-3" />
                <span>清空</span>
              </button>

              <input
                ref="p8FileInput"
                type="file"
                accept=".p8,.pem,text/plain"
                class="hidden"
                @change="handleP8FileSelected"
              />
              <button
                type="button"
                @click="triggerP8Upload"
                class="inline-flex h-7 items-center gap-1.5 rounded-[6px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#181E29] px-2.5 text-[12px] font-medium text-slate-900 dark:text-slate-100 transition-colors hover:bg-slate-50 dark:hover:bg-[#202736] whitespace-nowrap"
              >
                <Upload class="h-3.5 w-3.5 text-slate-500 dark:text-slate-400" />
                <span>导入 .p8 文件</span>
              </button>
            </div>
          </div>

          <textarea
            id="cfg-apns-pem"
            v-model="draft.pemInput"
            rows="5"
            :placeholder="
              draft.keyStoredOnServer
                ? '服务端已加密保存 .p8 私钥（出于安全策略不回显原文）。留空直接保存将保留现有私钥；粘贴新 PEM 内容或导入新 .p8 文件即可无缝轮换密钥。'
                : '-----BEGIN PRIVATE KEY-----\nMIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQg...\n-----END PRIVATE KEY-----'
            "
            class="w-full rounded-[8px] border border-slate-900/[0.12] dark:border-white/[0.1] bg-slate-50/60 dark:bg-[#0B0E13] px-3 py-2.5 font-mono text-[12px] leading-relaxed text-slate-900 dark:text-slate-100 placeholder:text-slate-400 dark:placeholder:text-slate-500 focus:border-emerald-500 focus:bg-white dark:focus:bg-[#0E1219] focus:outline-none"
          />
          <p class="text-[11.5px] text-slate-500 dark:text-slate-400">
            只写保护机制：私钥提交后仅驻留服务端受控存储，读取配置接口永不返回私钥明文；ES256 签名令牌在内存自动续期并自动剔除失效设备标识。
          </p>
        </div>
      </div>
    </section>

    <!-- Bottom Action Bar -->
    <div
      class="flex flex-col gap-3 rounded-[12px] border border-slate-900/[0.075] dark:border-white/[0.075] bg-[#FAFBFD] dark:bg-[#141820] px-5 py-3.5 sm:flex-row sm:items-center sm:justify-between"
    >
      <div class="text-[12px] text-slate-500 dark:text-slate-400">
        所有网关与推送配置保存后立即在控制面生效，无需重启服务进程。
      </div>

      <div class="flex items-center justify-end gap-2">
        <button
          type="button"
          :disabled="loading || saving"
          @click="loadSettings"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900/[0.13] dark:border-white/[0.13] bg-white dark:bg-[#181E29] px-3.5 text-[12.5px] font-medium text-slate-700 dark:text-slate-200 transition-colors hover:bg-slate-50 dark:hover:bg-[#202736] disabled:opacity-50 whitespace-nowrap"
        >
          <span>放弃未保存修改</span>
        </button>

        <button
          type="submit"
          :disabled="saving || loading"
          class="inline-flex h-[33px] items-center gap-1.5 rounded-[8px] border border-slate-900 dark:border-slate-100 bg-slate-900 dark:bg-slate-100 px-4 text-[12.5px] font-semibold text-white dark:text-[#090B0E] shadow-[0_1px_2px_rgba(15,23,42,0.14)] dark:shadow-none transition-colors hover:bg-slate-800 dark:hover:bg-white disabled:opacity-50 whitespace-nowrap"
        >
          <Save class="h-3.5 w-3.5" />
          <span>{{ saving ? '正在保存...' : '保存系统配置' }}</span>
        </button>
      </div>
    </div>
  </form>
</template>
