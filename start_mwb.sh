#!/bin/bash
# MWB Mac 端启动脚本
# 用法: ./start_mwb.sh [Windows的IP]
cd "$(dirname "$0")"

HOST="${1:-192.168.2.136}"
PORT=15101
KEY='sX6+rG6?kP6,bM5-'

echo "启动 MWB Mac 客户端 → $HOST:$PORT"
echo "撞到屏幕【右边缘】接管 Windows；往左推回来；Control+Option+Esc 强制收回"
echo "Ctrl+C 退出"
echo "----------------------------------------"
exec ./bin/mwbmac "$HOST" "$PORT" "$KEY"
