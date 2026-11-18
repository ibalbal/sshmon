<script setup lang="ts">
import { onMounted, ref } from 'vue'
import {
  Globe,
  RefreshCw,
  Save,
  ShieldAlert,
  Sliders,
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

const { toast } = useToast()

const form = ref<ServerSettings>({
  allowOpenRegistration: true,
  defaultMaxNodes: 20,
  defaultRelayKbpsCap: 4096,
  publicServerUrl: '',
  stunPort1: 3478,
  stunPort2: 3479,
})

const loading = ref(false)
const saving = ref(false)
const errorMsg = ref('')

async function loadSettings() {
  loading.value = true
  errorMsg.value = ''
  try {
    const res = await api.admin.getSettings()
    form.value = { ...res }
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '读取系统配置失败'
  } finally {
    loading.value = false
  }
}

onMounted(loadSettings)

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

  saving.value = true
  try {
    const updated = await api.admin.updateSettings({
      allowOpenRegistration: Boolean(form.value.allowOpenRegistration),
      defaultMaxNodes: Math.max(0, Math.floor(Number(form.value.defaultMaxNodes) || 0)),
      defaultRelayKbpsCap: Math.max(0, Math.floor(Number(form.value.defaultRelayKbpsCap) || 0)),
      publicServerUrl: form.value.publicServerUrl.trim(),
      stunPort1: port1,
      stunPort2: port2,
    })
    form.value = { ...updated }
    toast({
      title: '系统与中继策略已保存生效',
      description: '新注册配额、共享链接入口与 STUN 参数已更新',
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
        <h2 class="text-lg font-semibold tracking-tight">系统全局参数与 STUN/中继策略</h2>
        <p class="mt-0.5 text-xs text-muted-foreground">
          管理系统开放注册开关、新账号默认资源配额、公网信令地址与双端口 STUN 服务参数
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
  </form>
</template>
