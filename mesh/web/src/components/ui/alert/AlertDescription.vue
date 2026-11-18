<script setup lang="ts">
import type { HTMLAttributes } from 'vue'
import { cn } from '@/lib/utils'

const props = defineProps<{ class?: HTMLAttributes['class'] }>()
</script>

<template>
  <div :class="cn('text-xs leading-relaxed [&_p]:leading-relaxed opacity-90', props.class)">
    <slot />
  </div>
</template>
