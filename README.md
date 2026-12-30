# xray-manager

Xray 一键安装与管理脚本，支持 REALITY、VLESS-ENC 和 Shadowsocks 2022，全程中文菜单操作。

## 环境

- Debian / Ubuntu（使用 systemd）
- root 权限

## 安装

curl：

```shell
curl -fsSL -o xray-manager.sh https://raw.githubusercontent.com/WhiteMitty/xray-manager/main/xray-manager.sh && bash xray-manager.sh
```

wget：

```shell
wget -qO xray-manager.sh https://raw.githubusercontent.com/WhiteMitty/xray-manager/main/xray-manager.sh && bash xray-manager.sh
```

安装后输入 `zxray` 打开管理菜单，更新和卸载也在菜单中。
## 特点

- 复用端口多落地，可直接粘贴订阅进行服务端链式代理。
- 如果机器有双栈，支持搭建基于 XHTTP 的双栈分离 Reality。
- Reality 默认做了防偷，出口 IP 默认禁私网、邮局等网段、端口，可选择性禁止域名。

## 说明

自用脚本，交互诡异，功能有限，技术捉急，随缘更新，安全成谜。

## 许可证

[MIT](LICENSE)
