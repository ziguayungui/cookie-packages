# client-access 0.1.0-r1

独立的 OpenWrt rpcd/ucode 运行时控制包。LuCI 授权由调用方包提供，读权限只授予 `client.access/status`，写权限另授予 `client.access/set_pause`。不需要也不会回调 `client.manager`。

- `status {}` → `{ok:true, paused:[{mac:"02:AA:00:00:00:01", remaining:899}], error:""}`。只读 nft JSON；没有表或全部到期时列表为空。`remaining` 单位秒，内核剩下不足 1 秒时显示 1。失败返回 `ok:false, error:原因, paused:[]`，不应显示为全部正常。
- `set_pause {mac,seconds}` → `{ok,error}`。只接受冒号分隔的单播 MAC 和整数 900、1800、3600；同一 MAC 重新设置从现在起计。0 表示幂等恢复，无须当前在线。rpcd 可能在进入处理函数前拒绝参数类型错误的请求。
- 校验 LAN 邻居或直接连接的 LAN IPv4 网段内未过期的 dnsmasq 租约，并排除本路由所有网卡地址。历史记录、厂商库、静态备注不是授权依据。rpcd 未提供可靠的 HTTP 客户端地址，无法判定是哪台终端发起；前端应确认目标设备。即使暂停管理终端，也不拦截本机管理请求。

只支持 `nftables-json` 和标准 fw4 `inet fw4 forward` 优先级 0 下不带额外条件的 `iifname` 分区跳转，必须有 `forward_lan` 和 `forward_wan`，接口名互不重叠，无通配或子网条件。使用已加载的转发链而非未应用的 UCI。规则只在 `inet client_access` 表、`forward` 优先级 -5、策略 accept 上匹配 LAN 入接口、WAN 出接口和源 MAC，支持 IPv4/IPv6。无 input/output 钩子，不操作 fw4、UCI、加速、连接跟踪、DNS 或持久化配置。已卸载到快路径的连接可能继续；不保证阻止代理、隧道、换 MAC 或非 WAN 区的通信。

nft 内核超时集合自动恢复；重启清空，空表可保留至卸载。规则变动经单个 stdin 事务提交。只清理由固定标记和完整结构辨认的表，删除按句柄执行。接口事件在 fw4 hotplug 后复核，不匹配即撤销全部暂停；标准 network/firewall 配置重载触发保守清理。直接手工改 nft/fw4 绕过系统事件时，需先执行 `/usr/libexec/client-access.uc cleanup`，否则至下一次事件或超时前仍按旧接口名匹配；只读 `status` 会报告检测到的拓扑不匹配，不自行改规则。

## 测试

在本目录运行 `ucode tests/run.uc`（需要 fs 模块）。测试替换整个 I/O 层，不调用真实 nft、ip 或 ubus。另可在目标机仅使用 `nft -c -f -` 验证事务语法，前后用 `nft -j list tables` 核对；检查模式不验证实际提交后的内核回读、转发或硬件加速行为。真实写入/超时测试仅适合隔离实验网络。
