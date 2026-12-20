import { mdiLogout, mdiThemeLightDark } from '@mdi/js'

export default [
  { icon: mdiThemeLightDark, label: '浅色/深色', isDesktopNoLabel: true, isToggleLightDark: true },
  { icon: mdiLogout, label: '退出登录', isDesktopNoLabel: true, isLogout: true },
]
