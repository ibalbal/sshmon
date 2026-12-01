<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { useRouter } from 'vue-router'
import {
  AlertCircle,
  ArrowRight,
  Check,
  Cloud,
  Copy,
  Download,
  ExternalLink,
  Eye,
  EyeOff,
  Fingerprint,
  KeyRound,
  Laptop,
  Pencil,
  Plus,
  QrCode,
  RefreshCw,
  ShieldAlert,
  ShieldCheck,
  Smartphone,
  Trash2,
} from 'lucide-vue-next'
import { api } from '@/lib/api'
import {
  createPasskeyCredential,
  formatWebAuthnError,
  isPasskeySupported,
  isSecureWebAuthnContext,
} from '@/lib/webauthn'
import type { PasskeyInfo, TOTPSetupResponse } from '@/types/api'
import { useAuthStore } from '@/stores/auth'
import { useToast } from '@/composables/useToast'
import QrCodeCard from '@/components/QrCodeCard.vue'
import OtpPinInput from '@/components/OtpPinInput.vue'
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert'
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from '@/components/ui/alert-dialog'
import { Badge } from '@/components/ui/badge'
import { Button, buttonVariants } from '@/components/ui/button'
import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from '@/components/ui/card'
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
import { ScrollArea, ScrollBar } from '@/components/ui/scroll-area'
import { Separator } from '@/components/ui/separator'
import { Skeleton } from '@/components/ui/skeleton'
import { Switch } from '@/components/ui/switch'
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table'
import {
  Tooltip,
  TooltipContent,
  TooltipProvider,
  TooltipTrigger,
} from '@/components/ui/tooltip'

const router = useRouter()
const authStore = useAuthStore()
const { toast } = useToast()

const PRESET_PASSKEY_NAMES = [
  'iPhone · iOS 密码',
  'Mac · Touch ID',
  '跨设备扫码通行密钥',
  '硬件安全密钥',
] as const

// Passkeys State
const passkeys = ref<PasskeyInfo[]>([])
const loadingPasskeys = ref(true)
const passkeyLoadError = ref('')
const refreshing = ref(false)
const passkeyNameInput = ref<string>(PRESET_PASSKEY_NAMES[0])
const registeringPasskey = ref(false)

const secureContext = ref(true)
const passkeySupported = ref(false)

// Rename Passkey Dialog
const renameDialogOpen = ref(false)
const renameTarget = ref<PasskeyInfo | null>(null)
const renameInput = ref('')
const renamingPasskey = ref(false)

// Revoke Passkey AlertDialog
const revokeTarget = ref<PasskeyInfo | null>(null)
const revokeDialogOpen = ref(false)
const revokingPasskey = ref(false)

// 2FA TOTP Wizard State
const totpSetupData = ref<TOTPSetupResponse | null>(null)
const totpPassword = ref('')
const totpCodeInput = ref('')
const totpRecoveryCodes = ref<string[]>([])
const totpBusy = ref(false)

// 2FA Disable State
const disableFormOpen = ref(false)
const disableUseRecovery = ref(false)
const disablePassword = ref('')
const disablePinCode = ref('')
const disableRecoveryCode = ref('')

// Clipboard Feedback State
const copiedKey = ref<'secret' | 'uri' | 'recovery' | null>(null)
let copiedTimer: number | undefined

// Password Rotation State
const currentPassword = ref('')
const newPassword = ref('')
const confirmPassword = ref('')
const showPasswords = ref(false)
const changingPassword = ref(false)
const passwordError = ref('')

// Device Approval Quarantine State
const approvalBusy = ref(false)

const strongAuthEnabled = computed(
  () => Boolean(authStore.user?.totpEnabled) || passkeys.value.length > 0,
)

const groupedSecret = computed(() => {
  const raw = (totpSetupData.value?.secret ?? '').replace(/\s+/g, '').toUpperCase()
  if (!raw) return ''
  return raw.match(/.{1,4}/g)?.join(' ') ?? raw
})

const activeWizardStep = computed<1 | 2 | 3>(() => {
  if (totpRecoveryCodes.value.length > 0) return 3
  if (totpSetupData.value && totpCodeInput.value.length > 0) return 2
  return 1
})

async function loadPasskeys() {
  loadingPasskeys.value = true
  passkeyLoadError.value = ''
  try {
    passkeys.value = await api.auth.listPasskeys()
  } catch (err) {
    passkeyLoadError.value = err instanceof Error ? err.message : '读取通行密钥列表失败'
  } finally {
    loadingPasskeys.value = false
  }
}

async function refreshAll(showToast = false) {
  refreshing.value = true
  try {
    await Promise.all([loadPasskeys(), authStore.refreshProfile()])
    if (showToast && !passkeyLoadError.value) {
      toast({
        title: '安全状态已同步',
        description: '通行密钥、两步验证与设备隔离配置均为最新状态',
        variant: 'default',
      })
    }
  } finally {
    refreshing.value = false
  }
}

async function handleRegisterPasskey() {
  if (!secureContext.value) {
    toast({
      title: '需要 HTTPS 安全上下文',
      description: '通行密钥仅支持在 HTTPS 域名或 http://localhost 环境下创建',
      variant: 'destructive',
    })
    return
  }
  if (!passkeySupported.value) {
    toast({
      title: '当前浏览器不支持通行密钥',
      description: '请使用最新版 Safari、Chrome 或 Edge 浏览器绑定通行密钥',
      variant: 'destructive',
    })
    return
  }

  const chosenName = passkeyNameInput.value.trim() || 'iPhone · iOS 密码'
  registeringPasskey.value = true
  try {
    const begin = await api.auth.beginPasskeyRegistration(chosenName)
    const credential = await createPasskeyCredential(begin.publicKey)
    const created = await api.auth.finishPasskeyRegistration({
      challengeId: begin.challengeId,
      name: chosenName,
      credential,
    })
    await Promise.all([loadPasskeys(), authStore.refreshProfile()])
    toast({
      title: '通行密钥绑定成功',
      description: `已添加「${created.name}」，下次可直接使用 Face ID / Touch ID 或手机扫码免密登录`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '绑定通行密钥未完成',
      description: formatWebAuthnError(err),
      variant: 'destructive',
    })
  } finally {
    registeringPasskey.value = false
  }
}

function openRenameDialog(pk: PasskeyInfo) {
  renameTarget.value = pk
  renameInput.value = pk.name
  renameDialogOpen.value = true
}

async function confirmRenamePasskey() {
  if (!renameTarget.value) return
  const nextName = renameInput.value.trim()
  if (!nextName) {
    toast({ title: '请输入通行密钥备注名称', variant: 'destructive' })
    return
  }

  renamingPasskey.value = true
  try {
    const updated = await api.auth.renamePasskey(renameTarget.value.id, nextName)
    passkeys.value = passkeys.value.map((item) => (item.id === updated.id ? updated : item))
    renameDialogOpen.value = false
    toast({
      title: '通行密钥已重命名',
      description: `已更新为「${updated.name}」`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '重命名失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    renamingPasskey.value = false
  }
}

function promptRevokePasskey(pk: PasskeyInfo) {
  revokeTarget.value = pk
  revokeDialogOpen.value = true
}

async function confirmRevokePasskey() {
  if (!revokeTarget.value) return
  const target = revokeTarget.value
  revokingPasskey.value = true
  try {
    await api.auth.deletePasskey(target.id)
    passkeys.value = passkeys.value.filter((item) => item.id !== target.id)
    revokeDialogOpen.value = false
    revokeTarget.value = null
    await authStore.refreshProfile()
    toast({
      title: '通行密钥已吊销',
      description: `「${target.name}」已从您的云端信任列表中移除`,
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '吊销通行密钥失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    revokingPasskey.value = false
  }
}

// 2FA TOTP Wizard Handlers
async function startTotpWizard() {
  totpBusy.value = true
  totpRecoveryCodes.value = []
  totpPassword.value = ''
  totpCodeInput.value = ''
  try {
    totpSetupData.value = await api.auth.totpSetup()
  } catch (err) {
    toast({
      title: '初始化两步验证向导失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    totpBusy.value = false
  }
}

function cancelTotpWizard() {
  totpSetupData.value = null
  totpPassword.value = ''
  totpCodeInput.value = ''
}

async function confirmEnableTotp() {
  const cleanCode = totpCodeInput.value.replace(/\D/g, '').trim()
  if (!totpPassword.value) {
    toast({ title: '请输入当前账号登录密码以确认开启 2FA', variant: 'destructive' })
    return
  }
  if (cleanCode.length !== 6) {
    toast({ title: '请输入验证器生成的 6 位动态验证码', variant: 'destructive' })
    return
  }

  totpBusy.value = true
  try {
    const res = await api.auth.totpEnable({
      password: totpPassword.value,
      code: cleanCode,
    })
    totpRecoveryCodes.value = res.recoveryCodes ?? []
    totpSetupData.value = null
    totpPassword.value = ''
    totpCodeInput.value = ''
    await authStore.refreshProfile()
    toast({
      title: '两步验证（2FA）已成功开启',
      description: '请立即复制或下载 8 组一次性应急恢复码妥善保存',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '开启两步验证失败',
      description: err instanceof Error ? err.message : '请核对密码与 6 位动态码',
      variant: 'destructive',
    })
  } finally {
    totpBusy.value = false
  }
}

async function confirmDisableTotp() {
  const code = disableUseRecovery.value
    ? disableRecoveryCode.value.trim()
    : disablePinCode.value.trim()

  if (!disablePassword.value || !code) {
    toast({
      title: '请填写当前密码与验证码（或恢复码）',
      variant: 'destructive',
    })
    return
  }

  totpBusy.value = true
  try {
    await api.auth.totpDisable({
      password: disablePassword.value,
      code,
    })
    disableFormOpen.value = false
    disablePassword.value = ''
    disablePinCode.value = ''
    disableRecoveryCode.value = ''
    totpRecoveryCodes.value = []
    await authStore.refreshProfile()
    toast({
      title: '两步验证（2FA）已关闭',
      description: '账号已恢复为密码或通行密钥登录模式',
      variant: 'default',
    })
  } catch (err) {
    toast({
      title: '关闭两步验证失败',
      description: err instanceof Error ? err.message : '密码或动态口令验证未通过',
      variant: 'destructive',
    })
  } finally {
    totpBusy.value = false
  }
}

function buildRecoveryCodesDocument(): string {
  const username = authStore.user?.username ?? 'user'
  const now = formatDateTimeExact(new Date())
  const lines = [
    '============================================================',
    'SSH Mon · 两步验证 (2FA TOTP) 一次性应急恢复码备份单',
    '============================================================',
    `所属账号: @${username}`,
    `生成时间: ${now}`,
    '',
    '重要提示:',
    '1. 当您丢失手机或无法打开系统「密码」/ 验证器时，可使用下列任意一组恢复码登录或关闭 2FA。',
    '2. 每组恢复码仅可使用一次，核验成功后立即作废。',
    '3. 请将本文件保存在加密密码库或离线安全位置。',
    '',
    ...totpRecoveryCodes.value.map((code, idx) => `  ${idx + 1}. ${code}`),
    '============================================================',
    '',
  ]
  return lines.join('\n')
}

async function copyText(
  text: string,
  key: 'secret' | 'uri' | 'recovery',
  label: string,
) {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text)
    } else {
      const textarea = document.createElement('textarea')
      textarea.value = text
      textarea.style.position = 'fixed'
      textarea.style.opacity = '0'
      document.body.appendChild(textarea)
      textarea.select()
      document.execCommand('copy')
      document.body.removeChild(textarea)
    }
    copiedKey.value = key
    if (copiedTimer) window.clearTimeout(copiedTimer)
    copiedTimer = window.setTimeout(() => {
      if (copiedKey.value === key) copiedKey.value = null
    }, 2200)
    toast({
      title: `已复制${label}`,
      variant: 'success',
    })
  } catch {
    toast({
      title: '复制失败',
      description: '浏览器限制访问剪贴板，请手动选中复制',
      variant: 'destructive',
    })
  }
}

function downloadRecoveryCodesTxt() {
  if (totpRecoveryCodes.value.length === 0) return
  const content = buildRecoveryCodesDocument()
  const blob = new Blob([content], { type: 'text/plain;charset=utf-8' })
  const url = URL.createObjectURL(blob)
  const username = (authStore.user?.username ?? 'account').replace(/[^a-zA-Z0-9_-]/g, '_')
  const link = document.createElement('a')
  link.href = url
  link.download = `sshmon-2fa-recovery-${username}.txt`
  document.body.appendChild(link)
  link.click()
  document.body.removeChild(link)
  URL.revokeObjectURL(url)
  toast({
    title: '已下载 .txt 应急恢复码备份单',
    description: '请妥善保管至离线安全存储介质',
    variant: 'success',
  })
}

// Password Change Handler
async function handlePasswordSubmit() {
  passwordError.value = ''
  if (!currentPassword.value || !newPassword.value) {
    passwordError.value = '请填写当前密码与新密码'
    return
  }
  if (newPassword.value.length < 8) {
    passwordError.value = '安全策略要求新密码长度至少为 8 位字符'
    return
  }
  if (newPassword.value !== confirmPassword.value) {
    passwordError.value = '两次输入的新密码不一致'
    return
  }

  changingPassword.value = true
  try {
    await authStore.changePassword({
      currentPassword: currentPassword.value,
      newPassword: newPassword.value,
    })
    currentPassword.value = ''
    newPassword.value = ''
    confirmPassword.value = ''
    showPasswords.value = false
    toast({
      title: '登录密码已安全更新',
      description: '其他在线会话令牌已同步吊销，当前浏览器已平滑切换为新凭证',
      variant: 'success',
    })
  } catch (err) {
    passwordError.value = err instanceof Error ? err.message : '修改密码失败'
  } finally {
    changingPassword.value = false
  }
}

// Quarantine Toggle Handler
async function handleToggleNodeApproval(nextVal: boolean) {
  approvalBusy.value = true
  try {
    await api.auth.updateSecurity({ requireNodeApproval: nextVal })
    await authStore.refreshProfile()
    toast({
      title: nextVal ? '已开启新设备入网审批隔离' : '已关闭新设备入网审批隔离',
      description: nextVal
        ? '后续新注册登录的陌生设备将进入隔离区，需在「我的节点」中手动批准后方可互通'
        : '新登录设备将自动加入同账号组网',
      variant: 'success',
    })
  } catch (err) {
    toast({
      title: '更新设备准入策略失败',
      description: err instanceof Error ? err.message : '请稍后重试',
      variant: 'destructive',
    })
  } finally {
    approvalBusy.value = false
  }
}

// Formatting Helpers
function formatTransportLabel(transport: string): string {
  switch (transport.toLowerCase()) {
    case 'internal':
      return '本机生物识别'
    case 'hybrid':
    case 'cable':
      return '手机扫码跨端'
    case 'usb':
      return 'USB 密钥'
    case 'nfc':
      return 'NFC 感应'
    case 'ble':
      return '蓝牙安全通道'
    default:
      return transport
  }
}

function shortenCredentialId(credId: string): string {
  if (!credId) return '—'
  if (credId.length <= 18) return credId
  return `${credId.slice(0, 10)}…${credId.slice(-6)}`
}

function formatDateTimeExact(isoOrDate?: string | Date | null): string {
  if (!isoOrDate) return '—'
  const d = typeof isoOrDate === 'string' ? new Date(isoOrDate) : isoOrDate
  if (Number.isNaN(d.getTime()) || d.getFullYear() <= 1971) return '—'
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`
}

function formatRelativeTime(iso?: string | null): string {
  if (!iso) return '尚未使用'
  const d = new Date(iso)
  if (Number.isNaN(d.getTime()) || d.getFullYear() <= 1971) return '尚未使用'
  const diffSec = Math.max(0, Math.floor((Date.now() - d.getTime()) / 1000))
  if (diffSec < 15) return '刚刚使用'
  if (diffSec < 60) return `${diffSec} 秒前`
  if (diffSec < 3600) return `${Math.floor(diffSec / 60)} 分钟前`
  if (diffSec < 86400) return `${Math.floor(diffSec / 3600)} 小时前`
  return `${Math.floor(diffSec / 86400)} 天前`
}

onMounted(() => {
  secureContext.value = isSecureWebAuthnContext()
  passkeySupported.value = isPasskeySupported()
  void refreshAll(false)
})
</script>

<template>
  <TooltipProvider :delay-duration="200">
    <div class="flex flex-col gap-6">
      <!-- Page Header -->
      <header class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div class="min-w-0 space-y-1">
          <div class="flex flex-wrap items-center gap-2.5">
            <h1 class="text-2xl font-semibold tracking-tight text-foreground">
              安全与通行密钥中心
            </h1>
            <Badge
              v-if="strongAuthEnabled"
              variant="outline"
              class="gap-1.5 border-emerald-500/30 bg-emerald-500/10 text-emerald-700 dark:text-emerald-300"
            >
              <ShieldCheck class="size-3.5" />
              <span>零信任强认证保护中</span>
            </Badge>
            <Badge
              v-else
              variant="outline"
              class="gap-1.5 border-amber-500/30 bg-amber-500/10 text-amber-700 dark:text-amber-300"
            >
              <ShieldAlert class="size-3.5" />
              <span>仅密码验证 · 建议开启通行密钥</span>
            </Badge>
          </div>
          <p class="text-sm text-muted-foreground">
            集中管理 iOS「密码」App / iCloud 通行密钥、RFC 6238 二维码两步验证、登录密码轮换与新设备入网隔离。
          </p>
        </div>

        <div class="flex shrink-0 items-center gap-2">
          <Button
            variant="outline"
            size="sm"
            :disabled="refreshing"
            @click="refreshAll(true)"
          >
            <RefreshCw :class="['size-3.5', refreshing && 'animate-spin']" />
            <span>刷新安全状态</span>
          </Button>
        </div>
      </header>

      <!-- Security Posture Summary Strip -->
      <section class="grid grid-cols-1 gap-4 md:grid-cols-3">
        <div
          class="flex items-center justify-between gap-3 rounded-xl border bg-card px-4 py-3.5 shadow-xs"
        >
          <div class="space-y-0.5">
            <div class="text-xs text-muted-foreground">FIDO2 通行密钥 (Passkey)</div>
            <div class="flex items-baseline gap-2">
              <span class="font-mono text-xl font-semibold tabular-nums">
                {{ passkeys.length }}
              </span>
              <span class="text-xs text-muted-foreground">把已绑定密钥</span>
            </div>
          </div>
          <div
            :class="[
              'flex size-9 items-center justify-center rounded-lg border',
              passkeys.length > 0
                ? 'border-emerald-500/25 bg-emerald-500/10 text-emerald-600 dark:text-emerald-400'
                : 'border-border bg-muted text-muted-foreground',
            ]"
          >
            <Fingerprint class="size-4" />
          </div>
        </div>

        <div
          class="flex items-center justify-between gap-3 rounded-xl border bg-card px-4 py-3.5 shadow-xs"
        >
          <div class="space-y-0.5">
            <div class="text-xs text-muted-foreground">动态口令两步验证 (TOTP 2FA)</div>
            <div class="flex items-center gap-2">
              <span class="text-base font-semibold">
                {{ authStore.user?.totpEnabled ? '已启用保护' : '暂未启用' }}
              </span>
              <Badge
                :variant="authStore.user?.totpEnabled ? 'secondary' : 'outline'"
                class="font-mono text-[11px]"
              >
                {{ authStore.user?.totpEnabled ? '6 位动态码' : '可扫码激活' }}
              </Badge>
            </div>
          </div>
          <div
            :class="[
              'flex size-9 items-center justify-center rounded-lg border',
              authStore.user?.totpEnabled
                ? 'border-emerald-500/25 bg-emerald-500/10 text-emerald-600 dark:text-emerald-400'
                : 'border-border bg-muted text-muted-foreground',
            ]"
          >
            <QrCode class="size-4" />
          </div>
        </div>

        <div
          class="flex items-center justify-between gap-3 rounded-xl border bg-card px-4 py-3.5 shadow-xs"
        >
          <div class="space-y-0.5">
            <div class="text-xs text-muted-foreground">陌生设备准入隔离 (Quarantine)</div>
            <div class="flex items-center gap-2">
              <span class="text-base font-semibold">
                {{ authStore.user?.requireNodeApproval ? '隔离待批模式' : '自动加入组网' }}
              </span>
            </div>
          </div>
          <div
            :class="[
              'flex size-9 items-center justify-center rounded-lg border',
              authStore.user?.requireNodeApproval
                ? 'border-emerald-500/25 bg-emerald-500/10 text-emerald-600 dark:text-emerald-400'
                : 'border-border bg-muted text-muted-foreground',
            ]"
          >
            <ShieldCheck class="size-4" />
          </div>
        </div>
      </section>

      <!-- Card 1: Passkey (WebAuthn) Management Center -->
      <Card>
        <CardHeader>
          <CardTitle class="flex items-center gap-2 text-base">
            <Fingerprint class="size-4 text-emerald-500" />
            <span>通行密钥（Passkey）无密码认证</span>
          </CardTitle>
          <CardDescription>
            基于硬件安全隔区与域名绑定的抗钓鱼公钥凭证，支持 Face ID / Touch ID 一键免密登录或 iPhone 相机扫码跨端登录。
          </CardDescription>
          <CardAction>
            <Badge
              variant="outline"
              :class="[
                'font-mono',
                secureContext
                  ? 'border-emerald-500/30 text-emerald-700 dark:text-emerald-300'
                  : 'border-amber-500/30 text-amber-700 dark:text-amber-300',
              ]"
            >
              {{ secureContext ? 'WebAuthn 就绪' : '需 HTTPS / localhost' }}
            </Badge>
          </CardAction>
        </CardHeader>

        <CardContent class="space-y-5">
          <!-- Non-HTTPS Warning -->
          <Alert v-if="!secureContext" variant="destructive">
            <AlertCircle />
            <AlertTitle>当前访问环境未启用 HTTPS 加密域</AlertTitle>
            <AlertDescription>
              浏览器安全规范要求 WebAuthn 通行密钥必须在 <span class="font-mono">https://</span> 域名或本地
              <span class="font-mono">http://localhost</span> 下调用。请通过 HTTPS 反向代理访问后再创建或使用通行密钥。
            </AlertDescription>
          </Alert>

          <!-- Add Passkey Action Box + Preset Device Chips -->
          <div class="space-y-3.5 rounded-xl border bg-muted/25 p-4">
            <div class="flex flex-col gap-3 lg:flex-row lg:items-end lg:justify-between">
              <div class="flex-1 space-y-2">
                <Label for="passkey-device-name" class="text-xs font-medium text-foreground">
                  新通行密钥标识名称（可点选下方快捷预设或自定义）
                </Label>
                <div class="flex flex-wrap gap-1.5">
                  <button
                    v-for="preset in PRESET_PASSKEY_NAMES"
                    :key="preset"
                    type="button"
                    :class="[
                      'rounded-full border px-2.5 py-1 text-xs transition-colors',
                      passkeyNameInput === preset
                        ? 'border-emerald-500/50 bg-emerald-500/10 font-medium text-emerald-700 dark:text-emerald-300'
                        : 'border-border bg-background text-muted-foreground hover:text-foreground',
                    ]"
                    @click="passkeyNameInput = preset"
                  >
                    {{ preset }}
                  </button>
                </div>
                <Input
                  id="passkey-device-name"
                  v-model="passkeyNameInput"
                  maxlength="64"
                  placeholder="例如：iPhone 16 Pro · iOS 密码"
                  class="max-w-md bg-background"
                />
              </div>

              <Button
                type="button"
                class="shrink-0 gap-1.5"
                :disabled="registeringPasskey || !secureContext"
                @click="handleRegisterPasskey"
              >
                <Plus class="size-4" />
                <span>{{ registeringPasskey ? '请在系统弹窗中确认...' : '添加通行密钥' }}</span>
              </Button>
            </div>

            <!-- Clear iOS Passwords / Cross-Device QR Instructions -->
            <div class="grid gap-3 pt-1 md:grid-cols-2">
              <div class="flex items-start gap-2.5 rounded-lg border bg-background/80 p-3 text-xs">
                <Smartphone class="mt-0.5 size-4 shrink-0 text-emerald-500" />
                <div class="space-y-0.5">
                  <div class="font-medium text-foreground">
                    iPhone / Mac 原生存入 Apple「密码」App
                  </div>
                  <p class="leading-relaxed text-muted-foreground">
                    在 Apple 设备上点击「添加通行密钥」，通过 Face ID 或 Touch ID 确认后，密钥将自动存入系统「密码」App（iCloud 钥匙串）并在您的 Apple 设备间加密同步。
                  </p>
                </div>
              </div>

              <div class="flex items-start gap-2.5 rounded-lg border bg-background/80 p-3 text-xs">
                <Laptop class="mt-0.5 size-4 shrink-0 text-blue-500" />
                <div class="space-y-0.5">
                  <div class="font-medium text-foreground">
                    在 Windows / 非本人电脑上用手机扫码绑定
                  </div>
                  <p class="leading-relaxed text-muted-foreground">
                    点击「添加通行密钥」后在系统弹窗中选择「使用其他设备 / iPhone 或 iPad」，打开手机系统相机扫描屏幕二维码，即可把通行密钥保存在手机「密码」App 中。
                  </p>
                </div>
              </div>
            </div>
          </div>

          <!-- Load Error -->
          <Alert v-if="passkeyLoadError" variant="destructive">
            <AlertCircle />
            <AlertTitle>无法加载已绑定通行密钥</AlertTitle>
            <AlertDescription class="flex flex-wrap items-center justify-between gap-2">
              <span>{{ passkeyLoadError }}</span>
              <Button variant="outline" size="xs" @click="loadPasskeys">重试</Button>
            </AlertDescription>
          </Alert>

          <!-- Loading Skeleton -->
          <div v-else-if="loadingPasskeys" class="space-y-2.5">
            <Skeleton v-for="idx in 2" :key="idx" class="h-14 w-full" />
          </div>

          <!-- Empty State -->
          <div
            v-else-if="passkeys.length === 0"
            class="flex flex-col items-center justify-center rounded-xl border border-dashed px-6 py-10 text-center"
          >
            <Fingerprint class="mb-2.5 size-8 text-muted-foreground/70" />
            <p class="text-sm font-medium text-foreground">暂未绑定任何通行密钥</p>
            <p class="mt-1 max-w-md text-xs leading-relaxed text-muted-foreground">
              绑定首把通行密钥后，登录页可直接一键唤起 Face ID / Touch ID 或手机扫码登录，彻底告别密码记忆与钓鱼风险。
            </p>
          </div>

          <!-- Bound Passkeys Table -->
          <ScrollArea
            v-else
            class="w-full rounded-xl border [&_[data-slot=table-container]]:overflow-visible"
          >
            <Table class="min-w-[680px]">
              <TableHeader>
                <TableRow class="hover:bg-transparent">
                  <TableHead class="pl-4">密钥名称与同步属性</TableHead>
                  <TableHead>传输通道与凭证指纹</TableHead>
                  <TableHead>最近使用记录</TableHead>
                  <TableHead class="pr-4 text-right">管理操作</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                <TableRow v-for="pk in passkeys" :key="pk.id">
                  <TableCell class="py-3.5 pl-4">
                    <div class="flex flex-wrap items-center gap-2">
                      <span class="font-medium text-foreground">{{ pk.name }}</span>
                      <Badge
                        v-if="pk.backupState"
                        variant="outline"
                        class="gap-1 border-emerald-500/30 bg-emerald-500/10 text-[11px] text-emerald-700 dark:text-emerald-300"
                      >
                        <Cloud class="size-3" />
                        <span>iCloud 同步</span>
                      </Badge>
                      <Badge
                        v-else-if="pk.backupEligible"
                        variant="outline"
                        class="text-[11px] text-muted-foreground"
                      >
                        支持云备份
                      </Badge>
                      <Badge v-else variant="secondary" class="text-[11px]">
                        单设备硬件绑定
                      </Badge>
                    </div>
                    <div class="mt-0.5 text-xs text-muted-foreground tabular-nums">
                      创建于 {{ formatDateTimeExact(pk.createdAt) }}
                    </div>
                  </TableCell>

                  <TableCell class="py-3.5">
                    <div class="flex flex-wrap items-center gap-1.5">
                      <Badge
                        v-for="tr in pk.transports ?? []"
                        :key="tr"
                        variant="secondary"
                        class="px-1.5 py-0 text-[11px] font-normal"
                      >
                        {{ formatTransportLabel(tr) }}
                      </Badge>
                      <span
                        v-if="!pk.transports || pk.transports.length === 0"
                        class="text-xs text-muted-foreground"
                      >
                        平台验证器
                      </span>
                    </div>
                    <Tooltip>
                      <TooltipTrigger as-child>
                        <div
                          class="mt-1 w-fit cursor-default font-mono text-[11px] text-muted-foreground tabular-nums"
                        >
                          ID: {{ shortenCredentialId(pk.credentialId) }}
                        </div>
                      </TooltipTrigger>
                      <TooltipContent class="max-w-xs break-all font-mono text-xs">
                        {{ pk.credentialId }}
                      </TooltipContent>
                    </Tooltip>
                  </TableCell>

                  <TableCell class="py-3.5 tabular-nums">
                    <div class="text-xs font-medium text-foreground">
                      {{ formatRelativeTime(pk.lastUsedAt) }}
                    </div>
                    <div class="mt-0.5 flex flex-wrap items-center gap-1.5 text-xs text-muted-foreground">
                      <span v-if="pk.lastUsedAt" class="font-mono">
                        {{ formatDateTimeExact(pk.lastUsedAt) }}
                      </span>
                      <Badge
                        v-if="pk.lastUsedIP"
                        variant="outline"
                        class="px-1.5 py-0 font-mono text-[10px]"
                      >
                        {{ pk.lastUsedIP }}
                      </Badge>
                    </div>
                  </TableCell>

                  <TableCell class="py-3.5 pr-4 text-right">
                    <div class="inline-flex items-center gap-1.5">
                      <Button
                        type="button"
                        variant="outline"
                        size="xs"
                        @click="openRenameDialog(pk)"
                      >
                        <Pencil class="size-3" />
                        <span>重命名</span>
                      </Button>
                      <Button
                        type="button"
                        variant="outline"
                        size="xs"
                        class="text-destructive hover:bg-destructive/10 hover:text-destructive"
                        @click="promptRevokePasskey(pk)"
                      >
                        <Trash2 class="size-3" />
                        <span>吊销</span>
                      </Button>
                    </div>
                  </TableCell>
                </TableRow>
              </TableBody>
            </Table>
            <ScrollBar orientation="horizontal" />
          </ScrollArea>
        </CardContent>
      </Card>

      <!-- Card 2: Two-Factor Authentication (2FA TOTP QR Wizard) -->
      <Card>
        <CardHeader>
          <CardTitle class="flex items-center gap-2 text-base">
            <QrCode class="size-4 text-emerald-500" />
            <span>两步验证（2FA TOTP 二维码向导）</span>
          </CardTitle>
          <CardDescription>
            密码登录时的二次动态口令校验，兼容 Apple「密码」App、1Password、Google Authenticator 等全部 RFC 6238 验证器。
          </CardDescription>
          <CardAction>
            <Badge
              :variant="authStore.user?.totpEnabled ? 'default' : 'outline'"
              class="font-mono"
            >
              {{ authStore.user?.totpEnabled ? '2FA 已开启' : '2FA 未开启' }}
            </Badge>
          </CardAction>
        </CardHeader>

        <CardContent class="space-y-5">
          <!-- Step Indicator Bar (Visible during setup or recovery backup) -->
          <div
            v-if="totpSetupData || totpRecoveryCodes.length > 0"
            class="grid grid-cols-1 gap-2 rounded-xl border bg-muted/30 p-3 sm:grid-cols-3"
          >
            <div
              v-for="item in [
                { step: 1, title: '1. 扫码或导入密钥', desc: '使用手机相机或系统密码 App' },
                { step: 2, title: '2. 核验 6 位动态码', desc: '输入验证码与当前登录密码' },
                { step: 3, title: '3. 备份 8 组恢复码', desc: '复制或下载离线应急备份单' },
              ]"
              :key="item.step"
              :class="[
                'rounded-lg border px-3 py-2 transition-colors',
                activeWizardStep === item.step
                  ? 'border-emerald-500/40 bg-background shadow-xs'
                  : activeWizardStep > item.step
                    ? 'border-emerald-500/20 bg-emerald-500/[0.05]'
                    : 'border-transparent opacity-70',
              ]"
            >
              <div class="flex items-center gap-1.5 text-xs font-semibold text-foreground">
                <Check
                  v-if="activeWizardStep > item.step"
                  class="size-3.5 text-emerald-500"
                />
                <span>{{ item.title }}</span>
              </div>
              <div class="mt-0.5 text-[11px] text-muted-foreground">{{ item.desc }}</div>
            </div>
          </div>

          <!-- Step 3: Newly Issued 8 Recovery Codes Grid + Copy All + Download .txt -->
          <div
            v-if="totpRecoveryCodes.length > 0"
            class="space-y-4 rounded-xl border border-emerald-500/35 bg-emerald-500/[0.04] p-5"
          >
            <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
              <div class="space-y-1">
                <div class="flex items-center gap-2 text-sm font-semibold text-foreground">
                  <KeyRound class="size-4 text-emerald-500" />
                  <span>请立即备份以下 8 组一次性应急恢复码（仅本次展示明文）</span>
                </div>
                <p class="text-xs leading-relaxed text-muted-foreground">
                  当手机遗失或无法读取验证器动态码时，每组恢复码可代替动态验证码登录一次或关闭两步验证。
                </p>
              </div>

              <div class="flex shrink-0 flex-wrap items-center gap-2">
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  @click="
                    copyText(totpRecoveryCodes.join('\n'), 'recovery', '全部 8 组应急恢复码')
                  "
                >
                  <Check v-if="copiedKey === 'recovery'" class="size-3.5 text-emerald-500" />
                  <Copy v-else class="size-3.5" />
                  <span>一键复制全部</span>
                </Button>
                <Button type="button" size="sm" @click="downloadRecoveryCodesTxt">
                  <Download class="size-3.5" />
                  <span>下载 .txt 备份单</span>
                </Button>
              </div>
            </div>

            <div class="grid grid-cols-2 gap-2.5 sm:grid-cols-4">
              <div
                v-for="(code, idx) in totpRecoveryCodes"
                :key="code"
                class="flex items-center justify-between rounded-lg border bg-background px-3 py-2 font-mono text-xs shadow-xs tabular-nums"
              >
                <span class="text-muted-foreground">{{ idx + 1 }}.</span>
                <span class="font-semibold tracking-wider text-foreground">{{ code }}</span>
              </div>
            </div>

            <div class="flex justify-end">
              <Button
                type="button"
                variant="ghost"
                size="sm"
                class="text-xs"
                @click="totpRecoveryCodes = []"
              >
                我已安全保存恢复码，收起面板
              </Button>
            </div>
          </div>

          <!-- Active Setup Wizard (Step 1 & 2) -->
          <div
            v-if="totpSetupData && !authStore.user?.totpEnabled"
            class="grid grid-cols-1 gap-6 rounded-xl border p-5 lg:grid-cols-12"
          >
            <!-- Left: Scannable SVG QR Card + Apple Passwords Deep Link -->
            <div
              class="flex flex-col items-center justify-center gap-3 rounded-xl border bg-muted/20 p-4 lg:col-span-5"
            >
              <QrCodeCard
                :value="totpSetupData.otpauthUrl"
                :size="184"
                :title="totpSetupData.issuer || 'SSH Mon'"
                :subtitle="`@${totpSetupData.account}`"
                badge-text="iOS 密码 / 验证器扫码"
              />

              <a
                :href="totpSetupData.otpauthUrl"
                :class="
                  buttonVariants({
                    variant: 'outline',
                    size: 'sm',
                    class: 'w-full max-w-[236px] gap-1.5 bg-background text-xs',
                  })
                "
              >
                <ExternalLink class="size-3.5 text-emerald-600 dark:text-emerald-400" />
                <span>在系统「密码」App 中打开</span>
              </a>
              <p class="max-w-[240px] text-center text-[11px] leading-relaxed text-muted-foreground">
                iOS / macOS 用户可直接扫码或点击上方按钮一键添加；Android / Windows 用户可用任意身份验证器扫描。
              </p>
            </div>

            <!-- Right: Grouped Base32 Secret + OtpPinInput + Password Verification -->
            <form
              class="flex flex-col justify-between gap-5 lg:col-span-7"
              @submit.prevent="confirmEnableTotp"
            >
              <div class="space-y-4">
                <!-- Grouped Base32 Secret Readout -->
                <div class="space-y-1.5">
                  <div class="flex items-center justify-between gap-2">
                    <Label class="text-xs text-muted-foreground">
                      不便扫码？可手动复制分组 Base32 密钥
                    </Label>
                    <div class="flex items-center gap-1.5">
                      <Button
                        type="button"
                        variant="ghost"
                        size="xs"
                        @click="copyText(totpSetupData.secret, 'secret', 'Base32 密钥')"
                      >
                        <Check v-if="copiedKey === 'secret'" class="size-3 text-emerald-500" />
                        <Copy v-else class="size-3" />
                        <span>复制密钥</span>
                      </Button>
                      <Button
                        type="button"
                        variant="ghost"
                        size="xs"
                        @click="copyText(totpSetupData.otpauthUrl, 'uri', 'otpauth 绑定链接')"
                      >
                        <Check v-if="copiedKey === 'uri'" class="size-3 text-emerald-500" />
                        <Copy v-else class="size-3" />
                        <span>复制 URI</span>
                      </Button>
                    </div>
                  </div>
                  <div
                    class="rounded-lg border bg-muted/40 px-3 py-2 font-mono text-xs font-medium tracking-wider break-all text-foreground select-all"
                  >
                    {{ groupedSecret }}
                  </div>
                </div>

                <Separator />

                <!-- 6-Box OTP Pin Input -->
                <div class="space-y-2">
                  <Label class="text-xs font-medium text-foreground">
                    输入验证器显示的 6 位动态验证码
                  </Label>
                  <div class="flex justify-start">
                    <OtpPinInput v-model="totpCodeInput" :disabled="totpBusy" />
                  </div>
                </div>

                <!-- Password Confirmation -->
                <div class="space-y-2">
                  <Label for="totp-enable-password" class="text-xs font-medium text-foreground">
                    验证当前账号登录密码
                  </Label>
                  <Input
                    id="totp-enable-password"
                    v-model="totpPassword"
                    type="password"
                    autocomplete="current-password"
                    placeholder="输入当前登录密码以确认开启"
                    class="max-w-sm"
                  />
                </div>
              </div>

              <div class="flex flex-wrap items-center justify-end gap-2 pt-1">
                <Button
                  type="button"
                  variant="outline"
                  size="sm"
                  :disabled="totpBusy"
                  @click="cancelTotpWizard"
                >
                  取消向导
                </Button>
                <Button type="submit" size="sm" :disabled="totpBusy">
                  {{ totpBusy ? '正在校验并激活...' : '验证动态码并启用 2FA' }}
                </Button>
              </div>
            </form>
          </div>

          <!-- Idle Not-Enabled State -->
          <div
            v-else-if="!authStore.user?.totpEnabled"
            class="flex flex-col items-start justify-between gap-4 rounded-xl border bg-muted/20 p-4 sm:flex-row sm:items-center"
          >
            <div class="space-y-1">
              <div class="text-sm font-medium text-foreground">
                为密码登录增加 30 秒轮换动态验证码防线
              </div>
              <p class="text-xs leading-relaxed text-muted-foreground">
                开启后，使用账号密码登录时必须额外提供 6 位动态验证码（使用通行密钥硬件登录时已具备双因子属性，无需重复输入动态码）。
              </p>
            </div>
            <Button
              type="button"
              size="sm"
              class="shrink-0 gap-1.5"
              :disabled="totpBusy"
              @click="startTotpWizard"
            >
              <QrCode class="size-3.5" />
              <span>{{ totpBusy ? '正在生成密钥...' : '开始配置 2FA 二维码' }}</span>
            </Button>
          </div>

          <!-- Enabled State + Clean Disable Flow -->
          <div v-else class="space-y-4 rounded-xl border p-4">
            <div class="flex flex-col justify-between gap-3 sm:flex-row sm:items-center">
              <div class="flex items-start gap-3">
                <div
                  class="mt-0.5 flex size-8 shrink-0 items-center justify-center rounded-lg border border-emerald-500/25 bg-emerald-500/10 text-emerald-600 dark:text-emerald-400"
                >
                  <ShieldCheck class="size-4" />
                </div>
                <div class="space-y-0.5">
                  <div class="text-sm font-medium text-foreground">
                    两步验证当前正在保护账号 @{{ authStore.user?.username }}
                  </div>
                  <p class="text-xs text-muted-foreground">
                    如需更换验证器或停用动态口令保护，可在核验当前密码与验证码（或应急恢复码）后关闭。
                  </p>
                </div>
              </div>

              <Button
                type="button"
                :variant="disableFormOpen ? 'ghost' : 'outline'"
                size="sm"
                class="shrink-0"
                @click="disableFormOpen = !disableFormOpen"
              >
                {{ disableFormOpen ? '收起关闭面板' : '关闭两步验证' }}
              </Button>
            </div>

            <form
              v-if="disableFormOpen"
              class="space-y-4 border-t pt-4"
              @submit.prevent="confirmDisableTotp"
            >
              <div class="grid gap-4 md:grid-cols-2">
                <div class="space-y-2">
                  <Label for="totp-disable-password" class="text-xs">当前登录密码</Label>
                  <Input
                    id="totp-disable-password"
                    v-model="disablePassword"
                    type="password"
                    autocomplete="current-password"
                    placeholder="输入当前登录密码"
                  />
                </div>

                <div class="space-y-2">
                  <div class="flex items-center justify-between">
                    <Label class="text-xs">
                      {{ disableUseRecovery ? '8 位应急恢复码' : '6 位动态验证码' }}
                    </Label>
                    <button
                      type="button"
                      class="text-xs font-medium text-emerald-600 hover:underline dark:text-emerald-400"
                      @click="disableUseRecovery = !disableUseRecovery"
                    >
                      {{ disableUseRecovery ? '改用 6 位动态码' : '改用恢复码核验' }}
                    </button>
                  </div>

                  <OtpPinInput
                    v-if="!disableUseRecovery"
                    v-model="disablePinCode"
                    :disabled="totpBusy"
                  />
                  <Input
                    v-else
                    v-model="disableRecoveryCode"
                    placeholder="例如 XXXX-XXXX"
                    class="font-mono tracking-wider uppercase"
                  />
                </div>
              </div>

              <div class="flex justify-end gap-2">
                <Button
                  type="button"
                  variant="ghost"
                  size="sm"
                  @click="disableFormOpen = false"
                >
                  取消
                </Button>
                <Button
                  type="submit"
                  variant="destructive"
                  size="sm"
                  :disabled="totpBusy"
                >
                  {{ totpBusy ? '正在校验并关闭...' : '确认关闭两步验证' }}
                </Button>
              </div>
            </form>
          </div>
        </CardContent>
      </Card>

      <!-- Card 3 & 4: Password Rotation + New Device Approval Quarantine -->
      <section class="grid grid-cols-1 gap-5 lg:grid-cols-12">
        <!-- Span 6: Login Password Rotation Card -->
        <Card class="lg:col-span-6">
          <CardHeader>
            <CardTitle class="flex items-center gap-2 text-base">
              <KeyRound class="size-4 text-muted-foreground" />
              <span>登录密码修改与会话轮换</span>
            </CardTitle>
            <CardDescription>
              修改密码后将自动作废其他终端的历史登录刷新令牌，当前浏览器无缝续期。
            </CardDescription>
          </CardHeader>

          <CardContent>
            <form class="space-y-4" @submit.prevent="handlePasswordSubmit">
              <Alert
                v-if="passwordError"
                variant="destructive"
                class="border-destructive/30 bg-destructive/5 py-2.5"
              >
                <AlertCircle />
                <AlertDescription>{{ passwordError }}</AlertDescription>
              </Alert>

              <div class="space-y-2">
                <div class="flex items-center justify-between">
                  <Label for="sec-cur-password">当前登录密码</Label>
                  <Button
                    type="button"
                    variant="ghost"
                    size="xs"
                    class="h-6 px-1.5 text-xs font-normal text-muted-foreground hover:text-foreground"
                    @click="showPasswords = !showPasswords"
                  >
                    <EyeOff v-if="showPasswords" class="size-3" />
                    <Eye v-else class="size-3" />
                    <span>{{ showPasswords ? '隐藏明文' : '显示明文' }}</span>
                  </Button>
                </div>
                <Input
                  id="sec-cur-password"
                  v-model="currentPassword"
                  :type="showPasswords ? 'text' : 'password'"
                  autocomplete="current-password"
                  placeholder="输入当前登录密码"
                />
              </div>

              <div class="grid gap-3 sm:grid-cols-2">
                <div class="space-y-2">
                  <Label for="sec-new-password">新密码（至少 8 位）</Label>
                  <Input
                    id="sec-new-password"
                    v-model="newPassword"
                    :type="showPasswords ? 'text' : 'password'"
                    autocomplete="new-password"
                    placeholder="设置高强度新密码"
                  />
                </div>

                <div class="space-y-2">
                  <Label for="sec-confirm-password">确认新密码</Label>
                  <Input
                    id="sec-confirm-password"
                    v-model="confirmPassword"
                    :type="showPasswords ? 'text' : 'password'"
                    autocomplete="new-password"
                    placeholder="再次输入新密码"
                  />
                </div>
              </div>

              <div class="flex justify-end pt-1">
                <Button type="submit" size="sm" :disabled="changingPassword">
                  {{ changingPassword ? '正在更新凭证...' : '保存新密码' }}
                </Button>
              </div>
            </form>
          </CardContent>
        </Card>

        <!-- Span 6: New Device Enrollment Quarantine Card -->
        <Card class="flex flex-col justify-between lg:col-span-6">
          <CardHeader>
            <CardTitle class="flex items-center gap-2 text-base">
              <ShieldCheck class="size-4 text-emerald-500" />
              <span>新设备入网审批隔离（Quarantine）</span>
            </CardTitle>
            <CardDescription>
              零信任组网准入控制：拦截未授权陌生客户端自动建立 P2P 打洞或密文中继。
            </CardDescription>
            <CardAction>
              <Switch
                :model-value="Boolean(authStore.user?.requireNodeApproval)"
                :disabled="approvalBusy"
                aria-label="开启新设备入网审批隔离"
                @update:model-value="handleToggleNodeApproval"
              />
            </CardAction>
          </CardHeader>

          <CardContent class="space-y-4">
            <div class="rounded-xl border bg-muted/25 p-4 text-xs leading-relaxed text-muted-foreground">
              <p class="font-medium text-foreground">
                当前策略：{{
                  authStore.user?.requireNodeApproval
                    ? '已开启陌生设备默认隔离审批'
                    : '同账号新设备自动信任放行'
                }}
              </p>
              <p class="mt-1.5">
                默认关闭隔离，同账号登录的新设备会自动放行接入组网；若您主动开启隔离，则首次使用本账号注册的新设备会进入「待审批隔离」状态，在您于 macOS/iOS 客户端或 Web 控制台点击批准前，信令服务器拒绝为其下发对端公网候选地址、中继授权与内网子网路由。
              </p>
            </div>
          </CardContent>

          <CardFooter class="flex items-center justify-between border-t pt-4 text-xs">
            <span class="text-muted-foreground">所有新设备入网与隔离拦截均写入安全审计流</span>
            <Button
              type="button"
              variant="outline"
              size="xs"
              class="gap-1"
              @click="router.push('/my-nodes')"
            >
              <span>前往我的节点审批</span>
              <ArrowRight class="size-3" />
            </Button>
          </CardFooter>
        </Card>
      </section>

      <!-- Rename Passkey Dialog -->
      <Dialog v-model:open="renameDialogOpen">
        <DialogContent class="sm:max-w-[420px]">
          <DialogHeader>
            <DialogTitle>重命名通行密钥</DialogTitle>
            <DialogDescription>
              设置清晰的设备或钥匙串备注，方便日后审计与区分不同终端的登录记录。
            </DialogDescription>
          </DialogHeader>

          <form class="space-y-4" @submit.prevent="confirmRenamePasskey">
            <div class="space-y-2">
              <Label for="rename-passkey-input">备注名称</Label>
              <Input
                id="rename-passkey-input"
                v-model="renameInput"
                maxlength="64"
                placeholder="例如：iPhone · iOS 密码"
              />
            </div>

            <DialogFooter>
              <Button
                type="button"
                variant="outline"
                size="sm"
                :disabled="renamingPasskey"
                @click="renameDialogOpen = false"
              >
                取消
              </Button>
              <Button type="submit" size="sm" :disabled="renamingPasskey">
                {{ renamingPasskey ? '保存中...' : '确认重命名' }}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <!-- Revoke Passkey Confirmation AlertDialog -->
      <AlertDialog v-model:open="revokeDialogOpen">
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>
              确认吊销通行密钥「{{ revokeTarget?.name }}」？
            </AlertDialogTitle>
            <AlertDialogDescription>
              吊销后，该公钥凭证将立即从服务端信任列表中永久移除，对应设备或密码管理器中的此条通行密钥将无法再登录您的账号。
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel :disabled="revokingPasskey">取消</AlertDialogCancel>
            <AlertDialogAction
              :disabled="revokingPasskey"
              :class="buttonVariants({ variant: 'destructive' })"
              @click="confirmRevokePasskey"
            >
              {{ revokingPasskey ? '正在吊销...' : '确认吊销' }}
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  </TooltipProvider>
</template>
