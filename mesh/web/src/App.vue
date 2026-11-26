<script setup lang="ts">
import { watch } from 'vue'
import { RouterView, useRoute, useRouter } from 'vue-router'
import { useAuthStore } from '@/stores/auth'
import ToastContainer from '@/components/ToastContainer.vue'

const auth = useAuthStore()
const router = useRouter()
const route = useRoute()

watch(
  () => auth.isAuthenticated,
  (loggedIn) => {
    if (!loggedIn && route.matched.some((r) => r.meta.requiresAuth)) {
      router.replace('/login')
    }
  },
)
</script>

<template>
  <RouterView />
  <ToastContainer />
</template>
