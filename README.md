# feilian-docker

将**官方 Linux 飞连客户端**（ARM64 / AMD64）隔离在零宿主机挂载的 Docker 容器中运行，仅向本机 `127.0.0.1` 暴露 SOCKS5 / HTTP 代理与 noVNC 登录界面，宿主机彻底告别飞连常驻进程、`root` 守护服务、Network Extension 与本地文件扫描。

## 架构概览

```mermaid
flowchart LR
  Host[宿主机应用 / 浏览器] --> Proxy[本机分流代理<br/>Clash / mihomo / Bowel]
  Proxy -->|普通流量| Net[正常上网]
  Proxy -->|内网域名 / CIDR| Socks[127.0.0.1:1088<br/>容器 microsocks<br/>uid=socks]
  Socks -->|iptables 强制仅允许 utun| Tun[官方飞连 utun 隧道<br/>corplink-service]
  Socks -.->|禁止经 eth0 回流<br/>TCP RST 防死循环| X[拦截]
  Tun --> Corp[公司内网]
  Browser[浏览器 http://127.0.0.1:6080] --> NoVNC[noVNC + Xvfb + Chromium<br/>SSO / 扫码登录与回调]
```

## 核心设计

| 设计点 | 实现方式 | 解决的问题 |
| --- | --- | --- |
| **零宿主机文件可见** | 仅使用 Docker 命名卷（`feilian-home` / `feilian-data` / `feilian-logs`），不挂载任何宿主机目录；不使用 `--privileged`，仅授予 `NET_ADMIN`、`NET_RAW` 与 `/dev/net/tun` | 隔离飞连进程与文件扫描；避免 OrbStack Linux VM 默认 `/mnt/mac` 暴露宿主机全盘 |
| **防代理死循环 Kill-Switch** | `microsocks` / `tinyproxy` 以独立用户 `socks`（uid `1001`）运行，`iptables` 链 `FEILIAN_SOCKS_KS` 禁止该用户经 `eth0` 新建连接 | 防止未命中飞连分流规则的流量回流到宿主机代理形成死循环并耗尽本机端口 |
| **容器独立 DNS** | `docker-compose.yml` 显式配置 `dns: [223.5.5.5, 8.8.8.8]` | 避免容器解析经 Docker 转发命中宿主机 TUN Fake-IP（`198.18.x.x`） |
| **内置 SSO 浏览器与回调** | 容器内预装 Debian 原生 `chromium`、`xdg-open` 封装与 Chromium 托管策略 | 点击飞书 / IdP 一键登录时正常弹出登录页，并自动触发 `corplink://` 回调完成登录 |
| **防自删 + 完整会话持久化** | 向 `dpkg` 注册 `com.volcengine.feilian` 并空置 `post_uninstall.sh`；在独立目录持久化 `machine-id`、`device.conf`、`.config.json`、`vpn.conf` 等全部状态并清理残留 `SingletonLock` | 防止 `corplink-service` 误判卸载执行 `rm -rf`；保证 OrbStack 重启或重建容器后登录态不丢 |

## 打包与部署步骤

### 1. 准备容器环境

- macOS 推荐使用 [OrbStack](https://orbstack.dev/)（`brew install --cask orbstack`）或 Docker Desktop；Linux 直接使用 Docker Engine。
- **注意**：不要把官方飞连直接装在 OrbStack Linux VM 裸系统里（VM 默认把 macOS 全盘挂在 `/mnt/mac`），必须运行在无宿主机挂载的 Docker 容器中。

### 2. 下载官方 Linux 安装包

从火山引擎飞连官网下载对应架构的 Linux `.deb` 安装包（Apple Silicon 选 `arm64`，Intel/AMD 选 `amd64`），放到项目的 `dist/` 目录：

```bash
git clone git@github.com:taotao7/feilian-docker.git
cd feilian-docker
cp /path/to/FeiLian_Linux_*.deb dist/
```

### 3. （可选）配置环境变量

```bash
cp .env.example .env
# 可按需填入 COMPANY_ID（企业识别码）；留空则在登录页手动输入
```

### 4. 构建并启动容器

```bash
docker compose up -d --build
```

暴露端口（全部仅绑定 `127.0.0.1`）：

| 端口 | 用途 |
| --- | --- |
| `127.0.0.1:6080` | noVNC 网页桌面（官方飞连 GUI + SSO 登录浏览器） |
| `127.0.0.1:1088` | SOCKS5 代理（仅走飞连 `utun`） |
| `127.0.0.1:8888` | HTTP 代理（仅走飞连 `utun`） |

验证隔离与运行状态：

```bash
docker ps --filter name=feilian-official
docker exec feilian-official ls /Users /mnt/mac 2>&1   # 应提示 No such file or directory
```

### 5. 登录官方飞连

1. 浏览器打开 `http://127.0.0.1:6080/`。
2. 输入企业识别码，点击账号密码或飞书 / SSO 一键登录（容器内会自动弹出 Chromium 完成授权并回调飞连）。
3. 在飞连界面连接 VPN 节点。

### 6. 宿主机代理客户端分流

参考 `proxy-provider.example.yaml` 在本机 Clash / mihomo / Bowel 中添加本地 SOCKS5 节点：

```yaml
proxies:
  - name: "FeiLian-Docker"
    type: socks5
    server: 127.0.0.1
    port: 1088
    udp: false
```

分流规则建议：

- 新建独立策略组（如 `Corp-VPN`）固定指向 `FeiLian-Docker`，仅将公司内网域名与内网网段路由到该组，例如：
  - `DOMAIN-SUFFIX,corp.example.com,Corp-VPN`
  - `IP-CIDR,10.0.0.0/8,Corp-VPN,no-resolve`
- **务必**将 `DOMAIN-SUFFIX,feilian.cn`（以及企业登录域名）设为 `DIRECT`，并避免将 `FeiLian-Docker` 加入默认出站或测速自动选择组。

测试连通性：

```bash
curl --socks5-hostname 127.0.0.1:1088 -I https://your-internal-site.example.com/
```

## 清理宿主机原有 macOS 飞连（可选）

确认容器代理可用后，可彻底卸载宿主机上的 macOS 官方飞连（按需逐段执行）：

```bash
# 1. 停止并卸载系统守护进程
sudo launchctl bootout system /Library/LaunchDaemons/com.volcengine.corplink*.plist 2>/dev/null || true
sudo rm -f /Library/LaunchDaemons/com.volcengine.corplink*.plist \
           /Library/LaunchAgents/com.volcengine.corplink*.plist

# 2. 解除只读标记并删除应用与系统数据（需终端具备完全磁盘访问权限）
sudo chflags -R noschg /Applications/CorpLink.app /Library/CorpLink 2>/dev/null || true
sudo rm -rf /Applications/CorpLink.app /Library/CorpLink \
            ~/Library/Application\ Support/CorpLink \
            ~/Library/Caches/com.volcengine.corplink* \
            ~/Library/Preferences/com.volcengine.corplink*.plist

# 3. 确认已无残留进程
pgrep -afil 'corplink|feilian' || echo "clean"
```

## 常见问题

- **访问某个已加入宿主机分流的域名立即断开（TLS error / connection reset）**：
  说明该域名不在飞连服务端下发的分流域名/路由清单内（且未启用全局模式），容器内 `FEILIAN_SOCKS_KS` 主动拦截了走 `eth0` 的非隧道出站。需在飞连切换全局模式，或联系运维将该域名加入飞连分流白名单。
- **更新官方飞连版本**：
  替换 `dist/FeiLian_Linux_*.deb` 后重新执行 `docker compose up -d --build` 即可，登录状态与设备 ID 会从 `feilian-data` / `feilian-home` 自动恢复。
