import { mdiMonitor, mdiWifi, mdiTune, mdiLogout } from '@mdi/js'

export const menuAsideMain = [
  { to: '/overview', icon: mdiMonitor, label: '概览' },
  { to: '/radios', icon: mdiWifi, label: 'Radio 配置' },
  { to: '/interfaces', icon: mdiTune, label: 'Wi-Fi 接口' },
]

export const menuAsideBottom = [
  { label: '退出登录', icon: mdiLogout, isLogout: true },
]
