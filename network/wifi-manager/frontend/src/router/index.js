import { createRouter, createWebHashHistory } from 'vue-router'
import { hasSession } from '@/api.js'

const routes = [
  { path: '/', redirect: '/overview' },
  {
    path: '/login',
    name: 'login',
    component: () => import('@/views/LoginView.vue'),
    meta: { title: '登录', public: true },
  },
  {
    path: '/overview',
    name: 'overview',
    component: () => import('@/views/OverviewView.vue'),
    meta: { title: '概览' },
  },
  {
    path: '/radios',
    name: 'radios',
    component: () => import('@/views/RadiosView.vue'),
    meta: { title: 'Radio 配置' },
  },
  {
    path: '/interfaces',
    name: 'interfaces',
    component: () => import('@/views/InterfacesView.vue'),
    meta: { title: 'Wi-Fi 接口' },
  },
  { path: '/:pathMatch(.*)*', redirect: '/overview' },
]

const router = createRouter({
  history: createWebHashHistory(),
  routes,
  scrollBehavior() {
    return { top: 0 }
  },
})

router.beforeEach((to) => {
  if (!to.meta.public && !hasSession()) return { name: 'login' }
  if (to.name === 'login' && hasSession()) return { name: 'overview' }
  return true
})

export default router
