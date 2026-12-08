# vps-node-provisioning

一套新 VPS 的节点栈一键部署脚本：komari 探针 + sing-box(Reality / WS-TLS / Hysteria2 / SOCKS5) + nginx + Argo 隧道。

## 用法

一条命令跑起来（先演练看清它要做什么）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/qianhu111/vps-node-provisioning/main/provision-node.sh) -i --dry-run
```

确认没问题后去掉 `--dry-run` 正式执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/qianhu111/vps-node-provisioning/main/provision-node.sh)
```

不想用管道执行的，可以先落盘再跑（`--help` 更好用）：

```bash
curl -fsSLO https://raw.githubusercontent.com/qianhu111/vps-node-provisioning/main/provision-node.sh
chmod +x provision-node.sh
./provision-node.sh -i --dry-run
```

参数模式（适合自动化，不进入问答）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/qianhu111/vps-node-provisioning/main/provision-node.sh) \
  --panel https://panel.example.com --name jp \
  --host jp.example.com --tunnel named --yes
```

> `bash <(curl …)` 里 `$0` 是 `/dev/fd/NN` 而非真实文件——脚本已做兼容，`--help` 和交互模式都正常。

## 它会做什么

1. 预检：架构、发行版、init 系统、内存
2. 装依赖（Alpine 用 apk，Debian 用 apt）
3. komari 探针：token 只从 600 权限文件读，装完即销毁
4. sing-box：下载对应架构二进制，生成 UUID / Reality 密钥对 / 自签证书，写分片配置并 `check`
5. nginx：仅在 WS 路径上反代，其余请求 404
6. Argo：named 用固定域名，quick 用临时域名，none 不装
7. 注册为 openrc / systemd 服务
8. 验收：端口监听、隧道域名、WS 握手、输出节点链接

## 要点

- **幂等**：重复执行复用 `params.env`，不会重算 UUID / 密钥 / SOCKS 密码
- **secret 不进命令行**：token 走文件，交互模式下 `read -s` 输入
- **Argo 授权必须人工**：脚本会打印 URL 停下来等你点 Authorize，这一步无法自动
- **演练模式**：`--dry-run` 全程零写入

## 测试环境

| 系统 | 结果 |
|---|---|
| Alpine 3.22 / arm64 / openrc | 真实生成 + 服务重启 + 外部 WS 握手 101 |
| Debian 13 / x86_64 / systemd | 通过（dry-run） |

未覆盖 RHEL 系与纯 IPv6 环境。

## 免责

脚本会写 `/etc/sing-box`、`/etc/cloudflared`、`/etc/komari` 并注册系统服务。先在 `--dry-run` 里看清它要做什么，再上生产机。
