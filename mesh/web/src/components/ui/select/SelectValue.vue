<script setup lang="ts">
import { SelectValue as RekaSelectValue } from 'reka-ui'

defineProps<{
  placeholder?: string
}>()
</script>

<template>
  <RekaSelectValue :placeholder="placeholder">
    <slot />
  </RekaSelectValue>
</template>
