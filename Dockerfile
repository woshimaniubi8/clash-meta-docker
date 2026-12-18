# ---------------------------------------------------------------------------
# Clash Meta (mihomo) + Metacubexd WebUI  —— 单容器一体化镜像
#
# 内核：官方 metacubex/mihomo（不改一行内核代码）
# 面板：官方 MetaCubeX/metacubexd 静态发行包（构建时下载，由内核自带 http 服务托管）
# 本镜像只额外做三件事：装 curl/yq/envsubst、塞主题面板、塞离线 geodata。
# ---------------------------------------------------------------------------
ARG MIHOMO_IMAGE=metacubex/mihomo:v1.19.35
FROM ${MIHOMO_IMAGE}

ARG METACUBEXD_VERSION=v1.280.1
ARG GEO_RULES_TAG=latest

# 运行期依赖：curl(健康检查/拉订阅)、yq(改配置)、jq(URL 编码)、gettext(envsubst)、tzdata(时区)
RUN apk add --no-cache curl ca-certificates tzdata yq jq gettext \
 && mkdir -p /opt/metacubexd /opt/mihomo-defaults

# ---- WebUI：Metacubexd 官方发行包 -----------------------------------------
RUN set -eux; \
    curl -fsSL --retry 3 --connect-timeout 15 \
         -o /tmp/ui.tgz \
         "https://github.com/MetaCubeX/metacubexd/releases/download/${METACUBEXD_VERSION}/compressed-dist.tgz"; \
    tar -xzf /tmp/ui.tgz -C /opt/metacubexd; \
    rm -f /tmp/ui.tgz; \
    # 发行包里如果多套了一层目录，拉平
    if [ ! -f /opt/metacubexd/index.html ]; then \
        d="$(find /opt/metacubexd -maxdepth 1 -mindepth 1 -type d | head -n1)"; \
        cp -a "$d"/. /opt/metacubexd/; \
        rm -rf "$d"; \
    fi; \
    test -f /opt/metacubexd/index.html; \
    echo "${METACUBEXD_VERSION}" > /opt/metacubexd/.version

# 修 metacubexd 的默认后端地址：空字符串 -> 前端默认连 http://127.0.0.1:9090（远端访问会连错）。
# 指到 window.location.origin：从哪台机器打开面板，就连哪台机器的 9090。
RUN printf 'window.__METACUBEXD_CONFIG__ = { defaultBackendURL: window.location.origin, githubToken: "" }\n' \
      > /opt/metacubexd/config.js

# ---- 离线 geodata：避免首次启动再去 GitHub 拉（大陆容易失败）---------------
RUN for f in geoip.dat geosite.dat country.mmdb; do \
        curl -fsSL --retry 2 --connect-timeout 15 \
             -o "/opt/mihomo-defaults/$f" \
             "https://github.com/MetaCubeX/meta-rules-dat/releases/download/${GEO_RULES_TAG}/$f" \
        || rm -f "/opt/mihomo-defaults/$f"; \
    done; \
    ls -l /opt/mihomo-defaults || true

# ---- 入口与配置模板 --------------------------------------------------------
COPY docker/entrypoint.sh  /usr/local/bin/entrypoint.sh
COPY docker/healthcheck.sh /usr/local/bin/healthcheck.sh
COPY config/               /opt/config-template/

RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh

ENV TZ=Asia/Shanghai \
    LOG_LEVEL=info \
    SUB_MODE=auto \
    SUBSCRIPTION_INTERVAL=3600

VOLUME ["/root/.config/mihomo"]
EXPOSE 7890 9090

HEALTHCHECK --interval=30s --timeout=6s --start-period=25s --retries=3 \
    CMD ["/usr/local/bin/healthcheck.sh"]

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
