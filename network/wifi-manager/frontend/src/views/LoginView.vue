<script setup>
import { reactive, ref } from 'vue'
import { useRouter } from 'vue-router'
import { mdiAccount, mdiAsterisk, mdiLogin, mdiWifi } from '@mdi/js'
import SectionFullScreen from '@/components/SectionFullScreen.vue'
import CardBox from '@/components/CardBox.vue'
import FormField from '@/components/FormField.vue'
import FormControl from '@/components/FormControl.vue'
import BaseButton from '@/components/BaseButton.vue'
import LayoutGuest from '@/layouts/LayoutGuest.vue'
import { login } from '@/api.js'
import { setSession } from '@/state.js'

const form = reactive({ username: 'root', password: '' })
const error = ref('')
const loading = ref(false)
const router = useRouter()

const submit = async () => {
  error.value = ''
  loading.value = true
  try {
    await login(form.username.trim(), form.password)
    form.password = ''
    setSession(form.username.trim())
    router.replace('/overview')
  } catch (e) {
    error.value = e.message || String(e)
  } finally {
    loading.value = false
  }
}
</script>

<template>
  <LayoutGuest>
    <SectionFullScreen v-slot="{ cardClass }" bg="purplePink">
      <CardBox :class="cardClass" is-form @submit.prevent="submit">
        <div class="mb-6 flex items-center gap-3">
          <div class="flex h-11 w-11 items-center justify-center rounded-xl bg-blue-600 text-white">
            <svg viewBox="0 0 24 24" class="h-6 w-6" fill="currentColor" aria-hidden="true">
              <path :d="mdiWifi" />
            </svg>
          </div>
          <div>
            <h1 class="text-2xl font-bold">Wi-Fi Manager</h1>
            <p class="text-sm text-gray-500">OpenWrt 无线管理</p>
          </div>
        </div>

        <FormField label="用户名" help="使用路由器管理员账号登录 rpcd">
          <FormControl
            v-model="form.username"
            :icon="mdiAccount"
            name="username"
            autocomplete="username"
            required
          />
        </FormField>

        <FormField label="密码" help="不会保存到浏览器存储；未设置密码的设备可留空">
          <FormControl
            v-model="form.password"
            :icon="mdiAsterisk"
            type="password"
            name="password"
            autocomplete="current-password"
          />
        </FormField>

        <div v-if="error" class="mb-4 rounded-sm bg-red-100 p-3 text-sm text-red-800">
          {{ error }}
        </div>

        <template #footer>
          <BaseButton
            type="submit"
            color="info"
            :icon="mdiLogin"
            :label="loading ? '正在登录…' : '登录'"
            :disabled="loading || !form.username"
          />
        </template>
      </CardBox>
    </SectionFullScreen>
  </LayoutGuest>
</template>
