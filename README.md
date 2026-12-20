# sing-box 一键部署

一个 Bash 安装脚本，适用于 Debian、Ubuntu、RHEL 系和 Alpine。支持在同一台机器部署多个 Shadowsocks、Hysteria2、TUIC、VLESS Reality 和 AnyTLS Reality 入站，并在管理面板里为单个入站设置 Google / Gemini 分流。

## 安装

```bash
curl -fL https://raw.githubusercontent.com/tuwt/singbox-deploy/main/install-singbox.sh -o install-singbox.sh &&
  sudo bash install-singbox.sh
```

如果已经是 `root`，可省略 `sudo`。请先下载脚本再运行，安装向导需要从终端读取输入。

协议支持多选。例如，输入 `1 2 4x2` 会创建一个 Shadowsocks、一个 Hysteria2 和两个 VLESS Reality 入站。端口和客户端凭据默认自动生成，也可以自定义。每个实例都有自己的客户端链接。

## 管理现有部署

运行 `sudo sb` 打开管理面板；如果系统已有同名命令，使用 `sudo /usr/local/bin/singbox-deploy-sb`。面板会自动识别直出节点或线路中转机，支持新增、复制、改端口、删除和导出入站，修改连接域名与节点后缀，查看运行状态与日志（含实时跟踪），测试分流出口连通性，更新 sing-box 或生成线路机安装脚本。

也支持常用的快捷命令：

- `sudo sb uri [tag]` — 输出全部或指定入站的客户端链接
- `sudo sb add` — 直接进入新增入站流程
- `sudo sb status` / `start` / `stop` / `restart` — 查看状态或控制服务
- `sudo sb log [-f]` — 查看最近日志（加 `-f` 实时跟踪）
- `sudo sb test` — 测试所有 Google / Gemini 分流出口连通性
- `sudo sb update` — 更新 sing-box

**再次运行安装器不会默认覆盖配置。** 选择「新增入站」或「管理现有入站或 Google / Gemini 出口」可保留原有节点。只有选择「全量重建」并确认后才会替换配置；脚本会显示备份目录。

## Google / Gemini 分流

直出部署在配置入站后询问是否开启分流，默认关闭。线路中转机不启用这套分流。启用后可添加多个命名的 Shadowsocks 出口，隐藏粘贴 `ss://` 链接，或手动填写连接信息。添加或更新出口时会自动回显脱敏摘要（不含密码）并检验连通性：本机已安装 `sing-box` 时通过临时本地代理测试 Google 连通与延迟，首次安装未装 `sing-box` 时先测 TCP 可达并在部署完成后自动补跑完整测试。检测失败时会提示原因，可选择重填、重试或忽略保留。

每个入站可以选择：

- **继承默认出口**：更改默认出口时，这些入站会跟随切换。
- **指定出口**：多个入站可以共用同一个出口，也可以分别绑定不同出口。
- **直连（不分流）**：该入站的 Google / Gemini 流量也直连。

例如，要把 `vless-2` 的分流改到新出口，打开 **管理面板 → Google / Gemini 分流 → 新增出口并绑定**，添加出口、选中 `vless-2`（也支持一次多选如 `1 3`、`1,3` 或 `all`），查看预览后确认。其他入站和原客户端链接不变，已有默认出口也不会被替换。如果这是第一个出口，它会成为默认出口，但不会自动开启其他入站的分流。未命中规则的流量仍走直连；分流出口故障时不会自动切换或回退到直连。

## 文件位置

- sing-box 配置：`/etc/sing-box/config.json`
- 客户端链接：`/etc/sing-box/uris.txt`，也可在管理面板查看或导出单个入站

配置、客户端链接和部署备份可能包含凭据，请勿公开分享。
