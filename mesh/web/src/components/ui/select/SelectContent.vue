<script setup lang="ts">
import type { HTMLAttributes } from 'vue'
import { SelectContent as RekaSelectContent, SelectPortal, SelectViewport } from 'reka-ui'
import { cn } from '@/lib/utils'

const props = defineProps<{
  class?: HTMLAttributes['class']
  position?: 'item-aligned' | 'popper'
}>()
</script>

<template>
  <SelectPortal>
    <RekaSelectContent
      :position="position ?? 'popper'"
      :side-offset="4"
      :class="
        cn(
          'relative z-50 max-h-72 min-w-[8rem] overflow-hidden rounded-lg border border-border bg-popover text-popover-foreground shadow-xl',
          props.class,
        )
      "
    >
      <SelectViewport class="p-1">
        <slot />
      </SelectViewport>
    </RekaSelectContent>
  </SelectPortal>
</template>
