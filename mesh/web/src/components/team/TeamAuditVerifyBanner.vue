<script setup lang="ts">
import { Check, CheckCircle2, Copy, ShieldAlert } from 'lucide-vue-next'
import type { AuditChainVerification } from '@/types/team'
import { truncateHash } from '@/components/team/teamFormat'
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert'
import { Button } from '@/components/ui/button'
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip'

defineProps<{
  verification: AuditChainVerification
  copied: boolean
}>()

const emit = defineEmits<{
  (e: 'copy-head', hash: string): void
}>()
</script>

<template>
  <div
    :class="[
      'rounded-lg border px-4 py-3 text-sm transition-colors',
      verification.valid
        ? 'border-emerald-500/30 bg-emerald-500/8 text-foreground dark:border-emerald-400/30'
        : 'border-rose-500/40 bg-rose-500/10 text-foreground dark:border-rose-400/35',
    ]"
  >
    <div class="flex flex-col gap-2 lg:flex-row lg:items-center lg:justify-between">
      <div class="flex flex-wrap items-center gap-2.5">
        <span
          :class="[
            'inline-flex items-center gap-1 rounded-full border px-2.5 py-0.5 text-xs font-medium',
            verification.valid
              ? 'border-emerald-500/30 bg-emerald-500/15 text-emerald-800 dark:text-emerald-300'
              : 'border-rose-500/35 bg-rose-500/15 text-rose-800 dark:text-rose-300',
          ]"
        >
          <CheckCircle2 v-if="verification.valid" class="size-3.5" />
          <ShieldAlert v-else class="size-3.5" />
          {{ verification.valid ? '链完整性已通过' : '检测到链断裂或篡改' }}
        </span>

        <span class="text-xs text-muted-foreground tabular-nums">
          已校验 <strong class="font-medium text-foreground">{{ verification.checkedCount }}</strong> 条
          · 链头序号 <strong class="mono font-medium text-foreground">#{{ verification.headSeq }}</strong>
        </span>
      </div>

      <div v-if="verification.headHash" class="flex items-center gap-1.5">
        <span class="text-xs text-muted-foreground">headHash:</span>
        <Tooltip>
          <TooltipTrigger as-child>
            <code class="mono rounded bg-muted px-1.5 py-0.5 text-xs text-foreground">
              {{ truncateHash(verification.headHash, 12, 10) }}
            </code>
          </TooltipTrigger>
          <TooltipContent side="bottom" class="mono max-w-sm break-all text-xs">
            {{ verification.headHash }}
          </TooltipContent>
        </Tooltip>
        <Button
          type="button"
          variant="ghost"
          size="icon-xs"
          aria-label="复制链头 SHA-256 哈希"
          @click="emit('copy-head', verification.headHash)"
        >
          <Check v-if="copied" class="size-3 text-emerald-600 dark:text-emerald-400" />
          <Copy v-else class="size-3 text-muted-foreground" />
        </Button>
      </div>
    </div>

    <Alert v-if="!verification.valid" variant="destructive" class="mt-3">
      <ShieldAlert class="size-4" />
      <AlertTitle class="tabular-nums">
        首个异常条目序号：#{{ verification.firstBrokenSeq || '未知' }}
      </AlertTitle>
      <AlertDescription>
        {{ verification.error || '条目的前序哈希或重算 SHA-256 与存储记录不一致，请立即离线取证。' }}
      </AlertDescription>
    </Alert>
  </div>
</template>
