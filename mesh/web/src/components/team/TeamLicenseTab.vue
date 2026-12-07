<script setup lang="ts">
import { computed } from 'vue'
import { AlertTriangle, Lock, ShieldAlert, ShieldCheck } from 'lucide-vue-next'
import type { LicenseStatus } from '@/types/team'
import {
  formatUnixSec,
  getLicenseStateMeta,
  getLicenseTierMeta,
} from '@/components/team/teamFormat'
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert'
import { Progress } from '@/components/ui/progress'
import { Skeleton } from '@/components/ui/skeleton'

const props = defineProps<{
  isAdmin: boolean
  license: LicenseStatus | null
  unavailable: boolean
  loading: boolean
  errorMsg: string
}>()

const tierMeta = computed(() => getLicenseTierMeta(props.license?.tier))
const stateMeta = computed(() => getLicenseStateMeta(props.license?.state))

const usagePercent = computed(() => {
  const max = props.license?.effectiveMaxNodes ?? 0
  const active = props.license?.activeNodes ?? 0
  if (max <= 0) return 0
  return Math.min(100, Math.max(0, Math.round((active / max) * 100)))
})

const isNearCap = computed(() => {
  if (!props.license) return false
  return (
    props.license.activeNodes >= props.license.effectiveMaxNodes ||
    usagePercent.value >= 85
  )
})
</script>

<template>
  <div class="space-y-5 p-6">
    <div>
      <h2 class="text-base font-semibold text-foreground">离线授权与节点配额</h2>
      <p class="mt-0.5 text-sm text-muted-foreground">
        AirTTY 采用离线 Ed25519 签名授权校验（域前缀 <span class="mono">airtty-license-v1:</span>），过期后提供 14 天宽限期且绝不删除已有节点与数据。
      </p>
    </div>

    <!-- Non-admin graceful hint -->
    <div
      v-if="!isAdmin"
      class="flex items-start gap-3 rounded-lg border border-dashed px-5 py-8"
    >
      <Lock class="mt-0.5 size-5 shrink-0 text-muted-foreground" />
      <div class="space-y-1">
        <p class="text-sm font-medium text-foreground">仅平台管理员可查看服务器离线授权状态</p>
        <p class="text-sm text-muted-foreground">
          如需扩展团队席位、注册多区域中继或提升全网节点配额上限，请联系平台管理员 (admin) 核查授权配置。
        </p>
      </div>
    </div>

    <!-- Loading -->
    <div v-else-if="loading && !license" class="space-y-4">
      <Skeleton class="h-28 w-full rounded-lg" />
      <Skeleton class="h-32 w-full rounded-lg" />
    </div>

    <!-- Error -->
    <Alert v-else-if="errorMsg" variant="destructive">
      <AlertDescription>{{ errorMsg }}</AlertDescription>
    </Alert>

    <!-- 404 / endpoint unavailable graceful hint -->
    <div
      v-else-if="unavailable || !license"
      class="flex items-start gap-3 rounded-lg border border-dashed px-5 py-8"
    >
      <ShieldCheck class="mt-0.5 size-5 shrink-0 text-muted-foreground" />
      <div class="space-y-1">
        <p class="text-sm font-medium text-foreground">当前服务端未暴露授权状态接口</p>
        <p class="text-sm text-muted-foreground">
          未检测到 <span class="mono">/api/v1/license/status</span> 或 <span class="mono">/api/v1/admin/license</span> 响应，默认按 Free Personal 规则（最多 5 台节点）运行。
        </p>
      </div>
    </div>

    <!-- Active License Display -->
    <template v-else>
      <!-- Grace period warning -->
      <Alert
        v-if="license.graceActive"
        class="border-amber-500/40 bg-amber-500/10 text-amber-900 dark:border-amber-400/35 dark:text-amber-200"
      >
        <AlertTriangle class="size-4 text-amber-600 dark:text-amber-400" />
        <AlertTitle class="tabular-nums">
          商业授权已过期 · 宽限期剩余 {{ license.graceDaysRemaining ?? 0 }} 天
        </AlertTitle>
        <AlertDescription>
          宽限期将于 {{ formatUnixSec(license.graceEndsAtUnix) }} 结束。到期后新节点注册上限将回落至 5 台，既有节点与历史数据完整保留。
        </AlertDescription>
      </Alert>

      <!-- Invalid / Capped warning -->
      <Alert v-if="license.error" variant="destructive">
        <ShieldAlert class="size-4" />
        <AlertTitle>授权签名校验异常</AlertTitle>
        <AlertDescription>{{ license.error }}</AlertDescription>
      </Alert>
      <Alert
        v-else-if="license.warning && !license.graceActive"
        class="border-amber-500/35 bg-amber-500/10 text-amber-900 dark:text-amber-200"
      >
        <AlertTriangle class="size-4 text-amber-600 dark:text-amber-400" />
        <AlertDescription>{{ license.warning }}</AlertDescription>
      </Alert>

      <!-- Tier & Quota Progress -->
      <div class="rounded-lg border p-5">
        <div class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div class="space-y-1">
            <div class="flex flex-wrap items-center gap-2">
              <span
                :class="[
                  'inline-flex items-center rounded-full border px-2.5 py-0.5 text-xs font-semibold',
                  tierMeta.pillClass,
                ]"
              >
                {{ tierMeta.label }}
              </span>
              <span
                :class="[
                  'inline-flex items-center rounded-full border px-2.5 py-0.5 text-xs font-medium',
                  stateMeta.pillClass,
                ]"
              >
                {{ stateMeta.label }}
              </span>
            </div>
            <p class="text-sm text-muted-foreground">{{ tierMeta.subtitle }}</p>
          </div>
          <div class="text-left sm:text-right">
            <div class="text-xs text-muted-foreground">当前活跃 / 生效上限</div>
            <div class="mono mt-0.5 text-2xl font-semibold tracking-tight text-foreground tabular-nums">
              {{ license.activeNodes }} / {{ license.effectiveMaxNodes }}
            </div>
          </div>
        </div>

        <div class="mt-4 space-y-1.5">
          <Progress
            :model-value="usagePercent"
            :aria-label="`节点配额已使用 ${usagePercent}%（${license.activeNodes} / ${license.effectiveMaxNodes} 台）`"
            class="h-2"
          />
          <div class="flex items-center justify-between text-xs tabular-nums">
            <span :class="isNearCap ? 'font-medium text-amber-700 dark:text-amber-300' : 'text-muted-foreground'">
              已使用 {{ usagePercent }}%（剩余可注册 {{ license.remainingNodes }} 台）
            </span>
            <span class="mono text-muted-foreground">
              授权标称上限 {{ license.licensedMaxNodes }} 台
            </span>
          </div>
        </div>
      </div>

      <!-- Metadata Grid -->
      <dl class="grid grid-cols-1 gap-x-6 gap-y-4 rounded-lg border bg-muted/20 p-5 text-sm sm:grid-cols-2 lg:grid-cols-3">
        <div>
          <dt class="text-xs text-muted-foreground">授权主体 (Subject)</dt>
          <dd class="mt-1 font-medium text-foreground">{{ license.subject || '未配置（默认免费）' }}</dd>
        </div>
        <div>
          <dt class="text-xs text-muted-foreground">授权编号 (License ID)</dt>
          <dd class="mono mt-1 text-xs text-foreground">{{ license.licenseId || '—' }}</dd>
        </div>
        <div>
          <dt class="text-xs text-muted-foreground">层级标识 (Tier)</dt>
          <dd class="mono mt-1 text-xs text-foreground">{{ license.tier }}</dd>
        </div>
        <div>
          <dt class="text-xs text-muted-foreground">签发时间</dt>
          <dd class="mt-1 text-xs text-foreground tabular-nums">
            {{ license.issuedAtUnix ? formatUnixSec(license.issuedAtUnix) : '—' }}
          </dd>
        </div>
        <div>
          <dt class="text-xs text-muted-foreground">过期时间</dt>
          <dd class="mt-1 text-xs text-foreground tabular-nums">
            {{ license.configured && license.state !== 'invalid' ? formatUnixSec(license.expiresAtUnix) : '—' }}
          </dd>
        </div>
        <div>
          <dt class="text-xs text-muted-foreground">Ed25519 校验结果</dt>
          <dd class="mt-1 text-xs font-medium text-foreground">
            {{ license.configured ? (license.valid ? '签名有效' : '无效或已超宽限期') : '未加载商业密钥' }}
          </dd>
        </div>
      </dl>

      <div v-if="license.features && license.features.length > 0" class="space-y-2">
        <h3 class="text-xs font-medium text-muted-foreground">已启用的授权特性标记</h3>
        <div class="flex flex-wrap gap-1.5">
          <code
            v-for="feat in license.features"
            :key="feat"
            class="mono rounded-md border bg-muted/40 px-2 py-0.5 text-xs text-foreground"
          >
            {{ feat }}
          </code>
        </div>
      </div>
    </template>
  </div>
</template>
