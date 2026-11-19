import { createRouter, createWebHistory } from 'vue-router'
import { useAuthStore } from '@/stores/auth'
import AppShell from '@/layouts/AppShell.vue'
import LoginView from '@/views/LoginView.vue'
import MyNodesView from '@/views/MyNodesView.vue'
import SharesView from '@/views/SharesView.vue'
import AdminOverviewView from '@/views/admin/AdminOverviewView.vue'
import AdminUsersView from '@/views/admin/AdminUsersView.vue'
import AdminAuditView from '@/views/admin/AdminAuditView.vue'
import AdminSettingsView from '@/views/admin/AdminSettingsView.vue'

const router = createRouter({
  history: createWebHistory(),
  routes: [
    {
      path: '/login',
      name: 'login',
      component: LoginView,
      meta: { guestOnly: true },
    },
    {
      path: '/',
      component: AppShell,
      meta: { requiresAuth: true },
      children: [
        {
          path: '',
          redirect: '/my-nodes',
        },
        {
          path: 'my-nodes',
          alias: 'dashboard',
          name: 'my-nodes',
          component: MyNodesView,
        },
        {
          path: 'shares',
          name: 'shares',
          component: SharesView,
        },
        {
          path: 'alerts',
          name: 'alerts',
          component: () => import('@/views/AlertsTokensView.vue'),
        },
        {
          path: 'admin/overview',
          name: 'admin-overview',
          component: AdminOverviewView,
          meta: { requiresAdmin: true },
        },
        {
          path: 'admin/users',
          name: 'admin-users',
          component: AdminUsersView,
          meta: { requiresAdmin: true },
        },
        {
          path: 'admin/audit',
          name: 'admin-audit',
          component: AdminAuditView,
          meta: { requiresAdmin: true },
        },
        {
          path: 'admin/settings',
          name: 'admin-settings',
          component: AdminSettingsView,
          meta: { requiresAdmin: true },
        },
      ],
    },
    {
      path: '/:pathMatch(.*)*',
      redirect: '/my-nodes',
    },
  ],
})

router.beforeEach(async (to) => {
  const auth = useAuthStore()

  if (!auth.initialized && auth.isAuthenticated) {
    await auth.refreshProfile()
  }

  if (to.meta.guestOnly && auth.isAuthenticated) {
    return '/my-nodes'
  }

  if (to.matched.some((r) => r.meta.requiresAuth) && !auth.isAuthenticated) {
    return {
      path: '/login',
      query: to.fullPath !== '/my-nodes' ? { redirect: to.fullPath } : undefined,
    }
  }

  if (to.matched.some((r) => r.meta.requiresAdmin) && !auth.isAdmin) {
    return '/my-nodes'
  }

  return true
})

export default router
