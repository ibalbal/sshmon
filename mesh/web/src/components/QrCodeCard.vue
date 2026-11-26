<script setup lang="ts">
import { computed } from 'vue'
import { AlertTriangle, QrCode } from 'lucide-vue-next'
import { encodeQrCode, qrMatrixToSvgPath } from '@/lib/qrcode'

const props = withDefaults(
  defineProps<{
    value: string
    size?: number
    title?: string
    subtitle?: string
    badgeText?: string
  }>(),
  {
    size: 184,
  },
)

const renderedQr = computed(() => {
  const raw = (props.value ?? '').trim()
  if (!raw) {
    return { ok: false as const, error: '暂无二维码内容' }
  }
  try {
    const matrix = encodeQrCode(raw, 'M')
    const svg = qrMatrixToSvgPath(matrix.modules, 2)
    return {
      ok: true as const,
      version: matrix.version,
      eccLevel: matrix.eccLevel,
      path: svg.path,
      viewBoxSize: svg.viewBoxSize,
    }
  } catch (err) {
    return {
      ok: false as const,
      error: err instanceof Error ? err.message : '二维码生成失败',
    }
  }
})
</script>

<template>
  <div class="inline-flex flex-col items-center gap-2.5 text-center">
    <span
      v-if="badgeText"
      class="inline-flex items-center gap-1.5 rounded-full border border-emerald-500/25 bg-emerald-500/10 px-2.5 py-0.5 text-[11px] font-medium text-emerald-700 dark:border-emerald-400/25 dark:bg-emerald-400/10 dark:text-emerald-300"
    >
      <QrCode class="size-3 shrink-0" />
      <span>{{ badgeText }}</span>
    </span>

    <div
      class="rounded-xl border border-zinc-200/90 bg-white p-3 shadow-xs transition-shadow select-none dark:border-zinc-700/70"
    >
      <svg
        v-if="renderedQr.ok"
        :width="size"
        :height="size"
        :viewBox="`0 0 ${renderedQr.viewBoxSize} ${renderedQr.viewBoxSize}`"
        shape-rendering="crispEdges"
        role="img"
        :aria-label="title || badgeText || '二维码'"
        class="block"
      >
        <rect
          x="0"
          y="0"
          :width="renderedQr.viewBoxSize"
          :height="renderedQr.viewBoxSize"
          fill="#ffffff"
        />
        <path :d="renderedQr.path" fill="#09090b" />
      </svg>

      <div
        v-else
        :style="{ width: `${size}px`, height: `${size}px` }"
        class="flex flex-col items-center justify-center gap-1.5 px-3 text-xs text-zinc-500"
      >
        <AlertTriangle class="size-5 text-amber-500" />
        <span class="leading-snug">{{ renderedQr.error }}</span>
      </div>
    </div>

    <div v-if="title || subtitle" class="space-y-0.5">
      <div v-if="title" class="font-mono text-sm font-semibold tracking-tight text-foreground">
        {{ title }}
      </div>
      <div v-if="subtitle" class="text-xs text-muted-foreground">
        {{ subtitle }}
      </div>
    </div>
  </div>
</template>
