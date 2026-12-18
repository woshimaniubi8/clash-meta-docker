#!/bin/sh
# ---------------------------------------------------------------------------
# clash-meta-docker entrypoint
#
#   1. 落盘离线 geodata / WebUI（仅首次或版本变化时）
#   2. 决定配置来源：/config/config.yaml > 订阅 > 全直连占位
#   3. 校验配置（mihomo -t），失败报错退出（不会静默半死）
#   4. config 模式下起定时刷新循环，热重载订阅（不掉连接）
#   5. exec 内核
# ---------------------------------------------------------------------------
set -eu

# 容器内固定端口；对外端口在 docker-compose.yml 里改 HOST_* 即可
MIXED_PORT=7890
CTRL_PORT=9090

HOME_DIR=/root/.config/mihomo
SRC_DIR=/config
[ -d "$SRC_DIR" ] || SRC_DIR=/opt/config-template

UI_SRC=/opt/metacubexd
UI_PATH="$HOME_DIR/ui"          # 必须在 home 目录内，mihomo 不允许 external-ui 指到外面
CONF="$HOME_DIR/config.yaml"
SUBFILE="$HOME_DIR/.sub.raw"

LOG_LEVEL=${LOG_LEVEL:-info}
IPV6=${IPV6:-false}
CONTROLLER_SECRET=${CONTROLLER_SECRET:-}
SUBSCRIPTION_URL=${SUBSCRIPTION_URL:-}
SUBSCRIPTION_INTERVAL=${SUBSCRIPTION_INTERVAL:-3600}
SUB_MODE=${SUB_MODE:-auto}
SUB_CONVERTER_URL=${SUB_CONVERTER_URL:-}

export MIXED_PORT CTRL_PORT UI_PATH LOG_LEVEL IPV6 CONTROLLER_SECRET \
       SUBSCRIPTION_URL SUBSCRIPTION_INTERVAL SUB_MODE SUB_CONVERTER_URL

log()  { printf '[entrypoint] %s\n' "$*" >&2; }
warn() { printf '[entrypoint][warn] %s\n' "$*" >&2; }
die()  { printf '[entrypoint][fatal] %s\n' "$*" >&2; exit 1; }

mkdir -p "$HOME_DIR/providers" "$HOME_DIR/rules"

# ---------------------------------------------------------------------------
# 1. 离线 geodata 种子
# ---------------------------------------------------------------------------
for f in geoip.dat geosite.dat country.mmdb; do
    if [ ! -s "$HOME_DIR/$f" ] && [ -s "/opt/mihomo-defaults/$f" ]; then
        cp -f "/opt/mihomo-defaults/$f" "$HOME_DIR/$f" && log "seeded geodata: $f"
    fi
done

# ---------------------------------------------------------------------------
# 1.1 WebUI 面板落盘（版本变了自动覆盖）
# ---------------------------------------------------------------------------
ui_ver_src=$(cat "$UI_SRC/.version" 2>/dev/null || echo unknown)
ui_ver_dst=$(cat "$UI_PATH/.version" 2>/dev/null || echo none)
if [ "$ui_ver_src" != "$ui_ver_dst" ] || [ ! -f "$UI_PATH/index.html" ]; then
    rm -rf "$UI_PATH"
    cp -a "$UI_SRC" "$UI_PATH"
    log "seeded webui: metacubexd $ui_ver_src"
fi

# ---------------------------------------------------------------------------
# 1.2 修 metacubexd 的默认后端地址
#     它自带 config.js 的 defaultBackendURL 是空 -> 前端默认连 http://127.0.0.1:9090。
#     从另一台机器打开面板时，这地址指向的是「访客自己电脑的 9050」，不是容器，
#     结果就是面板连不上/连到别的 Clash。这里改成当前访问的 origin（同源），
#     于是 http://server:9090/ui 打开就连 http://server:9090，手机也一样。
#     想写死别处可用环境变量 WEBUI_DEFAULT_BACKEND_URL 覆盖。
# ---------------------------------------------------------------------------
if [ -n "${WEBUI_DEFAULT_BACKEND_URL:-}" ]; then
    printf "window.__METACUBEXD_CONFIG__ = {\n  defaultBackendURL: '%s',\n  githubToken: '',\n}\n" \
        "$WEBUI_DEFAULT_BACKEND_URL" > "$UI_PATH/config.js"
else
    cat > "$UI_PATH/config.js" <<'EOF'
window.__METACUBEXD_CONFIG__ = {
  defaultBackendURL: window.location.origin,
  githubToken: '',
}
EOF
fi

# ---------------------------------------------------------------------------
# 工具函数
# ---------------------------------------------------------------------------
fetch() { # fetch <url> <outfile>
    curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 90 \
         -A 'clash.meta' -H 'Accept: */*' "$1" -o "$2"
}

is_clash_config() { # 至少要有 proxies，才可能是 Clash 系配置
    yq -e '.proxies' "$1" >/dev/null 2>&1
}

# 把任意来源的配置改造成「容器里能跑」的形态：统一端口、开 LAN、挂 UI、清掉 TUN
apply_kernel_overrides() { # apply_kernel_overrides <file>
    # 注意：yq 的 env() 遇到空值会报错，字符串一律用 strenv()
    yq -i '
          .["mixed-port"] = (strenv(MIXED_PORT) | tonumber)
        | del(.port, .["socks-port"], .["redir-port"], .["tproxy-port"],
              .["external-controller-tls"], .tun)
        | .["allow-lan"] = true
        | .["bind-address"] = "*"
        | .["external-controller"] = ("0.0.0.0:" + strenv(CTRL_PORT))
        | .["external-ui"] = strenv(UI_PATH)
        | del(.["external-ui-name"])   # 不交给内核自动下载，面板已内置
        | del(.["global-client-fingerprint"])
        | .secret = strenv(CONTROLLER_SECRET)
        | .["external-controller-cors"] = {"allow-origins": ["*"], "allow-private-network": true}
        | .["log-level"] = strenv(LOG_LEVEL)
        | .mode = "rule"
    ' "$1"
}

# 拉订阅到 $SUBFILE，必要时走转换器；成功时把可用地址写进 PROVIDER_URL
resolve_subscription() {
    PROVIDER_URL=
    rm -f "$SUBFILE"

    if ! fetch "$SUBSCRIPTION_URL" "$SUBFILE"; then
        warn "下载订阅失败：$SUBSCRIPTION_URL（检查地址 / 网络 / 是否需要代理）"
        return 1
    fi

    if is_clash_config "$SUBFILE"; then
        PROVIDER_URL="$SUBSCRIPTION_URL"
        return 0
    fi

    warn '订阅内容不是 Clash YAML（裸 base64 / HTML / 需要特殊 UA 都可能）'
    if [ -z "$SUB_CONVERTER_URL" ]; then
        warn '请设置 SUB_CONVERTER_URL（例如 http://subconverter:25500/sub），或换成 Clash 格式订阅'
        return 1
    fi

    enc=$(printf '%s' "$SUBSCRIPTION_URL" | jq -sRr @uri)
    sep='?'
    case "$SUB_CONVERTER_URL" in *\?*) sep='&' ;; esac
    converted="${SUB_CONVERTER_URL}${sep}target=clash&url=${enc}&insert=false&emoji=true&list=false&udp=true&tfo=false&scv=false&fdn=false&sort=false&refresh=true"

    if fetch "$converted" "$SUBFILE" && is_clash_config "$SUBFILE"; then
        PROVIDER_URL="$converted"
        return 0
    fi
    warn "转换器也没拿到 Clash 配置：$SUB_CONVERTER_URL"
    return 1
}

# 用模板 + 环境变量渲染出 provider 模式配置
render_provider_config() { # render_provider_config <clash-url>
    TPL="$SRC_DIR/config.template.yaml"
    [ -f "$TPL" ] || die "缺少配置模板：$TPL"
    # 只替换模板里真实出现过的占位符，不碰其它内容
    # envsubst 的第二个参数是 shell-format 串（要带 ${} 才算变量名）
    vars=$(grep -o '[$]{[A-Za-z_][A-Za-z0-9_]*}' "$TPL" | sort -u | tr '\n' ' ')
    SUB_PROVIDER_URL="$1" envsubst "$vars" < "$TPL" > "$CONF"
    if grep -q '[$]{' "$CONF"; then
        die "配置模板里还有未渲染的占位符：$(grep -o '[$]{[A-Za-z_][A-Za-z0-9_]*}' "$CONF" | sort -u | tr '\n' ' ')"
    fi
}

# ---------------------------------------------------------------------------
# 2. 组装配置
# ---------------------------------------------------------------------------
MODE=

if [ -n "$SUBSCRIPTION_URL" ]; then
    case "$SUBSCRIPTION_URL" in
        http://*|https://*) ;;
        *) die "SUBSCRIPTION_URL 必须以 http:// 或 https:// 开头：$SUBSCRIPTION_URL" ;;
    esac
    case "$SUBSCRIPTION_URL" in
        *\"*|*\\*|*\'*) die 'SUBSCRIPTION_URL 中含有引号或反斜杠，请先做 URL 编码' ;;
    esac
fi

if [ -f "$SRC_DIR/config.yaml" ]; then
    # 用户自带整份配置，优先级最高
    MODE=user
    cp -f "$SRC_DIR/config.yaml" "$CONF"
    apply_kernel_overrides "$CONF"
    log "配置来源：$SRC_DIR/config.yaml（自带配置，跳过订阅）"
elif [ -n "$SUBSCRIPTION_URL" ]; then
    if resolve_subscription; then
        # 带 proxy-groups + rules 的订阅视为「整份配置」，否则只当节点池
        detected=provider
        if yq -e '.proxy-groups' "$SUBFILE" >/dev/null 2>&1 && yq -e '.rules' "$SUBFILE" >/dev/null 2>&1; then
            detected=config
        fi

        MODE=$SUB_MODE
        [ "$MODE" = auto ] && MODE=$detected

        case "$MODE" in
            provider)
                is_clash_config "$SUBFILE" || die '订阅里没有 proxies 字段，无法作为节点池使用'
                render_provider_config "$PROVIDER_URL"
                if [ "${SUBSCRIPTION_INTERVAL:-0}" -gt 0 ] 2>/dev/null; then
                    log "配置来源：订阅 / provider 模式（仅取节点，分组与规则用模板；每 ${SUBSCRIPTION_INTERVAL}s 更新）"
                else
                    log '配置来源：订阅 / provider 模式（仅取节点，分组与规则用模板；自动更新已关闭）'
                fi
                ;;
            config)
                yq -e '.proxy-groups' "$SUBFILE" >/dev/null 2>&1 || die 'SUB_MODE=config 要求订阅里包含 proxy-groups'
                yq -e '.rules'        "$SUBFILE" >/dev/null 2>&1 || die 'SUB_MODE=config 要求订阅里包含 rules'
                mv -f "$SUBFILE" "$CONF"
                apply_kernel_overrides "$CONF"
                if [ "${SUBSCRIPTION_INTERVAL:-0}" -gt 0 ] 2>/dev/null; then
                    log "配置来源：订阅 / config 模式（整份配置直接生效；每 ${SUBSCRIPTION_INTERVAL}s 自动刷新）"
                else
                    log '配置来源：订阅 / config 模式（整份配置直接生效；自动刷新已关闭）'
                fi
                ;;
            *)
                die "SUB_MODE 只能是 auto / provider / config（当前：$MODE）"
                ;;
        esac
        rm -f "$SUBFILE"
    elif [ -s "$CONF" ]; then
        MODE=config
        apply_kernel_overrides "$CONF"
        warn '订阅暂时不可用，沿用上一次拉到的配置启动（代理与 WebUI 继续可用）'
    else
        die '订阅不可用，且没有历史配置可沿用。检查 SUBSCRIPTION_URL / 网络 / SUB_CONVERTER_URL'
    fi
else
    MODE=fallback
    cat > "$CONF" <<EOF
mixed-port: $MIXED_PORT
allow-lan: true
bind-address: "*"
mode: rule
log-level: $LOG_LEVEL
external-controller: 0.0.0.0:$CTRL_PORT
external-ui: $UI_PATH
secret: "$CONTROLLER_SECRET"
profile:
  store-selected: true
proxies: []
proxy-groups:
  - name: PROXY
    type: select
    proxies: [DIRECT]
rules:
  - MATCH,DIRECT
EOF
    warn '未设置 SUBSCRIPTION_URL，已用「全直连」占位配置启动（WebUI 可正常访问）'
fi

# ---------------------------------------------------------------------------
# 3. 配置自检
# ---------------------------------------------------------------------------
log '校验配置 ...'
if ! out=$(/mihomo -t -d "$HOME_DIR" 2>&1); then
    printf '%s\n' "$out" | tail -n 25 >&2
    die "配置校验失败，请检查 $CONF"
fi

# ---------------------------------------------------------------------------
# 4. config 模式的订阅定时刷新（热重载，不掉连接）
# ---------------------------------------------------------------------------
REFRESH_URL="${PROVIDER_URL:-$SUBSCRIPTION_URL}"
if [ "$MODE" = config ] && [ "${SUBSCRIPTION_INTERVAL:-0}" -gt 0 ] 2>/dev/null && [ -n "$REFRESH_URL" ]; then
    (
        while sleep "$SUBSCRIPTION_INTERVAL"; do
            tmp="$HOME_DIR/.sub.tmp"
            if fetch "$REFRESH_URL" "$tmp" && apply_kernel_overrides "$tmp"; then
                mv -f "$tmp" "$CONF"
                if curl -fsS --max-time 15 -X PUT \
                        -H "Authorization: Bearer $CONTROLLER_SECRET" \
                        -H 'Content-Type: application/json' \
                        -d '{"path":"/root/.config/mihomo/config.yaml"}' \
                        "http://127.0.0.1:$CTRL_PORT/configs?force=true" >/dev/null; then
                    log '订阅已刷新并热重载'
                else
                    warn '订阅已更新，但热重载接口失败，将在下次刷新时重试'
                fi
            else
                rm -f "$tmp"
                warn '订阅刷新失败，继续使用当前配置'
            fi
        done
    ) &
fi

# ---------------------------------------------------------------------------
# 5. 起内核
# ---------------------------------------------------------------------------
log "启动 mihomo：mixed-port=$MIXED_PORT（HTTP+SOCKS5） controller=0.0.0.0:$CTRL_PORT ui=$UI_PATH mode=$MODE"
exec /mihomo -d "$HOME_DIR"
