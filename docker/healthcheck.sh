#!/bin/sh
# 容器健康检查：控制面 /version 返回 200 即视为存活
set -eu
secret=${CONTROLLER_SECRET:-}
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
    -H "Authorization: Bearer $secret" \
    "http://127.0.0.1:9090/version") || exit 1
[ "$code" = "200" ] || exit 1
