# OpenClash MCP

用于 OpenWrt 和 ImmortalWrt 的本地 MCP 服务。它可以从 Clash / Mihomo HTTPS 订阅生成 YAML，检查软路由，并在用户确认后通过 SSH 部署 OpenClash 配置。这是独立项目，与 OpenClash 官方项目无隶属关系。

## 0.4.4 更新

在置顶 Tailscale 直连规则中补充 `DST-PORT,3478,DIRECT`，让 STUN 探测直连绕过代理出口，无需固定本机端口即可拿到真实公网 IP 并恢复国内节点 NAT 打洞直连。规则总数更新为 703 条。

## 0.4.3 更新

将 +.tailscale.com 和 +.tailscale.io 加入 Fake-IP 过滤，返回真实 IP，配合现有直连规则。自建 DERP 如使用其他域名需另行添加。此设置不能保证 UDP 打洞成功。

## 0.4.2 更新

默认部署（`setup_profile: "yaml"`）关闭 IPv4 和 IPv6 的「绕过中国大陆 IP」，让通用模板决定国内直连。保留绕过海外模式和 IPv6 接管开关。部署前可查看变更，选择 `preserve` 可沿用原有插件设置。

如果 Google Play 可以浏览却一直等待下载，建议先检查大陆 IP 绕过。仅导入 YAML 不会改变这个开关。手动导入用户请在 OpenClash 流量控制中关闭大陆 IP 绕过，保存应用后重新连接 Wi-Fi 测试。详见 [部署与排查说明](MCP使用说明.md)。

## 0.4.1 更新

将 Tailscale 直连规则置顶。源端口或目标端口为 41641 的流量、tailscale.com 和 tailscale.io 及其子域名、100.64.0.0/10 网段均优先直连。网段规则使用 no-resolve。端口和网段规则也会匹配其他应用的流量。升级后重启 MCP 并重新生成配置。

## 0.4.0 更新

多节点测速组默认自动测速。在 OpenClash 面板打开对应策略组，点选节点即可固定线路，选择「组名 · 自动」可恢复测速。配置启用 store-selected，实际保存取决于客户端缓存。单节点组、HBO 日韩过滤和 DNS 故障转移保持原有逻辑。升级后重启 MCP，重新生成并导入 YAML。

## 0.3.1 更新

HBO 按节点名称排除日本和韩国，并检查地区组的间接引用。没有其他节点时仅保留 REJECT。请核对名称与实际出口是否一致。

## 0.3.0 更新

- Google Play 补充 gvt1.com 及子域名，继续跟随主代理。Google AI 保留 AInet 优先级。
- Outlook 网页及共享登录入口 login.live.com 直连，其他 Live 域名保留原策略。此设置也影响使用该入口的其他微软账户。
- 微信和腾讯的国内 DoH 显式直连。默认 DNS 通过 DNS-Proxy 使用 Cloudflare 和 Google，两家都可能收到查询。未启用国内全局 DNS 回退。
- DNS-Proxy 优先使用主代理，其次使用故障转移组。两组每 300 秒主动探测 gstatic，节点多时会增加流量。探测结果仅反映测试网址的连通性，不能保证 DoH 服务可用。
- 升级后重启 MCP 并重新生成 YAML，已部署的配置不会自动改变。可运行 `ruby test_template.rb` 离线验证。

## 0.2.0 更新

- 统一使用通用模板，支持 HTTPS 订阅和本地 Clash / Mihomo YAML 导入。
- 国内域名使用直连 DNS 策略，其他业务域名默认通过 DNS-Proxy 查询 Cloudflare。模板覆盖微信和美团点评图床，并为 Google 主站配置了单独的 Fake-IP 例外。
- 拦截重复 YAML 键和循环分组引用。订阅下载会区分 DNS、连接和内容格式问题，并尝试其他可用公网 IP。

## 测试使用

1. 下载仓库并解压。在支持本地 stdio MCP 的客户端注册 `mcp_server.rb`。本机需要 Ruby、OpenSSH 和 curl。
2. 用 `preview_subscription` 和 `generate_yaml` 先验证配置生成。这一步不需要连接路由器。
3. 需要部署时，先用 SSH 密钥配置本机对测试路由器的管理员访问，并核对主机指纹。用 `inspect_router` 检查，再用 `plan_deploy` 预览规则模式、Fake-IP、DNS 接管及配置切换。已调试过的路由器可选择保留插件设置。
4. 测试安装前，在 MCP 客户端环境中显式开启写入权限。部署会重启 OpenClash。使用测试设备并保留直接管理设备的途径。

配置示例和操作步骤见 [MCP 使用说明](MCP使用说明.md)。

## 验证范围

官方 MCP Inspector 已验证工具发现。订阅导出和部署、回滚流程已用模拟数据验证。真实软路由安装仍待测试。新内核自动下载目前覆盖 x86_64 和 aarch64。

反馈时请贴系统版本、架构、工具名和去除敏感信息后的错误。订阅链接、生成的 YAML、节点凭据、路由器地址和 SSH 密钥请保留在本机。
