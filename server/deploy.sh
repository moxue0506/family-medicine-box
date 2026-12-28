#!/bin/bash
# 在用户 Ubuntu 服务器上以 root/sudo 运行：安装同步服务（不含反代，反代见部署说明.md）
# 用法：FAMILY_CODE=你的家庭码 bash deploy.sh
set -e
if [ -z "$FAMILY_CODE" ]; then echo "请先设置 FAMILY_CODE 环境变量（家庭码，至少8位）"; exit 1; fi
if ! command -v node >/dev/null; then
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y nodejs
fi
mkdir -p /opt/medicine-box-sync
cp "$(dirname "$0")/server.js" /opt/medicine-box-sync/
id medsync >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin medsync
chown -R medsync:medsync /opt/medicine-box-sync
cat > /etc/systemd/system/medicine-box-sync.service <<EOF
[Unit]
Description=Family Medicine Box Sync
After=network.target
[Service]
User=medsync
WorkingDirectory=/opt/medicine-box-sync
Environment=PORT=8787
Environment=HOST=127.0.0.1
Environment=DATA_DIR=/opt/medicine-box-sync/data
Environment=FAMILY_CODES=$FAMILY_CODE
ExecStart=$(command -v node) /opt/medicine-box-sync/server.js
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now medicine-box-sync
sleep 1
curl -s http://127.0.0.1:8787/api/health && echo && echo "同步服务已启动，接下来按部署说明配置 Nginx/Caddy 反代 HTTPS。"
