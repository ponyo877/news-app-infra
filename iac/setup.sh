#!/usr/bin/env bash
# 新VM(Ubuntu 24.04)を bare 構成でセットアップする(冪等)。
# 使い方: sudo ./setup.sh
set -euo pipefail
cd "$(dirname "$0")"

if [ "$(id -u)" -ne 0 ]; then
  echo "sudo で実行してください" >&2
  exit 1
fi

echo "=== 0. スワップ(1GB RAM環境の必須保険。未設定だとインポート等でOOMハングする) ==="
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile > /dev/null && swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "=== 1. パッケージ ==="
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -yq mysql-server redis-server nginx curl python3 iptables-persistent

echo "=== 1b. ファイアウォール(OCIのUbuntuイメージは:22以外REJECTのため:80を開ける) ==="
if ! iptables -C INPUT -p tcp --dport 80 -m state --state NEW -j ACCEPT 2>/dev/null; then
  iptables -I INPUT 5 -p tcp --dport 80 -m state --state NEW -j ACCEPT
  netfilter-persistent save > /dev/null 2>&1 || true
fi

echo "=== 2. ディレクトリとユーザー ==="
useradd --system --home /opt/news-app --shell /usr/sbin/nologin newsapp 2>/dev/null || true
mkdir -p /opt/news-app /etc/news-app /srv/models /var/www/static
chown newsapp:newsapp /opt/news-app /srv /srv/models
# WebDAV PUT(POST /v1/static のアップロード)先。nginx(www-data)が書く
chown -R www-data:www-data /var/www/static

echo "=== 3. 環境ファイル ==="
if [ ! -f /etc/news-app/env ]; then
  cp env.example /etc/news-app/env
  chmod 600 /etc/news-app/env
  echo "!!! /etc/news-app/env を編集してパスワード・CRON_TOKEN を設定してください !!!"
fi

echo "=== 4. MySQL ==="
install -m 644 mysql/matome.cnf /etc/mysql/mysql.conf.d/matome.cnf
systemctl enable --now mysql
systemctl restart mysql
# DB作成(rootはsocket認証なのでsudo経由で通る)
mysql -e "CREATE DATABASE IF NOT EXISTS matome DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;"
echo "アプリ用ユーザーは /etc/news-app/env の DB_PASSWORD を決めてから以下を実行:"
echo "  mysql -e \"CREATE USER IF NOT EXISTS 'matome'@'localhost' IDENTIFIED BY '<DB_PASSWORD>'; GRANT ALL ON matome.* TO 'matome'@'localhost';\""

echo "=== 5. Redis ==="
# requirepass を環境ファイルと合わせる(初期値はenv.exampleのまま)
if ! grep -q "^requirepass" /etc/redis/redis.conf; then
  echo "requirepass CHANGE_ME_REDIS" >> /etc/redis/redis.conf
  echo "!!! /etc/redis/redis.conf の requirepass を /etc/news-app/env と同じ値にしてください !!!"
fi
systemctl enable --now redis-server

echo "=== 6. nginx ==="
install -m 644 nginx/matome.conf /etc/nginx/sites-available/matome.conf
ln -sf /etc/nginx/sites-available/matome.conf /etc/nginx/sites-enabled/matome.conf
# 同居している p2p.folks-chat.com。サーバ本体は easy-matchmaking と easy-rating の各リポジトリの deploy/ で入れる
install -m 644 nginx/p2p.conf /etc/nginx/sites-available/p2p.conf
ln -sf /etc/nginx/sites-available/p2p.conf /etc/nginx/sites-enabled/p2p.conf
rm -f /etc/nginx/sites-enabled/default
# 既存リポジトリのプライバシーポリシー等を配置
mkdir -p /var/www/static/privacy_policy /var/www/static/eula
cp ../nginx/privacy_policy.html /var/www/static/privacy_policy/index.html 2>/dev/null || true
cp ../nginx/eula.html /var/www/static/eula/index.html 2>/dev/null || true
# Universal Links / App Links 検証ファイル(nginxがdefault_type application/jsonで配信)
mkdir -p /var/www/.well-known
install -m 644 nginx/well-known/apple-app-site-association /var/www/.well-known/apple-app-site-association
if grep -q PLACEHOLDER nginx/well-known/assetlinks.json; then
  echo "!!! assetlinks.json のSHA-256がプレースホルダのままです。Play Consoleから取得して埋めること。配備スキップ !!!"
else
  install -m 644 nginx/well-known/assetlinks.json /var/www/.well-known/assetlinks.json
fi
nginx -t && systemctl enable --now nginx && systemctl reload nginx

echo "=== 7. systemd ユニット ==="
install -m 644 units/news-app.service /etc/systemd/system/
install -m 644 units/stock.service /etc/systemd/system/
install -m 644 units/stock.timer /etc/systemd/system/
install -m 644 units/crawl-health.service /etc/systemd/system/
install -m 644 units/crawl-health.timer /etc/systemd/system/
install -m 644 units/digest.service /etc/systemd/system/
install -m 644 units/digest.timer /etc/systemd/system/
install -m 644 units/recs-ingest.service /etc/systemd/system/
install -m 644 units/recs-ingest.timer /etc/systemd/system/
install -m 755 ../../news-app-backend-refactor/scripts/check-crawl-health.sh /opt/news-app/check-crawl-health.sh 2>/dev/null || \
  echo "check-crawl-health.sh は backend リポジトリから /opt/news-app/ へ手動配置してください"
systemctl daemon-reload
systemctl enable stock.timer crawl-health.timer digest.timer recs-ingest.timer
# news-app.service はバイナリ配備後に deploy-app.sh が起動する

echo "=== 完了 ==="
echo "次: /etc/news-app/env 編集 → MySQLユーザー作成 → ローカルから ./deploy-app.sh <IP>"
