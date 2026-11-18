<script setup lang="ts">
import type { HTMLAttributes } from 'vue'
import {
  DialogClose as RekaDialogClose,
  DialogContent as RekaDialogContent,
  DialogOverlay,
  DialogPortal,
} from 'reka-ui'
import { X } from 'lucide-vue-next'
import { cn } from '@/lib/utils'

const props = defineProps<{
  class?: HTMLAttributes['class']
}>()
</script>

<template>
  <DialogPortal>
    <DialogOverlay
      class="fixed inset-0 z-50 bg-black/65 backdrop-blur-xs transition-opacity"
    />
    <RekaDialogContent
      :class="
        cn(
          'fixed left-1/2 top-1/2 z-50 grid w-[calc(100%-2rem)] max-w-lg max-h-[90vh] -translate-x-1/2 -translate-y-1/2 gap-4 overflow-y-auto rounded-xl border border-border bg-card p-6 text-card-foreground shadow-2xl focus:outline-none',
          props.class,
        )
      "
    >
      <slot />
      <RekaDialogClose
        class="absolute right-4 top-4 rounded-md p-1 text-muted-foreground opacity-75 transition-opacity hover:bg-secondary hover:text-foreground hover:opacity-100 focus:outline-none focus:ring-2 focus:ring-ring"
        aria-label="关闭"
      >
        <X class="h-4 w-4" />
      </RekaDialogClose>
    </RekaDialogContent>
  </DialogPortal>
</template>
