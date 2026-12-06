# OpenClash MCP

本地 MCP 通过标准输入输出与客户端通信。运行它的电脑需要能访问路由器，并具备 Ruby、OpenSSH 和 curl。它复用本目录的通用分流模板。

## 接入 Agent

在支持本地 stdio MCP 的客户端添加一个服务器。以下是采用 `mcpServers` 配置格式的客户端示例，路径按安装位置修改。其他客户端使用相同的启动命令和参数。

```json
{
  "mcpServers": {
    "openclash": {
      "command": "/usr/bin/ruby",
      "args": ["/绝对路径/openclash-mcp/mcp_server.rb"]
    }
  }
}
```

默认可检查路由器、生成 YAML、预览部署。需要允许部署时，在该服务器的本地环境变量中设置 `OPENCLASH_MCP_ALLOW_WRITE=1`。部署和回滚调用还需要 `confirm: true`。支持的协议版本为 `2024-11-05`、`2025-03-26`、`2025-06-18` 和 `2025-11-25`。

迁移到另一台电脑时，复制整个 `config-manager` 目录。通用模板随目录附带。若需要读取自己的其他模板，将 `OPENCLASH_MCP_TEMPLATES` 指向存放 YAML 的目录。

## 路由器接入

在本机先验证管理员 SSH 能通过密钥登录，并核对主机指纹。如果路由器使用非默认端口或专用密钥，可以在本机 SSH 配置中设置别名，再将别名交给 Agent。MCP 使用 root 用户、SSH 批处理模式和严格主机密钥检查。

首版识别 OpenWrt 和 ImmortalWrt。已有 OpenClash 会被复用。全新部署根据路由器的包管理器从官方发布下载对应的 `.ipk` 或 `.apk`，并核对发布元数据中的 SHA-256。新内核的自动下载支持 x86_64 和 aarch64。软件源需要可用，并能满足插件依赖。

## 调用顺序

1. `inspect_router` 读取路由器版本、架构、包管理器和 OpenClash 状态。
2. `preview_subscription` 接收 Clash / Mihomo HTTPS 订阅地址。默认使用通用模板，返回票据以及建议的节点分组。
3. `generate_yaml` 接收票据。可以通过 `assignments` 覆盖分组选择。结果返回私有本地文件路径和 `yaml_id`。
4. `plan_deploy` 接收路由器地址和 `yaml_id`，返回计划编号、安装包、配置路径，以及本次拟更改的 OpenClash 设置。计划有效期为十分钟。
5. 用户核对计划后调用 `apply_deploy`。服务会先备份，再用 Mihomo 校验 YAML，随后启用配置并检查服务进程和当前配置路径。
6. 需要恢复时，调用 `rollback_deploy`，提交部署返回的回滚编号。回滚按部署顺序进行，较旧的编号不能覆盖更新的部署。依赖包和下载的内核文件可能保留。

导出的 YAML 和本地回滚记录默认在 `~/.openclash-mcp` 下，可以用 `OPENCLASH_MCP_STATE` 指定目录。YAML 含有节点凭据。工具结果仅返回文件路径。配置中的节点连通性和实际分流需要在路由器上另行验证。

## OpenClash 如何与 YAML 配合

默认使用 `setup_profile: "yaml"`。部署计划会显示每个会修改的插件选项和修改前的值，确认后才应用。

| 项目 | 通用模板的部署行为 |
| --- | --- |
| 分流模式 | 选择规则模式，让 YAML 的分流规则生效。 |
| Fake-IP 和接管方式 | 依据 YAML 使用 Fake-IP，保留已有 TUN 或混合模式对应的接管方式。 |
| DNS | 启用 DNS 接管，保留已选的防火墙转发方式，关闭插件的自定义 DNS 覆写，并按 YAML 设置 DNS 遵循规则。 |
| 区域 IP 绕过、IPv6、自定义分流 | 保留路由器的现有值。检查结果会指出这些选项可能对实际分流的影响。 |

若路由器已经调试过，可在 `plan_deploy` 中指定 `setup_profile: "preserve"`。它会切换配置文件并启动 OpenClash，沿用这些插件选项。

部署后，用一台接入软路由的设备测试。先确认网页连通和 DNS 解析，再在 OpenClash 面板核对微信图床、多邻国、普通 Google 和 AI 服务的分流。若启用了大陆 IP 绕过，直连流量可能跳过内核。可查看防火墙命中计数。启用了 IPv6 时，单独验证 IPv6 连接。服务启动检查只能确认服务和配置，实际节点连通性需要从客户端验证。

## 分享和隐私

分享发布包即可。用户原始 YAML、导出文件、回滚记录和 SSH 密钥单独保存在本机。订阅 URL 和路由器地址如果作为 MCP 参数传入，客户端可能记录这些参数。订阅 URL 会发送给订阅服务商，部署安装包时会访问 GitHub，部署配置会通过 SSH 上传给所选路由器。
