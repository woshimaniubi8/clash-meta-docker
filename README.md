# clash-meta-docker

[![build-image](https://github.com/woshimaniubi8/clash-meta-docker/actions/workflows/build-image.yml/badge.svg)](https://github.com/woshimaniubi8/clash-meta-docker/actions/workflows/build-image.yml)

一个容器跑起 **Clash Meta（mihomo 内核）+ Metacubexd 面板**，带 HTTP/SOCKS5 混合代理、WebUI、订阅自动拉取与热更新。

内核和面板都用官方现成货，本仓库只做容器化封装：

| 组件 | 来源 | 版本 |
|---|---|---|
| 内核 | `metacubex/mihomo`（官方镜像） | v1.19.35 |
| 面板 | `MetaCubeX/metacubexd`（官方发行包，构建时内置） | v1.280.1 |
| geodata | `MetaCubeX/meta-rules-dat`（构建时内置 geoip/geosite/mmdb） | latest |

## 特性

- **单容器**：代理 + 面板 + 订阅管理，一个 `docker compose up -d` 完事
- **7890 一个端口同时说 HTTP 和 SOCKS5**（`mixed-port`），客户端随便接
- **面板离线内置**：不依赖首次启动联网下载 UI，`http://<host>:9090/ui` 直接开
- **订阅自动拉取**：启动即拉，失败会用上一次的配置继续跑（不会因为机场抽风就起不来）
- **三种订阅模式**：`auto` / `provider` / `config`，整份配置或只取节点都行
- **config 模式定时热重载**：到点拉新订阅 → `PUT /configs` 热加载，不断连接
- **非 Clash 订阅**（裸 base64 / 通用分享链接）可挂 subconverter 自动转换
- **配置自检**：启动前跑 `mihomo -t`，配置写错直接报错退出，不会假活
- 容器 `HEALTHCHECK`、日志轮转、ulimit 调整齐活

## 目录结构

```
clash-meta-docker/
├── .github/workflows/
│   └── build-image.yml         # CI：构建 → 推 GHCR → 建 Release
├── docker-compose.yml          # 服务编排（clash + 可选 subconverter）
├── Dockerfile                  # 基于官方 mihomo 镜像，内置面板与 geodata
├── .env.example                # 环境变量模板（复制成 .env 用）
├── .env                        # 你本机的实际配置（已被 .gitignore 忽略）
├── config/
│   └── config.template.yaml    # provider 模式用的主配置模板（分组/规则/DNS 都在这）
└── docker/
    ├── entrypoint.sh           # 启动逻辑：种子 → 拉订阅 → 校验 → 起内核
    └── healthcheck.sh          # 健康检查
```

## 快速开始

```bash
# 1) 准备环境变量
cp .env.example .env

# 2) 编辑 .env：至少填 SUBSCRIPTION_URL，公网机器再填 CONTROLLER_SECRET
#    Windows 用记事本/VSCode 打开 .env 即可

# 3) 构建并启动
docker compose up -d --build

# 4) 看状态 / 日志
docker compose ps
docker compose logs -f --tail 50
```

启动成功后：

- WebUI 面板：<http://127.0.0.1:9090/ui>
- HTTP 代理：`127.0.0.1:7890`
- SOCKS5 代理：`127.0.0.1:7890`

> 用 `docker compose up -d --build` 是因为面板和 geodata 在构建期就打进镜像了；之后改配置只需要 `docker compose restart`，不用重建。

## 客户端怎么接

| 场景 | 填什么 |
|---|---|
| Clash Verge / Mihomo Party / ClashX | 订阅 URL 填面板里的订阅，或手动加 `HTTP` 代理 `host:7890` |
| Windows 系统代理 | `127.0.0.1:7890`（HTTP） |
| 浏览器 / 插件（SwitchyOmega） | HTTP: `host:7890`，SOCKS5: `host:7890`（socks5h） |
| 手机（同局域网） | 服务器 IP + 7890，记得把 `HOST_MIXED_PORT` 放开到防火墙 |
| 只让本机用 | compose 里把端口映射改成 `127.0.0.1:7890:7890` |

命令行自测（在跑 Docker 的机器上）：

```bash
# HTTP 代理
curl -x http://127.0.0.1:7890 https://api.ipify.org

# SOCKS5 代理（socks5h 让 DNS 也走代理）
curl --socks5-hostname 127.0.0.1:7890 https://api.ipify.org

# 两个出口 IP 应该一致，且和直连不同
curl https://api.ipify.org
```

## 订阅模式：auto / provider / config

`.env` 里的 `SUB_MODE` 决定订阅怎么用：

| 模式 | 行为 | 什么时候用 |
|---|---|---|
| `auto`（默认） | 订阅里同时有 `proxy-groups` + `rules` → 当整份配置用；否则只当节点池 | 懒得管，绝大多数机场订阅走这个 |
| `provider` | 只从订阅里取节点，分组/规则/DNS 全部用 `config/config.template.yaml` | 想自己控制分流规则、想改模板 |
| `config` | 强制整份订阅当配置，模板完全不参与 | 订阅本身就是精心调过的完整配置 |

`auto` 实测结果（两个订阅都属于「整份配置」型，会走 config 模式）：

- `https://dasho.xn--cp3a08l.com/api/v1/pq/2257d93b8d637ec6d5d7e45b1923e5dc` → config 模式，载入 10 个策略组、60+ 节点
- `https://cfpxy.qqaq.top/sub?token=b1a55f8c6b229dc7c53851cbc14a3e36` → config 模式，载入 9 个策略组、70+ 节点

换订阅只改 `.env` 里的 `SUBSCRIPTION_URL`，然后 `docker compose up -d --force-recreate`。

### 订阅什么时候刷新

- `provider` 模式：内核自己的 `proxy-providers.interval` 负责，`SUBSCRIPTION_INTERVAL` 秒拉一次
- `config` 模式：entrypoint 里的后台循环负责，到点下载 → 打补丁 → `PUT /configs` 热重载，不断线
- `SUBSCRIPTION_INTERVAL=0` 关闭自动刷新，改成手动：

```bash
# provider 模式：手动让内核立刻更新节点池
curl -X PUT http://127.0.0.1:9090/providers/proxies/sub

# config 模式：直接重启容器（会重新拉一次）
docker compose restart
```

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `SUBSCRIPTION_URL` | 空 | Clash 格式订阅地址；留空则用「全直连」占位配置启动（只能验证面板） |
| `SUB_MODE` | `auto` | `auto` / `provider` / `config` |
| `SUBSCRIPTION_INTERVAL` | `3600` | 订阅刷新间隔（秒），`0` = 关闭 |
| `SUB_CONVERTER_URL` | 空 | 订阅转换器地址，如 `http://subconverter:25500/sub` |
| `HOST_MIXED_PORT` | `7890` | 宿主机映射端口（HTTP+SOCKS5） |
| `HOST_WEBUI_PORT` | `9090` | 宿主机映射端口（面板+API） |
| `CONTROLLER_SECRET` | 空 | 面板/API 密码。**只要机器有公网 IP 就必须设** |
| `WEBUI_DEFAULT_BACKEND_URL` | 空（同源） | 覆盖面板默认后端地址；默认用 `window.location.origin`，一般不用设 |
| `LOG_LEVEL` | `info` | `silent` / `error` / `warning` / `info` / `debug` |
| `IPV6` | `false` | 内核是否启用 IPv6 |
| `MIHOMO_IMAGE` | `metacubex/mihomo:v1.19.35` | 基础镜像，想升级改这里再 `--build` |
| `METACUBEXD_VERSION` | `v1.280.1` | 面板版本（GitHub release tag） |
| `TZ` | `Asia/Shanghai` | 时区 |

## 自定义分流规则（provider 模式）

改 `config/config.template.yaml`，然后：

```bash
docker compose restart
```

模板里几个关键块：

- `proxy-providers.sub`：订阅来源、刷新间隔、健康检查
- `proxy-groups`：`🚀 节点选择` / `♻️ 自动选择` / `🎯 全球直连`
- `rules`：`GEOIP,CN` 走直连，其余走代理；想加域名规则直接往 `rules` 里塞
- `dns`：fake-ip 模式，国内 DoH + 国外 DoH 兜底

改完模板最稳的验证方式：`docker compose logs --tail 30`，entrypoint 会打印 `mihomo -t` 的校验结果。

## 自带整份配置

不想让容器管订阅的，把完整 Clash 配置放到 `config/config.yaml`，容器会：

1. 优先用它（忽略 `SUBSCRIPTION_URL`）
2. 强制改掉 `mixed-port` / `external-controller` / `external-ui` / `secret` / `allow-lan`
3. 删掉 `tun` / `redir-port` / `tproxy-port` 这些容器里跑不了的段
4. 校验通过后启动

## 订阅不是 Clash 格式怎么办

裸 base64 或 `ss://`、`vmess://` 分享链接列表，直接扔进来会拉不动。两条路：

**A. 用自带的 subconverter（compose 里已备好，默认不启动）**

```bash
# .env
SUB_CONVERTER_URL=http://subconverter:25500/sub

# 启动时带上 convert profile
docker compose --profile convert up -d
```

**B. 用你自己的转换器**

`SUB_CONVERTER_URL` 填任意 subconverter 实例的 `/sub` 地址即可；entrypoint 会自己拼
`target=clash&url=<编码后的订阅>&refresh=true`。

## 常用运维

```bash
docker compose logs -f --tail 100     # 实时日志
docker compose restart                # 改完 .env / 模板后重启
docker compose down                   # 停掉（保留数据卷）
docker compose down -v                # 连数据卷一起清（节点池缓存、面板记忆全没）
docker compose build --pull           # 拉新版基础镜像后重建
docker compose up -d --build --force-recreate   # 改完 Dockerfile/.env 后彻底重建

# 升级面板版本
docker compose build --build-arg METACUBEXD_VERSION=v1.280.1
```

进容器翻配置：

```bash
docker compose exec clash sh
cat /root/.config/mihomo/config.yaml    # 实际生效的配置（补丁后的）
ls /root/.config/mihomo/providers       # provider 模式下拉下来的节点池
```

## GitHub Actions 自动构建（GHCR + Release）

仓库自带 [`.github/workflows/build-image.yml`](.github/workflows/build-image.yml)，推上去就能自动出镜像和 Release，不用本地构建。

**触发方式**

| 触发 | 行为 |
|---|---|
| push `main` | 构建 amd64 + arm64，推 GHCR（`latest` / 组合版本 / `sha-xxxxxxx`），**不**建 Release |
| push `v*` tag（如 `v1.0.0`） | 同上，并用该 tag 建 Release |
| 每天 03:17 UTC（cron） | 查上游 mihomo / metacubexd 有没有新版本，有新版本才构建 + 建 Release；版本没变直接跳过 |
| 手动 `workflow_dispatch` | 可指定 `mihomo_image` / `metacubexd_version` 强制重建，可选是否建 Release |

**镜像地址**

```
ghcr.io/woshimaniubi8/clash-meta-docker:latest
ghcr.io/woshimaniubi8/clash-meta-docker:mihomo-v1.19.35-mcxd-v1.280.1
ghcr.io/woshimaniubi8/clash-meta-docker:sha-048231b
```

拉取（包设为 private 时先登录）：

```bash
echo $CR_PAT | docker login ghcr.io -u <你的GitHub用户名> --password-stdin
docker pull ghcr.io/woshimaniubi8/clash-meta-docker:latest
```

> 想公开拉取：GitHub → 你的头像 → Your packages → `clash-meta-docker` → Package settings → Change visibility → Public。

**用镜像部署（不 build）**

把 `docker-compose.yml` 里的

```yaml
    build:
      context: .
      args: ...
```

删掉，换成：

```yaml
    image: ghcr.io/woshimaniubi8/clash-meta-docker:latest
```

其余不变，`docker compose up -d` 即可。

现成的纯镜像版 compose 直接抄 [`examples/docker-compose.ghcr.yml`](examples/docker-compose.ghcr.yml)，只要改 `SUBSCRIPTION_URL` 和 `CONTROLLER_SECRET`：

```bash
docker compose -f examples/docker-compose.ghcr.yml up -d
```

**Release 里有什么**

每次 tag push / 定时发现新版本，都会建一个 Release（tag 名如 `mihomo-v1.19.35-mcxd-v1.280.1`），附带：

- `clash-meta-docker-<版本>.zip`：compose + Dockerfile + 配置模板 + entrypoint + README 的完整部署包
- 同名 `.zip.sha256` 校验文件
- 说明正文：上游版本、镜像地址、digest、拉取与启动命令

**可选：同时推 Docker Hub**

在仓库 Settings → Secrets and variables → Actions 里加：

- `DOCKERHUB_USERNAME`
- `DOCKERHUB_TOKEN`（Docker Hub 的 access token）

workflow 会自动多推一份 `docker.io/<用户名>/clash-meta:latest`；不配就只推 GHCR。

**验证 workflow 配置**

```bash
docker run --rm -v "$PWD:/repo:ro" -w /repo rhysd/actionlint:latest
```

## 排错

**容器起不来，日志里 `配置校验失败`**
entrypoint 会把 `mihomo -t` 的原始报错打出来（缩进、字段名都会指出来）。90% 是订阅里的字段内核不认，或者模板被改坏了。先用 `config/config.yaml` 带一份已知能跑的配置排除变量。

**`下载订阅失败` / 一直用旧配置**
容器会打印 warn 并沿用上一次拉到的配置继续跑。检查：订阅地址是否过期、机场是否限制了 UA/地区、容器能不能出网：

```bash
docker compose exec clash curl -sI https://www.gstatic.com/generate_204
```

**`订阅内容不是 Clash YAML`**
说明拿到的是 base64/HTML（或者被墙返回了错误页）。用上面的 subconverter 方案。

**面板能开但节点是空的**
看 `docker compose logs` 里是 `provider` 还是 `config` 模式：
- `provider` 模式下节点来自 `proxy-providers.sub`，先确认容器能拉到订阅
- `config` 模式下节点来自订阅本身，检查订阅里 `proxies` 是不是空

**端口被占用**
改 `.env` 的 `HOST_MIXED_PORT` / `HOST_WEBUI_PORT` 即可，容器内端口不用动。

**`docker compose build` 卡在拉基础镜像**
Docker Hub 走 IPv6 超时是常见坑。给 Docker 配 registry mirror，或者先手动 `docker pull metacubex/mihomo:v1.19.35` 再 build（本地已有 tag 时构建会直接复用）。

**面板打开要求填地址/密钥**
Metacubexd 不是登录式的面板：设了 `CONTROLLER_SECRET` 后，第一次打开会停在 Connect 页，把 Secret 框填上再点 Connect（以后浏览器会记住）。`defaultBackendURL` 已在镜像里改成 `window.location.origin`，所以 Endpoint URL 默认就是你打开面板用的那个地址，不用手填。

**面板切换节点没反应 / 看不到连接和流量 / 设了密码也不提示输入密码**

这是 metacubexd 的默认后端地址坑：它自带的 `config.js` 里 `defaultBackendURL` 为空，前端默认连 `http://127.0.0.1:9090`。如果你不是在这台 Docker 机器上用 `127.0.0.1` 打开，而是从别的电脑/手机访问 `http://<服务器>:9090/ui`，面板连的其实是「你自己这台电脑的 9090」——没服务就连不上，要是有本地 Clash 在跑，你看到的节点列表和切换动作全是在操作本地那个 Clash，跟这个容器没关系（设了 `CONTROLLER_SECRET` 也不会弹密码，因为根本没连到容器）。

镜像已修：entrypoint 每次启动会把 `ui/config.js` 的 `defaultBackendURL` 写成 `window.location.origin`，从哪台机器打开就连哪台机器的 9090。

> 旧浏览器里已经存过 `http://127.0.0.1:9090` 这个端点的，升级镜像后还需要：面板左下角进 `#/setup`（或设置里的端点列表）把旧端点删掉 / 改成 `http://<服务器>:9090`，或者清一下该站点的 localStorage，然后刷新。

另一个坑：点过面板左上角 **Running Mode** 变成 `Global` 的话，所有流量只走 `GLOBAL` 那一个组，你改「🚀节点选择」等分组里的节点对流量不起作用。切回 `Rule` 即可（重启容器或订阅热重载也会重置回 rule，因为配置里写死 `mode: rule`）。

## 安全提醒

- **9090 暴露到公网 = 把你的代理控制权交出去**。必须设 `CONTROLLER_SECRET`（随机长串），或者只在本地/内网映射
- **7890 默认 `allow-lan: true`**，方便局域网设备用；公网机器请用防火墙限制来源，或改成 `127.0.0.1:7890:7890`
- 订阅链接本身就是凭证，别提交进 git（`.env` 已在 `.gitignore` 里）
- 容器以 root 跑（mihomo 官方镜像默认行为），需要更强隔离就加 `read_only` + `tmpfs`，或者干脆只在内网用

## 已验证

在 Docker 29.10.1 / Compose v5.8.1 上实测通过：

- 构建：官方 mihomo v1.19.35 + metacubexd v1.280.1 + 离线 geodata 全部打进镜像
- 订阅 A（config 模式）：10 个策略组、60+ 节点，HTTP/SOCKS5 出口 IP 与直连不同
- 订阅 B（config 模式）：9 个策略组、70+ 节点，同样连通
- provider 模式：模板渲染正确，节点池 64 个节点，分组按模板走
- config 模式热刷新：`SUBSCRIPTION_INTERVAL=20` 连续两次 `订阅已刷新并热重载`，期间代理不掉
- 非 Clash 订阅（base64）→ subconverter → 正常出节点
- 无订阅兜底：全直连配置，面板照常可开
- `CONTROLLER_SECRET` 生效：无密钥 401，带密钥 200
- 远端打开面板（`http://<LAN-IP>:9090/ui`，非 127.0.0.1）：修复前默认连 127.0.0.1:9090，修复后 `Connected to: http://<LAN-IP>:9090` 自动连上；设 Secret 时停在 Connect 页并要求填 Secret，填完进面板，Running Mode 显示 Rule
