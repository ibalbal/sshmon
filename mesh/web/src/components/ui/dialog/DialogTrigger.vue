<script setup lang="ts">
import { DialogTrigger as RekaDialogTrigger } from 'reka-ui'

defineProps<{ asChild?: boolean }>()
</script>

<template>
  <RekaDialogTrigger :as-child="asChild">
    <slot />
  </RekaDialogTrigger>
</template>
