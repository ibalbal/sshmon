<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import {
  AlertCircle,
  ArrowLeft,
  CheckCircle2,
  Eye,
  EyeOff,
  Fingerprint,
  KeyRound,
  Lock,
  Moon,
  QrCode,
  ShieldCheck,
  Smartphone,
  Sun,
} from 'lucide-vue-next'
import { ApiError } from '@/lib/api'
import {
  formatWebAuthnError,
  isConditionalMediationAvailable,
  isPasskeyAbortError,
  isPasskeySupported,
  isSecureWebAuthnContext,
} from '@/lib/webauthn'
import { useAuthStore } from '@/stores/auth'
import { useTheme } from '@/composables/useTheme'
import { useToast } from '@/composables/useToast'
import OtpPinInput from '@/components/OtpPinInput.vue'
import { Alert, AlertDescription } from '@/components/ui/alert'
import { Badge } from '@/components/ui/badge'
import { Button } from '@/components/ui/button'
import {
  Card,
  CardContent,
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from '@/components/ui/card'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Separator } from '@/components/ui/separator'
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs'
import {
  Tooltip,
  TooltipContent,
  TooltipProvider,
  TooltipTrigger,
} from '@/components/ui/tooltip'

const auth = useAuthStore()
const router = useRouter()
const route = useRoute()
const { theme, toggleTheme } = useTheme()
const { toast } = useToast()

const activeTab = ref<'login' | 'register'>(
  route.query.tab === 'register' ? 'register' : 'login',
)

const loginUsername = ref('')
const loginPassword = ref('')
const loginTotpPin = ref('')
const loginRecoveryCode = ref('')
const totpStepRequired = ref(false)
const useRecoveryMode = ref(false)
const showLoginPassword = ref(false)

const regUsername = ref('')
const regPassword = ref('')
const regConfirm = ref('')
const showRegPassword = ref(false)

const loading = ref(false)
const passkeyLoading = ref(false)
const errorMsg = ref('')

const passkeySupported = ref(false)
const secureContext = ref(true)
const conditionalReady = ref(false)

const otpPinRef = ref<InstanceType<typeof OtpPinInput> | null>(null)

let conditionalController: AbortController | null = null
let unmounted = false

const effectiveTotpCode = computed(() =>
  useRecoveryMode.value ? loginRecoveryCode.value.trim() : loginTotpPin.value.trim(),
)

function abortConditionalMediation() {
  if (conditionalController) {
    conditionalController.abort()
    conditionalController = null
  }
}

async function startConditionalMediation() {
  if (
    unmounted ||
    activeTab.value !== 'login' ||
    totpStepRequired.value ||
    loading.value ||
    passkeyLoading.value
  ) {
    return
  }

  const available = await isConditionalMediationAvailable()
  conditionalReady.value = available
  if (
    !available ||
    unmounted ||
    activeTab.value !== 'login' ||
    totpStepRequired.value
  ) {
    return
  }

  abortConditionalMediation()
  const ctrl = new AbortController()
  conditionalController = ctrl

  try {
    const res = await auth.loginWithPasskey(undefined, 'conditional', ctrl.signal)
    if (unmounted) return
    toast({
      title: `通行密钥验证通过，@${res.user.username}`,
      description: '已通过系统自动填充通行密钥进入零信任工作台',
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
    if (ctrl.signal.aborted || isPasskeyAbortError(err) || unmounted) {
      return
    }
    errorMsg.value = formatWebAuthnError(err)
  } finally {
    if (conditionalController === ctrl) {
      conditionalController = null
    }
  }
}

watch(
  () => route.query.tab,
  (qTab) => {
    const nextTab = qTab === 'register' ? 'register' : 'login'
    if (nextTab !== activeTab.value) {
      switchTab(nextTab, false)
    }
  },
)

function switchTab(tab: string | number, syncQuery = true) {
  const next = tab === 'register' ? 'register' : 'login'
  activeTab.value = next
  totpStepRequired.value = false
  useRecoveryMode.value = false
  loginTotpPin.value = ''
  loginRecoveryCode.value = ''
  errorMsg.value = ''

  if (syncQuery) {
    const nextQuery = { ...route.query }
    if (next === 'register') {
      nextQuery.tab = 'register'
    } else {
      delete nextQuery.tab
    }
    void router.replace({ path: '/login', query: nextQuery })
  }

  if (next === 'register') {
    abortConditionalMediation()
  } else {
    void startConditionalMediation()
  }
}

function exitTotpStep() {
  totpStepRequired.value = false
  useRecoveryMode.value = false
  loginTotpPin.value = ''
  loginRecoveryCode.value = ''
  errorMsg.value = ''
  void startConditionalMediation()
}

function toggleRecoveryMode() {
  useRecoveryMode.value = !useRecoveryMode.value
  loginTotpPin.value = ''
  loginRecoveryCode.value = ''
  errorMsg.value = ''
  if (!useRecoveryMode.value) {
    void nextTick(() => otpPinRef.value?.focus())
  }
}

function navigateAfterAuth() {
  const redirect = typeof route.query.redirect === 'string' ? route.query.redirect : ''
  if (redirect && redirect.startsWith('/') && redirect !== '/login') {
    router.replace(redirect)
  } else {
    router.replace('/my-nodes')
  }
}

async function handlePasskeyLogin() {
  errorMsg.value = ''
  if (!secureContext.value) {
    errorMsg.value =
      '通行密钥仅支持在 HTTPS 安全域名或 http://localhost 本地环境下调用，请通过 HTTPS 访问控制台'
    return
  }
  if (!passkeySupported.value) {
    errorMsg.value = '当前浏览器或设备不支持 WebAuthn 通行密钥，请改用密码登录'
    return
  }

  abortConditionalMediation()
  passkeyLoading.value = true
  try {
    const res = await auth.loginWithPasskey(
      loginUsername.value.trim() || undefined,
      'optional',
    )
    toast({
      title: `欢迎回来，@${res.user.username}`,
      description: '已通过 FIDO2 通行密钥硬件签名完成身份核验',
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
    if (!isPasskeyAbortError(err)) {
      errorMsg.value = formatWebAuthnError(err)
    }
    void startConditionalMediation()
  } finally {
    passkeyLoading.value = false
  }
}

async function handleLogin() {
  errorMsg.value = ''
  if (!loginUsername.value.trim() || !loginPassword.value) {
    errorMsg.value = '请输入用户名与登录密码'
    return
  }

  if (totpStepRequired.value && !effectiveTotpCode.value) {
    errorMsg.value = useRecoveryMode.value
      ? '请输入 8 位应急恢复码（例如 XXXX-XXXX）'
      : '请输入完整的 6 位动态验证码'
    return
  }

  abortConditionalMediation()
  loading.value = true
  try {
    const res = await auth.login({
      username: loginUsername.value.trim(),
      password: loginPassword.value,
      ...(effectiveTotpCode.value ? { totpCode: effectiveTotpCode.value } : {}),
    })
    toast({
      title: `欢迎回来，@${res.user.username}`,
      description:
        res.user.role === 'admin'
          ? '已登录平台治理与个人云监控工作台'
          : '已进入个人异地组网与云监控工作台',
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
    if (err instanceof ApiError && err.totpRequired) {
      const firstEntry = !totpStepRequired.value
      totpStepRequired.value = true
      if (firstEntry) {
        errorMsg.value = ''
        void nextTick(() => otpPinRef.value?.focus())
        return
      }
    }
    errorMsg.value = err instanceof Error ? err.message : '登录失败，请检查账号或密码'
    if (!totpStepRequired.value) {
      void startConditionalMediation()
    }
  } finally {
    loading.value = false
  }
}

function handleOtpComplete(code: string) {
  loginTotpPin.value = code
  if (!loading.value && totpStepRequired.value && !useRecoveryMode.value) {
    void handleLogin()
  }
}

async function handleRegister() {
  errorMsg.value = ''
  const username = regUsername.value.trim()
  if (!username || !regPassword.value) {
    errorMsg.value = '请填写新账号用户名与登录密码'
    return
  }
  if (regPassword.value.length < 8) {
    errorMsg.value = '安全策略要求密码长度至少为 8 位字符'
    return
  }
  if (regPassword.value !== regConfirm.value) {
    errorMsg.value = '两次输入的密码不一致'
    return
  }

  abortConditionalMediation()
  loading.value = true
  try {
    const res = await auth.register({
      username,
      password: regPassword.value,
    })
    toast({
      title: '账号注册成功',
      description:
        res.user.role === 'admin'
          ? '系统首个账号已自动授予平台管理员权限，建议前往安全中心绑定通行密钥'
          : `欢迎加入 SSH Mon，@${res.user.username}`,
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '注册失败，当前可能未开启开放注册'
  } finally {
    loading.value = false
  }
}

onMounted(() => {
  secureContext.value = isSecureWebAuthnContext()
  passkeySupported.value = isPasskeySupported()
  if (activeTab.value === 'login') {
    void startConditionalMediation()
  }
})

onBeforeUnmount(() => {
  unmounted = true
  abortConditionalMediation()
})
</script>

<template>
  <TooltipProvider :delay-duration="200">
    <div class="grid min-h-svh grid-cols-12 bg-background text-foreground">
      <!-- Left Panel: Deep Obsidian Brand & Security Architecture Showcase -->
      <aside
        class="relative hidden flex-col justify-between overflow-hidden border-r border-white/10 bg-[#07090e] p-10 text-zinc-100 lg:col-span-5 lg:flex xl:col-span-6 xl:p-14"
      >
        <!-- Subtle Architectural Grid & Emerald Aurora -->
        <div
          aria-hidden="true"
          class="pointer-events-none absolute inset-0 opacity-35"
          style="
            background-image: linear-gradient(to right, rgba(255, 255, 255, 0.05) 1px, transparent 1px),
              linear-gradient(to bottom, rgba(255, 255, 255, 0.05) 1px, transparent 1px);
            background-size: 36px 36px;
          "
        />
        <div
          aria-hidden="true"
          class="pointer-events-none absolute -top-28 -left-24 size-96 rounded-full bg-emerald-500/15 blur-3xl"
        />
        <div
          aria-hidden="true"
          class="pointer-events-none absolute right-0 bottom-0 size-96 rounded-full bg-cyan-500/10 blur-3xl"
        />

        <!-- Top Navigation & Brand -->
        <div class="relative z-10 flex items-center justify-between gap-4">
          <div class="flex items-center gap-2.5">
            <span
              class="inline-flex size-9 items-center justify-center rounded-xl border border-emerald-400/25 bg-zinc-900/90 shadow-sm"
            >
              <svg width="18" height="18" viewBox="0 0 16 16" fill="none" aria-hidden="true">
                <path
                  d="M3.2 13L6.4 3M7.2 13L10.4 3M11.2 13L14.4 3"
                  class="stroke-emerald-400"
                  stroke-width="1.9"
                  stroke-linecap="round"
                />
              </svg>
            </span>
            <span class="text-base font-semibold tracking-tight text-white">SSH Mon</span>
            <Badge
              variant="outline"
              class="border-emerald-400/30 bg-emerald-500/10 px-1.5 py-0 font-mono text-[11px] text-emerald-300"
            >
              Zero-Trust Mesh
            </Badge>
          </div>

          <Button
            type="button"
            variant="ghost"
            size="sm"
            class="gap-1.5 border border-white/10 bg-white/5 text-xs text-zinc-200 hover:bg-white/10 hover:text-white"
            @click="router.push('/')"
          >
            <ArrowLeft class="size-3.5" />
            <span>返回产品官网</span>
          </Button>
        </div>

        <!-- Center Security Architecture Narrative -->
        <div class="relative z-10 my-auto max-w-xl space-y-7 py-10">
          <div class="space-y-3">
            <div
              class="inline-flex items-center gap-2 rounded-full border border-emerald-400/25 bg-emerald-500/10 px-3 py-1 text-xs font-medium text-emerald-300"
            >
              <Fingerprint class="size-3.5" />
              <span>W3C WebAuthn 通行密钥 · iOS「密码」App 原生协同</span>
            </div>
            <h1 class="text-3xl leading-tight font-semibold tracking-tight text-white xl:text-4xl">
              硬件级无密码认证，
              <span class="block text-emerald-400">守护每一条跨网直连隧道。</span>
            </h1>
            <p class="text-sm leading-relaxed text-zinc-400">
              从 iCloud 钥匙串 Face ID 免密秒登，到 Ed25519 最小权限共享票据与陌生节点沙箱隔离，SSH Mon
              让个人与团队基础设施兼具极致速度与零信任水位。
            </p>
          </div>

          <!-- Architecture Feature Pillars -->
          <div class="space-y-3">
            <div
              class="flex items-start gap-3.5 rounded-xl border border-white/10 bg-white/[0.03] p-4 backdrop-blur-xs"
            >
              <div
                class="mt-0.5 flex size-8 shrink-0 items-center justify-center rounded-lg border border-emerald-400/25 bg-emerald-500/10 text-emerald-300"
              >
                <Smartphone class="size-4" />
              </div>
              <div class="space-y-1">
                <div class="flex items-center gap-2 text-sm font-medium text-zinc-100">
                  <span>Apple「密码」App 与跨端扫码登录</span>
                  <span
                    class="rounded border border-emerald-400/20 bg-emerald-500/10 px-1.5 py-0.5 font-mono text-[10px] text-emerald-300"
                  >
                    ES256 / Ed25519
                  </span>
                </div>
                <p class="text-xs leading-relaxed text-zinc-400">
                  本机直接通过 Touch ID / Face ID 签名；在 PC 电脑登录时可使用 iPhone 系统相机扫描系统验证二维码，私钥永不离开安全隔区。
                </p>
              </div>
            </div>

            <div
              class="flex items-start gap-3.5 rounded-xl border border-white/10 bg-white/[0.03] p-4 backdrop-blur-xs"
            >
              <div
                class="mt-0.5 flex size-8 shrink-0 items-center justify-center rounded-lg border border-cyan-400/25 bg-cyan-500/10 text-cyan-300"
              >
                <QrCode class="size-4" />
              </div>
              <div class="space-y-1">
                <div class="text-sm font-medium text-zinc-100">
                  RFC 6238 动态口令与 8 组应急恢复码
                </div>
                <p class="text-xs leading-relaxed text-zinc-400">
                  内置零依赖 ISO 18004 二维码引擎，一键唤醒系统密码器填充 6 位动态码，并提供离线 `.txt` 备份单兜底。
                </p>
              </div>
            </div>

            <div
              class="flex items-start gap-3.5 rounded-xl border border-white/10 bg-white/[0.03] p-4 backdrop-blur-xs"
            >
              <div
                class="mt-0.5 flex size-8 shrink-0 items-center justify-center rounded-lg border border-amber-400/25 bg-amber-500/10 text-amber-300"
              >
                <ShieldCheck class="size-4" />
              </div>
              <div class="space-y-1">
                <div class="text-sm font-medium text-zinc-100">
                  QUIC 穿透票据验签与新设备准入隔离
                </div>
                <p class="text-xs leading-relaxed text-zinc-400">
                  支持开启陌生设备默认隔离审批，即使密码意外泄露亦无法直接打洞或接入同账号内网路由。
                </p>
              </div>
            </div>
          </div>
        </div>

        <!-- Bottom Telemetry Trust Strip -->
        <div
          class="relative z-10 flex flex-wrap items-center justify-between gap-3 border-t border-white/10 pt-5 font-mono text-xs text-zinc-400"
        >
          <div class="flex flex-wrap items-center gap-2">
            <span class="inline-flex items-center gap-1.5 text-emerald-300">
              <CheckCircle2 class="size-3.5" />
              FIDO2 防钓鱼域绑定
            </span>
            <span>·</span>
            <span>双端口 STUN 穿透</span>
            <span>·</span>
            <span>443 零知识密文中继</span>
          </div>
          <span class="text-zinc-500">SSH Mon Cloud Console</span>
        </div>
      </aside>

      <!-- Right Panel: Interactive Authentication Workspace -->
      <main
        class="relative col-span-12 flex flex-col justify-between px-4 py-6 sm:px-8 lg:col-span-7 lg:px-12 xl:col-span-6"
      >
        <!-- Top Utility Bar -->
        <div class="flex items-center justify-between gap-3">
          <Button
            type="button"
            variant="ghost"
            size="sm"
            class="gap-1.5 text-xs text-muted-foreground hover:text-foreground lg:invisible"
            @click="router.push('/')"
          >
            <ArrowLeft class="size-3.5" />
            <span>返回产品官网</span>
          </Button>

          <div class="flex items-center gap-2">
            <span
              v-if="conditionalReady && activeTab === 'login' && !totpStepRequired"
              class="hidden items-center gap-1.5 rounded-full border border-emerald-500/25 bg-emerald-500/10 px-2.5 py-0.5 text-[11px] font-medium text-emerald-700 sm:inline-flex dark:text-emerald-300"
            >
              <Fingerprint class="size-3" />
              <span>支持输入栏自动填充通行密钥</span>
            </span>

            <Tooltip>
              <TooltipTrigger as-child>
                <Button
                  type="button"
                  variant="outline"
                  size="icon-sm"
                  class="bg-background text-muted-foreground hover:text-foreground"
                  :aria-label="theme === 'dark' ? '切换浅色模式' : '切换深色模式'"
                  @click="toggleTheme"
                >
                  <Sun v-if="theme === 'dark'" class="size-4" />
                  <Moon v-else class="size-4" />
                </Button>
              </TooltipTrigger>
              <TooltipContent side="left">
                {{ theme === 'dark' ? '切换为浅色模式' : '切换为深色模式' }}
              </TooltipContent>
            </Tooltip>
          </div>
        </div>

        <!-- Centered Auth Card Container -->
        <div class="mx-auto my-8 w-full max-w-[432px] space-y-6">
          <!-- Mobile Brand Header -->
          <div class="flex items-center justify-center gap-2.5 lg:hidden">
            <span
              class="inline-flex size-8 items-center justify-center rounded-lg bg-zinc-900 shadow-xs dark:border dark:border-zinc-800"
            >
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
                <path
                  d="M3.2 13L6.4 3M7.2 13L10.4 3M11.2 13L14.4 3"
                  class="stroke-emerald-400"
                  stroke-width="1.9"
                  stroke-linecap="round"
                />
              </svg>
            </span>
            <span class="text-base font-semibold tracking-tight">SSH Mon</span>
            <Badge variant="outline" class="mono bg-background px-1.5 py-0 text-[11px] font-medium">
              Zero-Trust
            </Badge>
          </div>

          <!-- Dedicated Animated 2FA Verification Card -->
          <Card
            v-if="totpStepRequired && activeTab === 'login'"
            class="animate-in fade-in-0 slide-in-from-right-2 gap-5 shadow-xs"
          >
            <CardHeader class="space-y-2 text-center">
              <div
                class="mx-auto flex size-11 items-center justify-center rounded-xl border border-emerald-500/25 bg-emerald-500/10 text-emerald-600 dark:text-emerald-400"
              >
                <ShieldCheck class="size-5" />
              </div>
              <div class="space-y-1">
                <CardTitle class="text-xl font-semibold tracking-tight">
                  两步验证安全核验
                </CardTitle>
                <CardDescription class="text-xs sm:text-sm">
                  账号
                  <span class="font-mono font-medium text-foreground">@{{ loginUsername.trim() }}</span>
                  已开启双因子保护，请完成二次校验
                </CardDescription>
              </div>
            </CardHeader>

            <CardContent class="space-y-4">
              <Alert
                v-if="errorMsg"
                variant="destructive"
                class="border-destructive/30 bg-destructive/5 py-2.5"
              >
                <AlertCircle />
                <AlertDescription>{{ errorMsg }}</AlertDescription>
              </Alert>

              <form class="space-y-4" @submit.prevent="handleLogin">
                <!-- 6-Box OTP Pin Mode -->
                <div v-if="!useRecoveryMode" class="space-y-3">
                  <Label class="block text-center text-xs text-muted-foreground">
                    打开系统「密码」App 或验证器，输入当前 6 位动态验证码
                  </Label>
                  <OtpPinInput
                    ref="otpPinRef"
                    v-model="loginTotpPin"
                    :disabled="loading"
                    :invalid="Boolean(errorMsg)"
                    autofocus
                    @complete="handleOtpComplete"
                  />
                </div>

                <!-- 8-Char Recovery Code Mode -->
                <div v-else class="space-y-2">
                  <Label for="login-recovery-code" class="flex items-center gap-1.5">
                    <KeyRound class="size-3.5 text-muted-foreground" />
                    <span>一次性应急恢复码（8 位字符）</span>
                  </Label>
                  <Input
                    id="login-recovery-code"
                    v-model="loginRecoveryCode"
                    autocomplete="off"
                    placeholder="例如 A1B2-C3D4"
                    class="text-center font-mono tracking-wider uppercase"
                  />
                  <p class="text-xs text-muted-foreground">
                    每组恢复码成功验证后自动核销作废，登录后建议前往安全中心重新配置。
                  </p>
                </div>

                <Button type="submit" class="w-full" :disabled="loading">
                  {{ loading ? '正在核验动态口令...' : '完成验证并进入工作台' }}
                </Button>
              </form>

              <div class="flex flex-wrap items-center justify-between gap-2 pt-1 text-xs">
                <button
                  type="button"
                  class="inline-flex items-center gap-1 text-muted-foreground transition-colors hover:text-foreground"
                  @click="exitTotpStep"
                >
                  <ArrowLeft class="size-3.5" />
                  <span>返回切换账号或通行密钥</span>
                </button>

                <button
                  type="button"
                  class="font-medium text-emerald-600 transition-colors hover:text-emerald-700 dark:text-emerald-400 dark:hover:text-emerald-300"
                  @click="toggleRecoveryMode"
                >
                  {{ useRecoveryMode ? '改用 6 位验证器动态码' : '丢失设备？使用应急恢复码' }}
                </button>
              </div>
            </CardContent>

            <CardFooter class="border-t pt-4 text-center text-xs text-muted-foreground">
              若同时遗失验证器与恢复码，可返回使用已绑定的通行密钥登录，或联系管理员重置 2FA。
            </CardFooter>
          </Card>

          <!-- Primary Login / Register Card -->
          <Card v-else class="gap-5 shadow-xs">
            <CardHeader class="space-y-1 text-center">
              <CardTitle class="text-xl font-semibold tracking-tight">
                {{ activeTab === 'login' ? '登录云端控制台' : '注册租户工作台账号' }}
              </CardTitle>
              <CardDescription>
                {{
                  activeTab === 'login'
                    ? '支持 iOS 密码通行密钥一键免密登录或账号密码验证'
                    : '创建独立租户空间，开启异地组网穿透与 7×24 云端监控'
                }}
              </CardDescription>
            </CardHeader>

            <CardContent class="space-y-4">
              <Tabs :model-value="activeTab" @update:model-value="(v) => switchTab(v)">
                <TabsList class="grid w-full grid-cols-2">
                  <TabsTrigger value="login">账号登录</TabsTrigger>
                  <TabsTrigger value="register">注册新账号</TabsTrigger>
                </TabsList>
              </Tabs>

              <Alert
                v-if="errorMsg"
                variant="destructive"
                class="border-destructive/30 bg-destructive/5 py-2.5"
              >
                <AlertCircle />
                <AlertDescription>{{ errorMsg }}</AlertDescription>
              </Alert>

              <!-- Login Tab -->
              <div v-if="activeTab === 'login'" class="space-y-4">
                <!-- Prominent One-Click Passkey Action -->
                <div class="space-y-2">
                  <Button
                    type="button"
                    variant="outline"
                    class="h-11 w-full gap-2 border-emerald-500/35 bg-emerald-500/[0.06] font-medium text-foreground shadow-xs hover:border-emerald-500/60 hover:bg-emerald-500/[0.12] dark:border-emerald-400/30 dark:bg-emerald-400/[0.08] dark:hover:bg-emerald-400/[0.15]"
                    :disabled="passkeyLoading || loading"
                    @click="handlePasskeyLogin"
                  >
                    <Fingerprint class="size-4 text-emerald-600 dark:text-emerald-400" />
                    <span class="truncate">
                      {{
                        passkeyLoading
                          ? '正在等待系统生物识别或手机扫码...'
                          : '使用通行密钥登录（iOS 密码 / Face ID / 手机扫码）'
                      }}
                    </span>
                  </Button>
                  <p class="text-center text-[11px] leading-normal text-muted-foreground">
                    <template v-if="secureContext">
                      无需输入用户名即可直接唤起 iCloud 密码钥匙串，或用 iPhone 相机扫码跨端登录
                    </template>
                    <template v-else>
                      当前为非加密 HTTP 访问，配置 HTTPS 域名（或使用 localhost）后即可启用通行密钥
                    </template>
                  </p>
                </div>

                <div class="relative flex items-center py-0.5">
                  <Separator class="flex-1" />
                  <span class="px-3 text-[11px] text-muted-foreground select-none">
                    或使用账号密码登录
                  </span>
                  <Separator class="flex-1" />
                </div>

                <form class="space-y-4" @submit.prevent="handleLogin">
                  <div class="space-y-2">
                    <Label for="login-username">用户名</Label>
                    <Input
                      id="login-username"
                      v-model="loginUsername"
                      name="username"
                      autocomplete="username webauthn"
                      placeholder="输入账号名，例如 admin"
                    />
                  </div>

                  <div class="space-y-2">
                    <Label for="login-password">登录密码</Label>
                    <div class="relative">
                      <Input
                        id="login-password"
                        v-model="loginPassword"
                        :type="showLoginPassword ? 'text' : 'password'"
                        autocomplete="current-password"
                        placeholder="输入登录密码"
                        class="pr-9"
                      />
                      <Button
                        type="button"
                        variant="ghost"
                        size="icon-xs"
                        class="absolute top-1/2 right-1.5 -translate-y-1/2 text-muted-foreground hover:text-foreground"
                        :aria-label="showLoginPassword ? '隐藏密码' : '显示密码'"
                        @click="showLoginPassword = !showLoginPassword"
                      >
                        <EyeOff v-if="showLoginPassword" class="size-3.5" />
                        <Eye v-else class="size-3.5" />
                      </Button>
                    </div>
                  </div>

                  <Button
                    type="submit"
                    class="w-full gap-1.5"
                    :disabled="loading || passkeyLoading"
                  >
                    <Lock class="size-3.5" />
                    <span>{{ loading ? '正在验证身份...' : '密码验证并登录' }}</span>
                  </Button>
                </form>
              </div>

              <!-- Register Tab -->
              <form v-else class="space-y-4" @submit.prevent="handleRegister">
                <div class="space-y-2">
                  <Label for="reg-username">新用户名</Label>
                  <Input
                    id="reg-username"
                    v-model="regUsername"
                    autocomplete="username"
                    placeholder="字母、数字或下划线"
                  />
                </div>

                <div class="space-y-2">
                  <div class="flex items-center justify-between">
                    <Label for="reg-password">设置密码</Label>
                    <span
                      :class="[
                        'font-mono text-[11px] tabular-nums',
                        regPassword.length >= 8
                          ? 'text-emerald-600 dark:text-emerald-400'
                          : 'text-muted-foreground',
                      ]"
                    >
                      {{ regPassword.length }} / 8+ 位
                    </span>
                  </div>
                  <div class="relative">
                    <Input
                      id="reg-password"
                      v-model="regPassword"
                      :type="showRegPassword ? 'text' : 'password'"
                      autocomplete="new-password"
                      placeholder="至少 8 位字符"
                      class="pr-9"
                    />
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon-xs"
                      class="absolute top-1/2 right-1.5 -translate-y-1/2 text-muted-foreground hover:text-foreground"
                      :aria-label="showRegPassword ? '隐藏密码' : '显示密码'"
                      @click="showRegPassword = !showRegPassword"
                    >
                      <EyeOff v-if="showRegPassword" class="size-3.5" />
                      <Eye v-else class="size-3.5" />
                    </Button>
                  </div>
                </div>

                <div class="space-y-2">
                  <Label for="reg-confirm">确认密码</Label>
                  <Input
                    id="reg-confirm"
                    v-model="regConfirm"
                    :type="showRegPassword ? 'text' : 'password'"
                    autocomplete="new-password"
                    placeholder="再次输入登录密码"
                  />
                </div>

                <Button type="submit" class="w-full" :disabled="loading">
                  {{ loading ? '正在创建账号...' : '注册并进入工作台' }}
                </Button>
              </form>
            </CardContent>

            <CardFooter
              class="flex flex-col gap-1.5 border-t pt-4 text-center text-xs text-muted-foreground"
            >
              <p v-if="activeTab === 'register'">
                注册成功后可在「安全与通行密钥」页面一键绑定 iOS 密码通行密钥与 2FA 二维码。
              </p>
              <p v-else>
                若平台管理员已关闭自助注册，请联系管理员为您分配工作台账号。
              </p>
            </CardFooter>
          </Card>
        </div>

        <!-- Bottom Subtle Footer -->
        <div
          class="flex flex-wrap items-center justify-center gap-2 text-center text-xs text-muted-foreground"
        >
          <span>QUIC + Ed25519 票据验签</span>
          <span>·</span>
          <span>WebAuthn 通行密钥</span>
          <span>·</span>
          <span>零落盘实时快照池</span>
        </div>
      </main>
    </div>
  </TooltipProvider>
</template>
