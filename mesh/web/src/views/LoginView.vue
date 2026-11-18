<script setup lang="ts">
import { ref } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import {
  Activity,
  Lock,
  Moon,
  Network,
  Share2,
  ShieldCheck,
  Sun,
} from 'lucide-vue-next'
import { useAuthStore } from '@/stores/auth'
import { useTheme } from '@/composables/useTheme'
import { useToast } from '@/composables/useToast'
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card'
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Button } from '@/components/ui/button'
import { Alert, AlertDescription } from '@/components/ui/alert'

const auth = useAuthStore()
const router = useRouter()
const route = useRoute()
const { theme, toggleTheme } = useTheme()
const { toast } = useToast()

const activeTab = ref<'login' | 'register'>('login')

const loginUsername = ref('')
const loginPassword = ref('')

const regUsername = ref('')
const regPassword = ref('')
const regConfirm = ref('')

const loading = ref(false)
const errorMsg = ref('')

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
    errorMsg.value = '请输入用户名和密码'
    return
  }

  loading.value = true
  try {
    const res = await auth.login({
      username: loginUsername.value.trim(),
      password: loginPassword.value,
    })
    toast({
      title: `欢迎回来，@${res.user.username}`,
      description: res.user.role === 'admin' ? '已登录管理员与组网双视角控制台' : '已进入个人异地组网工作台',
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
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
  if (regPassword.value.length < 6) {
    errorMsg.value = '密码长度建议不少于 6 位字符'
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
          ? '系统首个账号已自动授予管理员 (admin) 权限'
          : `欢迎加入 SSH Mon Mesh，@${res.user.username}`,
      variant: 'success',
    })
    navigateAfterAuth()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '注册失败，服务端可能已关闭自助注册'
  } finally {
    loading.value = false
  }
}
</script>

<template>
  <div class="relative min-h-screen flex flex-col justify-center bg-background text-foreground mesh-grid-bg px-4 py-10">
    <!-- Theme Toggle -->
    <div class="fixed right-5 top-5 z-20">
      <Button
        variant="outline"
        size="icon"
        :title="theme === 'dark' ? '切换浅色模式' : '切换深色模式'"
        @click="toggleTheme"
      >
        <Sun v-if="theme === 'dark'" class="h-4 w-4 text-amber-400" />
        <Moon v-else class="h-4 w-4 text-slate-600" />
      </Button>
    </div>

    <div class="mx-auto grid w-full max-w-5xl items-center gap-10 lg:grid-cols-12">
      <!-- Left Showcase -->
      <div class="space-y-6 lg:col-span-7">
        <div class="inline-flex items-center gap-2.5 rounded-full border border-primary/30 bg-primary/10 px-3.5 py-1.5 text-xs font-medium text-primary">
          <Activity class="h-3.5 w-3.5" />
          <span>SSH Mon P2P Mesh Network & Share Center</span>
        </div>

        <div class="space-y-3">
          <h1 class="text-3xl font-bold tracking-tight sm:text-4xl">
            无需公网 IP，安全直连与共享您的每一台内网主机
          </h1>
          <p class="text-sm leading-relaxed text-muted-foreground sm:text-base">
            基于双端口 STUN 智能打洞、端到端 QUIC + Ed25519 mTLS 加密隧道与零知识加密中继兜底，轻松管理多端设备并通过精细化共享码跨账号协作。
          </p>
        </div>

        <div class="grid gap-3.5 sm:grid-cols-3 pt-2">
          <div class="rounded-xl border border-border/80 bg-card/65 p-4">
            <Network class="h-5 w-5 text-primary mb-2" />
            <h3 class="text-sm font-semibold">高穿透 P2P 直连</h3>
            <p class="mt-1 text-xs text-muted-foreground leading-relaxed">
              支持公网/IPv6、锥型 NAT 打洞及顺序对称 NAT 步长预测，自动回退零知识中继。
            </p>
          </div>

          <div class="rounded-xl border border-border/80 bg-card/65 p-4">
            <Share2 class="h-5 w-5 text-primary mb-2" />
            <h3 class="text-sm font-semibold">最小权限共享码</h3>
            <p class="mt-1 text-xs text-muted-foreground leading-relaxed">
              独立控制本机监控、交互终端与 CIDR:端口级内网子网白名单，支持一键秒级撤销。
            </p>
          </div>

          <div class="rounded-xl border border-border/80 bg-card/65 p-4">
            <ShieldCheck class="h-5 w-5 text-primary mb-2" />
            <h3 class="text-sm font-semibold">Ed25519 票据验签</h3>
            <p class="mt-1 text-xs text-muted-foreground leading-relaxed">
              服务端签发加密授权票据，对端守护进程本地强校验，中继节点永不解密业务流量。
            </p>
          </div>
        </div>
      </div>

      <!-- Right Auth Card -->
      <div class="lg:col-span-5">
        <Card class="border-border/90 bg-card/95 shadow-xl backdrop-blur-md">
          <CardHeader class="space-y-1 pb-4">
            <div class="flex items-center gap-2.5">
              <div class="flex h-8 w-8 items-center justify-center rounded-lg bg-primary/15 text-primary">
                <Lock class="h-4 w-4" />
              </div>
              <div>
                <CardTitle class="text-lg">控制台身份认证</CardTitle>
                <CardDescription class="text-xs mt-0.5">
                  登录管理您的组网设备、共享码及系统策略
                </CardDescription>
              </div>
            </div>
          </CardHeader>

          <CardContent>
            <Tabs
              :model-value="activeTab"
              @update:model-value="
                (v) => {
                  activeTab = v as 'login' | 'register'
                  errorMsg = ''
                }
              "
            >
              <TabsList class="grid w-full grid-cols-2">
                <TabsTrigger value="login">账号登录</TabsTrigger>
                <TabsTrigger value="register">注册新账号</TabsTrigger>
              </TabsList>

              <Alert v-if="errorMsg" variant="destructive" class="mt-4">
                <AlertDescription>{{ errorMsg }}</AlertDescription>
              </Alert>

              <!-- Login Tab -->
              <TabsContent value="login">
                <form @submit.prevent="handleLogin" class="space-y-4">
                  <div class="space-y-2">
                    <Label for="login-username">用户名</Label>
                    <Input
                      id="login-username"
                      v-model="loginUsername"
                      autocomplete="username"
                      placeholder="例如: admin 或您的账号名"
                    />
                  </div>

                  <div class="space-y-2">
                    <Label for="login-password">登录密码</Label>
                    <Input
                      id="login-password"
                      v-model="loginPassword"
                      type="password"
                      autocomplete="current-password"
                      placeholder="请输入密码"
                    />
                  </div>

                  <Button type="submit" class="w-full" :disabled="loading">
                    {{ loading ? '正在验证身份...' : '立即登录控制台' }}
                  </Button>
                </form>
              </TabsContent>

              <!-- Register Tab -->
              <TabsContent value="register">
                <form @submit.prevent="handleRegister" class="space-y-4">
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
                    <Input
                      id="reg-password"
                      v-model="regPassword"
                      type="password"
                      autocomplete="new-password"
                      placeholder="至少 6 位字符"
                    />
                  </div>

                  <div class="space-y-2">
                    <Label for="reg-confirm">确认密码</Label>
                    <Input
                      id="reg-confirm"
                      v-model="regConfirm"
                      type="password"
                      autocomplete="new-password"
                      placeholder="再次输入密码"
                    />
                  </div>

                  <Button type="submit" class="w-full" :disabled="loading">
                    {{ loading ? '正在创建账号...' : '注册并进入工作台' }}
                  </Button>

                  <p class="text-center text-[11px] text-muted-foreground">
                    若管理员关闭了开放自助注册，请联系系统管理员为您分配账号。
                  </p>
                </form>
              </TabsContent>
            </Tabs>
          </CardContent>
        </Card>
      </div>
    </div>
  </div>
</template>
