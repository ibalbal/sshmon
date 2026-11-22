<script setup lang="ts">
import { ref } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import { AlertCircle, Eye, EyeOff, Moon, Sun } from 'lucide-vue-next'
import { ApiError } from '@/lib/api'
import { useAuthStore } from '@/stores/auth'
import { useTheme } from '@/composables/useTheme'
import { useToast } from '@/composables/useToast'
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

const activeTab = ref<'login' | 'register'>('login')

const loginUsername = ref('')
const loginPassword = ref('')
const loginTotpCode = ref('')
const totpStepRequired = ref(false)
const showLoginPassword = ref(false)

const regUsername = ref('')
const regPassword = ref('')
const regConfirm = ref('')
const showRegPassword = ref(false)

const loading = ref(false)
const errorMsg = ref('')

function switchTab(tab: string | number) {
  activeTab.value = tab === 'register' ? 'register' : 'login'
  totpStepRequired.value = false
  loginTotpCode.value = ''
  errorMsg.value = ''
}

function navigateAfterAuth() {
  const redirect = typeof route.query.redirect === 'string' ? route.query.redirect : ''
  if (redirect && redirect.startsWith('/')) {
    router.replace(redirect)
  } else {
    router.replace('/my-nodes')
  }
}

async function handleLogin() {
  errorMsg.value = ''
  if (!loginUsername.value.trim() || !loginPassword.value) {
    errorMsg.value = '请输入用户名与登录密码'
    return
  }

  loading.value = true
  try {
    const res = await auth.login({
      username: loginUsername.value.trim(),
      password: loginPassword.value,
      ...(loginTotpCode.value.trim() ? { totpCode: loginTotpCode.value.trim() } : {}),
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
      totpStepRequired.value = true
    }
    errorMsg.value = err instanceof Error ? err.message : '登录失败，请检查账号或密码'
  } finally {
    loading.value = false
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
          ? '系统首个账号已自动授予平台管理员权限'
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
</script>

<template>
  <TooltipProvider :delay-duration="200">
    <div
      class="bg-sidebar text-foreground relative flex min-h-svh flex-col items-center justify-center px-4 py-10"
    >
      <!-- Top-Right Theme Toggle -->
      <div class="fixed top-4 right-4 z-20">
        <Tooltip>
          <TooltipTrigger as-child>
            <Button
              type="button"
              variant="outline"
              size="icon-sm"
              class="text-muted-foreground hover:text-foreground bg-background"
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

      <div class="w-full max-w-[400px] space-y-6">
        <!-- Brand Header -->
        <div class="flex items-center justify-center gap-2.5">
          <span
            class="inline-flex size-8 items-center justify-center rounded-lg bg-zinc-900 shadow-xs dark:border dark:border-zinc-800 dark:bg-zinc-900"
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
            v0.7
          </Badge>
        </div>

        <!-- Official shadcn Auth Card -->
        <Card class="gap-5 shadow-xs">
          <CardHeader class="space-y-1 text-center">
            <CardTitle class="text-xl font-semibold tracking-tight">
              {{ activeTab === 'login' ? '登录云端控制台' : '注册租户工作台账号' }}
            </CardTitle>
            <CardDescription>
              零信任异地组网、跨号共享票据与 7×24 实时监控中心
            </CardDescription>
          </CardHeader>

          <CardContent class="space-y-4">
            <Tabs :model-value="activeTab" @update:model-value="switchTab">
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

            <!-- Login Form -->
            <form v-if="activeTab === 'login'" class="space-y-4" @submit.prevent="handleLogin">
              <div class="space-y-2">
                <Label for="login-username">用户名</Label>
                <Input
                  id="login-username"
                  v-model="loginUsername"
                  autocomplete="username"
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
                    class="text-muted-foreground hover:text-foreground absolute top-1/2 right-1.5 -translate-y-1/2"
                    :aria-label="showLoginPassword ? '隐藏密码' : '显示密码'"
                    @click="showLoginPassword = !showLoginPassword"
                  >
                    <EyeOff v-if="showLoginPassword" class="size-3.5" />
                    <Eye v-else class="size-3.5" />
                  </Button>
                </div>
              </div>

              <div v-if="totpStepRequired" class="space-y-2">
                <Label for="login-totp">两步验证码（6 位动态码或恢复码）</Label>
                <Input
                  id="login-totp"
                  v-model="loginTotpCode"
                  autocomplete="one-time-code"
                  placeholder="输入 6 位验证码或 XXXX-XXXX 恢复码"
                  class="font-mono"
                />
              </div>

              <Button type="submit" class="w-full" :disabled="loading">
                {{ loading ? '正在验证身份...' : totpStepRequired ? '验证动态码并登录' : '登录控制台' }}
              </Button>
            </form>

            <!-- Register Form -->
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
                <Label for="reg-password">设置密码</Label>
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
                    class="text-muted-foreground hover:text-foreground absolute top-1/2 right-1.5 -translate-y-1/2"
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
            class="text-muted-foreground flex flex-col gap-1.5 border-t pt-4 text-center text-xs"
          >
            <p v-if="activeTab === 'register'">
              若平台管理员已关闭自助注册，请联系管理员开通租户配额。
            </p>
            <div class="flex flex-wrap items-center justify-center gap-1.5">
              <span>QUIC + Ed25519 票据验签</span>
              <span>·</span>
              <span>双端口 STUN 穿透</span>
              <span>·</span>
              <span>零落盘快照池</span>
            </div>
          </CardFooter>
        </Card>
      </div>
    </div>
  </TooltipProvider>
</template>
