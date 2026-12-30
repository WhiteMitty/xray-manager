# 源码目录

改这里的文件，不要改根目录的 `xray-manager.sh`，它由 `build.sh` 自动合并生成。

| 文件 | 功能 |
|---|---|
| `start.sh` | 版本号、命令行参数、路径、全局变量，**总是最先** |
| `sni-pool.sh` | 伪装站点候选列表 |
| `sites.sh` | 伪装站点的检测、测速和选择 |
| `reality.sh` | REALITY、XHTTP、ML-DSA-65、shortID、限速、自检 |
| `hysteria.sh` | Hysteria 2：认证密码、混淆（Salamander、Gecko）、ECH、伪装响应、拥塞控制、链接参数 |
| `cert.sh` | 域名解析检查、真证书申请和自动续期 |
| `web.sh` | 伪装网页（模板和自己的 HTML），REALITY 偷自己 |
| `enc.sh` | VLESS-ENC |
| `shadowsocks.sh` | SS2022 和 SS-Rust |
| `landing.sh` | 落地链接解析和编辑 |
| `reverse.sh` | 反向代理：内网机器、端口映射、内网端配置、连接检测 |
| `egress.sh` | 出口、出站 IP、屏蔽域名 |
| `identity.sh` | UUID、HY2 附加身份 |
| `schemes.sh` | 安装方案 |
| `edit.sh` | 修改配置的页面和应用前预览 |
| `state.sh` | 配置的读取、保存和草稿 |
| `xray.sh` | Xray 核心下载、版本、配置生成 |
| `nginx.sh` | Nginx 前置 |
| `nodes.sh` | 分享链接和节点页面 |
| `install.sh` | 安装、应用修改、回滚配置 |
| `update.sh` | 更新核心和 Nginx |
| `migrate.sh` | 迁移：导出对齐的文本，重装后恢复相同节点 |
| `uninstall.sh` | 卸载 |
| `status.sh` | 运行状态和日志 |
| `services.sh` | systemd 服务和健康检查 |
| `firewall.sh` | UFW、firewalld |
| `bbr.sh` | BBR |
| `packages.sh` | 系统检测和 apt 软件包 |
| `network.sh` | 下载和公网 IP 探测 |
| `transaction.sh` | 操作锁、失败自动恢复 |
| `ui.sh` | 菜单、输入、界面显示 |
| `common.sh` | 公共小工具 |
| `main.sh` | 主页和入口，**总是最后** |

新增功能直接加一个 `.sh` 文件即可，`build.sh` 会自动合并进去。函数名不能重复。
