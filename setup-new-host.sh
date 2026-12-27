#!/bin/bash
set -e
# Setup for wg-easy bridge mode on new host
# 用法: sudo bash setup-new-host.sh
# 前置: 已放好 docker-compose.yaml 且 WG_HOST 已改為新主機公網 IP

if [ "$EUID" -ne 0 ]; then echo "請用 sudo 執行: sudo bash $0"; exit 1; fi

echo "[1/4] 開啟 IP Forward"
sysctl -w net.ipv4.ip_forward=1
sysctl -w net.ipv6.conf.all.forwarding=1 2>/dev/null || true
sysctl -w net.ipv6.conf.all.disable_ipv6=0 2>/dev/null || true
mkdir -p /etc/sysctl.d
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-wg.conf
echo "net.ipv6.conf.all.forwarding=1" >> /etc/sysctl.d/99-wg.conf
sysctl --system >/dev/null || true

echo "[2/4] 補 VPN 回程路由 (避免 Redirect 用 dev)"
# 等 docker 網路建好，沒有就先 up
if ! docker network ls | grep -q wg_wg; then
  echo "  wg_wg 不存在，先 docker compose up -d 建網"
  docker compose -f "$(dirname "$0")/docker-compose.yaml" up -d 2>&1 | tail -n 20
  sleep 2
fi
BR=$(docker network inspect wg_wg -f '{{index .Options "com.docker.network.bridge.name"}}' 2>/dev/null || true)
if [ -z "$BR" ] || [ "$BR" = "<no value>" ]; then
  BR=$(docker network inspect wg_wg 2>/dev/null | grep -o '"com.docker.network.bridge.name": "[^"]*"' | cut -d'"' -f4 || true)
fi
if [ -z "$BR" ]; then
  ID=$(docker network ls | awk '/wg_wg/ {print $1}')
  BR="br-$ID"
fi
echo "  bridge: $BR"
ip route replace 10.8.0.0/24 dev "$BR"
ip route show | grep 10.8 || true
# 關 Redirect 避免日誌洗版
sysctl -w net.ipv4.conf."$BR".send_redirects=0 2>/dev/null || true
sysctl -w net.ipv4.conf.all.send_redirects=0 2>/dev/null || true

# 持久化：systemd 開機補路由
cat > /etc/systemd/system/wg-route.service <<EOF
[Unit]
Description=Add WireGuard route for wg-easy bridge
After=docker.service network-online.target
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/sbin/ip route replace 10.8.0.0/24 dev $BR
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable wg-route.service >/dev/null 2>&1 || true
echo "  已寫入 /etc/systemd/system/wg-route.service"

echo "[3/4] 防火牆"
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 51820/udp
  ufw allow 51821/tcp
  echo "  ufw 已放行"
elif command -v firewall-cmd >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port=51820/udp --add-port=51821/tcp 2>/dev/null || true
  firewall-cmd --reload 2>/dev/null || true
else
  echo "  跳過防火牆 (自行在雲端安全群放行 51820/udp, 51821/tcp)"
fi

echo "[4/4] 檢查"
docker compose -f "$(dirname "$0")/docker-compose.yaml" ps 2>&1 | tail -n 20
docker exec wg-easy wg show 2>&1 | head -n 20 || true
ip route show | grep 10.8
echo ""
echo "完成。新主機到 http://\$(curl -s ifconfig.me 2>/dev/null || echo WG_HOST):51821 重建 client，AllowedIPs 保持 0.0.0.0/0 即可上網。"
