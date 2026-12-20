<script setup>
import { onMounted, onBeforeUnmount, ref, watch } from 'vue'
import { useRouter } from 'vue-router'
import { mdiForwardburger, mdiBackburger, mdiMenu } from '@mdi/js'
import { menuAsideMain, menuAsideBottom } from '@/menuAside.js'
import menuNavBar from '@/menuNavBar.js'
import { useDarkModeStore } from '@/stores/darkMode.js'
import { logout } from '@/api.js'
import { state, refresh } from '@/state.js'
import BaseIcon from '@/components/BaseIcon.vue'
import NavBar from '@/components/NavBar.vue'
import NavBarItemPlain from '@/components/NavBarItemPlain.vue'
import AsideMenu from '@/components/AsideMenu.vue'
import TaskBanner from '@/components/TaskBanner.vue'

const layoutAsidePadding = 'xl:pl-60'
const darkModeStore = useDarkModeStore()
const router = useRouter()
const isAsideMobileExpanded = ref(false)
const isAsideLgActive = ref(false)
let timer = null

router.beforeEach(() => {
  isAsideMobileExpanded.value = false
  isAsideLgActive.value = false
})

const menuClick = async (event, item) => {
  if (item.isToggleLightDark) darkModeStore.set(null, true)

  if (item.isLogout) {
    await logout()
    state.authenticated = false
    router.replace('/login')
  }
}

const onAuthExpired = () => router.replace('/login')

onMounted(() => {
  darkModeStore.init()
  window.addEventListener('wm-auth-expired', onAuthExpired)
  refresh()
  timer = setInterval(() => {
    if (state.authenticated && state.task?.phase === 'pending_confirm') refresh({ silent: true })
  }, 4000)
})

onBeforeUnmount(() => {
  window.removeEventListener('wm-auth-expired', onAuthExpired)
  if (timer) clearInterval(timer)
})

watch(
  () => state.task,
  (task) => {
    if (!task) refresh({ silent: true })
  },
)
</script>

<template>
  <div :class="{ 'overflow-hidden lg:overflow-visible': isAsideMobileExpanded }">
    <div
      :class="[layoutAsidePadding, { 'ml-60 lg:ml-0': isAsideMobileExpanded }]"
      class="min-h-screen w-screen bg-gray-50 pt-14 transition-(--transition-position) lg:w-auto dark:bg-slate-800 dark:text-slate-100"
    >
      <NavBar :menu="menuNavBar" @menu-click="menuClick">
        <NavBarItemPlain display="flex lg:hidden" @click.prevent="isAsideMobileExpanded = !isAsideMobileExpanded">
          <BaseIcon :path="isAsideMobileExpanded ? mdiBackburger : mdiForwardburger" size="24" />
        </NavBarItemPlain>
        <NavBarItemPlain display="hidden lg:flex xl:hidden" @click.prevent="isAsideLgActive = true">
          <BaseIcon :path="mdiMenu" size="24" />
        </NavBarItemPlain>
      </NavBar>
      <AsideMenu
        :is-aside-mobile-expanded="isAsideMobileExpanded"
        :is-aside-lg-active="isAsideLgActive"
        :menu="menuAsideMain"
        :menu-bottom="menuAsideBottom"
        @menu-click="menuClick"
        @aside-lg-close-click="isAsideLgActive = false"
      />
      <TaskBanner />
      <slot />
      <footer class="px-6 py-5 text-center text-xs text-gray-500 dark:text-slate-400">
        Wi-Fi Manager · OpenWrt rpcd / ubus
      </footer>
    </div>
  </div>
</template>
