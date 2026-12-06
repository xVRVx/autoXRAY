#!/bin/bash
set -o pipefail

# Цвета для вывода
GRN='\033[1;32m'
RED='\033[1;31m'
YEL='\033[1;33m'
CYAN='\033[1;36m'
NC='\033[0m' # No Color

echo -e "${GRN}Версия: 166 ${NC}"
sleep 1

[[ $EUID -eq 0 ]] || { echo -e "${RED}❌ Скрипту нужны root права!${NC}"; exit 1; }

# Компактная проверка ОС (Debian / Ubuntu)
. /etc/os-release 2>/dev/null
[[ "$ID" =~ ^(debian|ubuntu)$ ]] || { echo -e "${RED}❌ Ошибка: поддерживаются только Debian и Ubuntu!${NC}"; exit 1; }
[[ "$ID" == "ubuntu" ]] && echo -e "${YEL}⚠️ Внимание: запуск на Ubuntu. Рекомендованная система: Debian 12/13.${NC}"

DOMAIN=$1

if [ -z "$DOMAIN" ]; then
    echo -e "${RED}❌ Ошибка: домен не задан.${NC}"
    exit 1
fi

WEB_PATH="/var/www/$DOMAIN"
UPDATE_MODE=false
OLD_SUB_JSON=""

if [ -d "$WEB_PATH" ]; then
    for f in "$WEB_PATH"/*.json; do
        [ -f "$f" ] || continue
        if [ -f "${f%.json}.html" ] || grep -q '"outbounds"' "$f" 2>/dev/null; then
            OLD_SUB_JSON="$f"
            break
        fi
        [ -z "$OLD_SUB_JSON" ] && OLD_SUB_JSON="$f"
    done
fi

if [ -n "$OLD_SUB_JSON" ]; then
    echo -e "\n${YEL}Найдена прошлая установка ($OLD_SUB_JSON).${NC}"
    echo "1) Обновить (сохранить текущие ключи, ссылки и fingerprint) [по умолчанию]"
    echo "2) Переустановить (создать новые ключи, ссылки и настройки)"
    read -p "Желаете обновить или переустановить? [1/2] (по умолчанию 1 - обновить): " install_choice
    case "$install_choice" in
        2|[Rr]|[Rr]einstall|[Пп]ереустановить)
            UPDATE_MODE=false
            echo -e "${YEL}Выбрана переустановка.${NC}"
            ;;
        *)
            UPDATE_MODE=true
            echo -e "${GRN}Выбрано обновление.${NC}"
            ;;
    esac
fi

export DEBIAN_FRONTEND=noninteractive

# === НАСТРОЙКА SWAP ===
CURRENT_SWAP_MB=$(free -m | awk '/^Swap:/ {print $2}')
if [ "${CURRENT_SWAP_MB:-0}" -eq 0 ]; then
    TOTAL_RAM_MB=$(free -m | awk '/^Mem:/ {print $2}')
    if [ "$TOTAL_RAM_MB" -gt 2048 ]; then
        SWAP_MB=4096
    else
        SWAP_MB=2048
    fi

    if ! fallocate -l "${SWAP_MB}M" /swapfile 2>/dev/null; then
        dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null 2>&1

    if ! swapon /swapfile 2>/dev/null; then
        rm -f /swapfile
        dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1
        swapon /swapfile 2>/dev/null || true
    fi

    if swapon --show | grep -q "/swapfile"; then
        grep -q "^/swapfile " /etc/fstab || echo "/swapfile none swap sw 0 0" >> /etc/fstab
        echo -e "${GRN}✅ Swap файл создан и активирован: ${SWAP_MB} МБ${NC}"
    else
        rm -f /swapfile
        echo -e "${YEL}⚠️ Не удалось включить Swap (возможно, ограничение контейнера LXC/OpenVZ).${NC}"
    fi
fi

# === ЛИМИТЫ (PAM + SYSTEMD + JOURNALD) ===
cat <<EOF > /etc/security/limits.d/99-autoXRAY.conf
*       soft    nofile  1048576
*       hard    nofile  1048576
root    soft    nofile  1048576
root    hard    nofile  1048576
EOF
ulimit -n 65535

mkdir -p /etc/systemd/system.conf.d
cat <<EOF > /etc/systemd/system.conf.d/99-limits.conf
[Manager]
DefaultLimitNOFILE=1048576
DefaultLimitNPROC=512000
EOF
systemctl daemon-reexec

mkdir -p /etc/systemd/journald.conf.d
cat <<EOF > /etc/systemd/journald.conf.d/99-limit.conf
[Journal]
Storage=volatile
RuntimeMaxUse=20M
EOF
systemctl restart systemd-journald
rm -rf /var/log/journal/*

# === SYSCTL (BBR, БУФЕРЫ, ОЧЕРЕДИ И ПОРТЫ) ===
cat <<EOF > /etc/sysctl.d/999-autoXRAY.conf
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_mtu_probing=1
net.core.somaxconn=65535
net.core.netdev_max_backlog=16384
net.ipv4.tcp_max_syn_backlog=65535
net.ipv4.tcp_syncookies=1
net.ipv4.ip_local_port_range=10000 65535
net.ipv4.ip_local_reserved_ports=10443,40000
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_fin_timeout=15
fs.file-max=2097152
vm.swappiness=10
EOF
sysctl --system >/dev/null 2>&1
echo -e "${GRN}✅ BBR, TCP-буферы, лимиты (NOFILE=1048576) и Journald (RAM 20M) настроены${NC}"

# === УСТАНОВКА NGINX ===
KEYRING_PKG=$([ "$ID" = "ubuntu" ] && echo "ubuntu-keyring" || echo "debian-archive-keyring")

echo -e "${YEL}Подготовка официального репозитория Nginx для $ID ($VERSION_CODENAME)...${NC}"
apt-get update && apt-get install -y curl gnupg2 ca-certificates lsb-release $KEYRING_PKG jq dnsutils openssl wget tar socat cron gettext-base

# Добавление ключа и репозитория nginx.org
if ! curl -fsSL https://nginx.org/keys/nginx_signing.key | gpg --dearmor --yes \
    | tee /usr/share/keyrings/nginx-archive-keyring.gpg >/dev/null; then
    echo -e "${RED}❌ Ошибка загрузки GPG-ключа Nginx!${NC}"
    exit 1
fi

echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] https://nginx.org/packages/$ID $VERSION_CODENAME nginx" \
    | tee /etc/apt/sources.list.d/nginx.list >/dev/null

echo -e "Package: *\nPin: origin nginx.org\nPin: release o=nginx\nPin-Priority: 900\n" \
    | tee /etc/apt/preferences.d/99nginx >/dev/null

apt-get update
apt-get install -y nginx || { echo -e "${RED}❌ Ошибка установки Nginx!${NC}"; exit 1; }

# Тюнинг воркеров в /etc/nginx/nginx.conf
sed -i 's/worker_connections.*/worker_connections 16384;/' /etc/nginx/nginx.conf
if ! grep -q "worker_rlimit_nofile" /etc/nginx/nginx.conf; then
    sed -i '/worker_processes/a worker_rlimit_nofile 65535;' /etc/nginx/nginx.conf
fi

# Drop-in для автоперезапуска Nginx, лимита дескрипторов и очистки сокета при аварийном завершении (OOM/SIGKILL)
mkdir -p /etc/systemd/system/nginx.service.d
cat <<'EOF' > /etc/systemd/system/nginx.service.d/override.conf
[Service]
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
ExecStartPre=-/bin/rm -f /dev/shm/nginx.sock
EOF
systemctl daemon-reload

systemctl enable --now nginx
systemctl enable --now cron

LOCAL_IP=$(hostname -I | awk '{print $1}')
DNS_IP=$(dig +short "$DOMAIN" | grep '^[0-9]' | head -n 1)

if [ "$LOCAL_IP" != "$DNS_IP" ]; then
    echo -e "${RED}❌ Внимание: IP-адрес ($LOCAL_IP) не совпадает с A-записью $DOMAIN ($DNS_IP).${NC}"
    echo -e "${YEL}Правильно укажите одну A-запись для вашего домена в ДНС - $LOCAL_IP ${NC}"

	read -p "Продолжить на ваш страх и риск? (y/N):" choice

	if [[ ! "$choice" =~ ^[Yy]$ ]]; then
		echo -e "${RED}Выполнение скрипта прервано.${NC}"
		exit 1
	fi
    echo -e "${YEL}Продолжение выполнения скрипта...${NC}"
fi

# === ИЗВЛЕЧЕНИЕ ПАРАМЕТРОВ ПРОШЛОЙ УСТАНОВКИ (ЕСЛИ РЕЖИМ ОБНОВЛЕНИЯ) ===
OLD_UUID=""
OLD_HY2_AUTH=""
OLD_XHTTP_PATH=""
OLD_SUBPAGE=""
OLD_FP=""
OLD_SOCKS_USER=""
OLD_SOCKS_PASS=""

if [ "$UPDATE_MODE" = true ]; then
    OLD_SUBPAGE=$(basename "$OLD_SUB_JSON" .json)
    OLD_FP=$(jq -r '.[0].outbounds[0].streamSettings.tlsSettings.fingerprint // empty' "$OLD_SUB_JSON" 2>/dev/null)

    if [ -f /usr/local/etc/xray/config.json ]; then
        OLD_UUID=$(jq -r '(.inbounds[] | select(.tag=="vsRAWtlsVISION") | .settings.clients[0].id) // empty' /usr/local/etc/xray/config.json 2>/dev/null)
        OLD_HY2_AUTH=$(jq -r '(.inbounds[] | select(.tag=="Hysteria2") | .settings.clients[0].auth) // empty' /usr/local/etc/xray/config.json 2>/dev/null)
        OLD_XHTTP_PATH=$(jq -r '(.inbounds[] | select(.tag=="vsXHTTPtls") | .streamSettings.xhttpSettings.path) // empty' /usr/local/etc/xray/config.json 2>/dev/null | sed 's|^/||')
        OLD_SOCKS_USER=$(jq -r '(.inbounds[] | select(.tag=="socks5") | .settings.accounts[0].user) // empty' /usr/local/etc/xray/config.json 2>/dev/null)
        OLD_SOCKS_PASS=$(jq -r '(.inbounds[] | select(.tag=="socks5") | .settings.accounts[0].pass) // empty' /usr/local/etc/xray/config.json 2>/dev/null)
    fi

    [ -z "$OLD_UUID" ] && OLD_UUID=$(jq -r '.[0].outbounds[0].settings.vnext[0].users[0].id // empty' "$OLD_SUB_JSON" 2>/dev/null)
    [ -z "$OLD_HY2_AUTH" ] && OLD_HY2_AUTH=$(jq -r '(.[] | .outbounds[0] | select(.protocol=="hysteria") | .streamSettings.hysteriaSettings.auth) // empty' "$OLD_SUB_JSON" 2>/dev/null)
    [ -z "$OLD_XHTTP_PATH" ] && OLD_XHTTP_PATH=$(jq -r '(.[] | .outbounds[0] | select(.streamSettings.network=="xhttp") | .streamSettings.xhttpSettings.path) // empty' "$OLD_SUB_JSON" 2>/dev/null | sed 's|^/||')
fi

# === ВОПРОСЫ ПОЛЬЗОВАТЕЛЮ ===
if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_FP" ]; then
    fpBro="$OLD_FP"
    echo -e "\n${GRN}✅ Режим обновления: сохранён прежний TLS fingerprint ($fpBro)${NC}"
else
    echo -e "\n${YEL}Выберите TLS fingerprint для маскировки трафика:${NC}"
    echo "1) chrome    3) safari   5) android   7) 360"
    echo "2) firefox   4) ios      6) edge      8) qq"
    read -p "Введите номер [1-8] (по умолчанию 2 - firefox): " fp_choice

    case $fp_choice in
        1) fpBro="chrome" ;;
        2) fpBro="firefox" ;;
        3) fpBro="safari" ;;
        4) fpBro="ios" ;;
        5) fpBro="android" ;;
        6) fpBro="edge" ;;
        7) fpBro="360" ;;
        8) fpBro="qq" ;;
        *) fpBro="firefox" ;;
    esac
fi
# ============================

# Создание директории сайта и очистка старых файлов
mkdir -p "$WEB_PATH"
rm -f "$WEB_PATH"/*.html "$WEB_PATH"/*.json 2>/dev/null

# Генерируем сайт маскировку
bash -c "$(curl -fsSL https://raw.githubusercontent.com/xVRVx/autoXRAY/main/test/gen_page3.sh)" -- "$WEB_PATH"

# Установка Xray
if ! bash -c "$(curl -fsSL https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh)" @ install --version v26.11.9; then
    echo -e "${RED}❌ Ошибка установки Xray!${NC}"
    exit 1
fi

# Drop-in для Xray: автоперезапуск, лимит дескрипторов и GOMEMLIMIT
TOTAL_RAM_MB=$(free -m | awk '/^Mem:/ {print $2}')
XRAY_RESERVE=260
XRAY_PCT=75

BY_RESERVE=$(( TOTAL_RAM_MB - XRAY_RESERVE ))
BY_PERCENT=$(( TOTAL_RAM_MB * XRAY_PCT / 100 ))

XRAY_MEM_MB=$BY_RESERVE
[ "$BY_PERCENT" -lt "$XRAY_MEM_MB" ] && XRAY_MEM_MB=$BY_PERCENT
[ "$XRAY_MEM_MB" -lt 256 ] && XRAY_MEM_MB=256

mkdir -p /etc/systemd/system/xray.service.d
cat <<EOF > /etc/systemd/system/xray.service.d/override.conf
[Service]
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
Environment="GOMEMLIMIT=${XRAY_MEM_MB}MiB"
EOF
systemctl daemon-reload

# Проверка активности IPv6 для корректной работы ACME HTTP-01 на порту 80
IPV6_LISTEN_DEFAULT=""
IPV6_LISTEN=""
if [ -f /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" != "1" ]; then
    IPV6_LISTEN_DEFAULT="listen [::]:80 default_server;"
    IPV6_LISTEN="listen [::]:80;"
fi

# ==========================================
# Блок ACME.SH (Установка и выпуск сертификата)
# ==========================================
CONFIG_PATH="/etc/nginx/conf.d/default.conf"
mkdir -p /var/www/html /var/lib/xray/cert/

export HOME=/root
ACME_BIN="$HOME/.acme.sh/acme.sh"

if [ ! -f "$ACME_BIN" ]; then
    echo -e "${YEL}Установка acme.sh...${NC}"

    # 1. Основной вариант: через GitHub raw
    curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh | sh -s -- --install-online -m mail@$DOMAIN

    # 2. Фоллбек: через get.acme.sh
    if [ ! -f "$ACME_BIN" ]; then
        echo -e "${YEL}Попытка через get.acme.sh...${NC}"
        curl -fsSL --connect-timeout 10 https://get.acme.sh | sh -s email=mail@$DOMAIN
    fi
fi

if [ ! -f "$ACME_BIN" ]; then
    echo -e "${RED}❌ Не удалось установить acme.sh!${NC}"
    exit 1
fi

if [ -s /var/lib/xray/cert/fullchain.pem ] && { \
   ! openssl x509 -in /var/lib/xray/cert/fullchain.pem -noout -checkhost "$DOMAIN" >/dev/null 2>&1 || \
   ! openssl x509 -in /var/lib/xray/cert/fullchain.pem -noout -checkend 604800 >/dev/null 2>&1; \
}; then
    echo -e "${YEL}⚠️ Старый сертификат не подходит для $DOMAIN или скоро истекает — удаляем для перевыпуска...${NC}"
    rm -f /var/lib/xray/cert/fullchain.pem /var/lib/xray/cert/privkey.pem
fi

# Если сертификата или ключа нет — поднимаем ACME HTTP-01 конфиг, вычищаем старые домены из acme.sh и выпускаем новый
if [ ! -s /var/lib/xray/cert/fullchain.pem ] || [ ! -s /var/lib/xray/cert/privkey.pem ]; then
    cat <<EOF > "$CONFIG_PATH"
server {
	listen 80 default_server;
	${IPV6_LISTEN_DEFAULT}
	server_name _;

	location /.well-known/acme-challenge/ {
		root /var/www/html;
		allow all;
	}

	location / {
		return 301 https://\$host\$request_uri;
	}
}
EOF
    nginx -t && systemctl reload nginx

    for old_conf in "$HOME/.acme.sh"/*/*.conf; do
        [ -f "$old_conf" ] || continue
        grep -q "^Le_Domain=" "$old_conf" || continue
        old_dom=$(grep -m1 "^Le_Domain=" "$old_conf" | cut -d'=' -f2 | tr -d "'\"")
        if [ -n "$old_dom" ] && [ "$old_dom" != "$DOMAIN" ]; then
            echo -e "${YEL}🧹 Удаляем старый домен $old_dom из acme.sh...${NC}"
            "$ACME_BIN" --remove -d "$old_dom" --ecc >/dev/null 2>&1 || true
            "$ACME_BIN" --remove -d "$old_dom" >/dev/null 2>&1 || true
            rm -rf "$HOME/.acme.sh/${old_dom}_ecc" "$HOME/.acme.sh/${old_dom}"
        fi
    done

    $ACME_BIN --register-account -m mail@$DOMAIN --server zerossl

    echo -e "\n${YEL}Выпуск сертификата (сначала ZeroSSL, затем Let's Encrypt)...${NC}"
    $ACME_BIN --issue -d "$DOMAIN" -w /var/www/html --server zerossl --keylength ec-256 || \
    $ACME_BIN --issue -d "$DOMAIN" -w /var/www/html --server letsencrypt --keylength ec-256

    $ACME_BIN --install-cert -d "$DOMAIN" --ecc \
      --fullchain-file /var/lib/xray/cert/fullchain.pem \
      --key-file /var/lib/xray/cert/privkey.pem \
      --reloadcmd "chmod 644 /var/lib/xray/cert/privkey.pem /var/lib/xray/cert/fullchain.pem; systemctl reload nginx; systemctl restart xray"
fi

# Жесткая проверка: оба файла появились и не пустые?
if [ ! -s /var/lib/xray/cert/fullchain.pem ] || [ ! -s /var/lib/xray/cert/privkey.pem ]; then
    echo -e "\n${RED}========================================"
    echo    "❌ ОШИБКА: Сертификат не получен! Проверьте DNS-записи (A и AAAA)."
    echo    "========================================${NC}"
    exit 1
fi

chmod 644 /var/lib/xray/cert/privkey.pem /var/lib/xray/cert/fullchain.pem
echo -e "${GRN}✅ Сертификат успешно настроен и применен!${NC}"
# ========================================== #

if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_XHTTP_PATH" ]; then
    path_xhttp="$OLD_XHTTP_PATH"
else
    path_xhttp=$(openssl rand -base64 15 | tr -dc 'a-z0-9' | head -c 6)
fi

if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_SUBPAGE" ]; then
    path_subpage="$OLD_SUBPAGE"
else
    path_subpage=$(openssl rand -base64 15 | tr -dc 'A-Za-z0-9' | head -c 20)
fi

AUTH_VARIANTS=(
    "ERR_INVALID_CREDENTIALS|The username or password you entered is incorrect."
    "ERR_INVALID_CREDENTIALS|The identity or security key you provided is invalid."
    "ERR_BAD_PASSWORD|Incorrect password. Please verify your credentials and retry."
    "ERR_KEY_MISMATCH|The security key provided does not match the account identity."
    "ERR_CREDENTIAL_REJECTED|Credential verification rejected by the authentication authority."
    "ERR_PASSWORD_MISMATCH|The password provided does not match the registered key."
    "ERR_INCORRECT_KEY|Incorrect security credentials provided for this principal."
    "ERR_USER_NOT_FOUND|Principal identity not found in directory services."
    "ERR_IDENTITY_NOT_FOUND|No account found matching the provided identity."
    "ERR_PRINCIPAL_MISSING|User principal does not exist in this organizational realm."
    "ERR_ACCOUNT_NOT_FOUND|Account identifier not recognized by the identity provider."
    "ERR_UNKNOWN_USER|Unrecognized user identity. Please verify your login."
    "ERR_LOOKUP_FAILED|User lookup failed: Specified identity does not exist."
    "ERR_AUTH_FAILED|Authentication failed: The provided credentials do not match."
    "ERR_DIRECTORY_MISMATCH|Credentials could not be verified against the corporate directory."
    "ERR_RECORDS_MISMATCH|The security credentials entered do not match our records."
)

RAND_AUTH=${AUTH_VARIANTS[$RANDOM % ${#AUTH_VARIANTS[@]}]}
AUTH_CODE=$(echo "$RAND_AUTH" | cut -d'|' -f1)
AUTH_MSG=$(echo "$RAND_AUTH" | cut -d'|' -f2)

# Конфиг Nginx с ОЗУ-буферами для высокой скорости отдачи
cat <<EOF > "$CONFIG_PATH"
http2 on;
server_tokens off;

server {
    server_name $DOMAIN;
    listen unix:/dev/shm/nginx.sock proxy_protocol;

    set_real_ip_from unix:;
    real_ip_header proxy_protocol;

    server_tokens off;
    access_log off;
    error_log /var/log/nginx/error.log crit;

    root /var/www/$DOMAIN;
    index index.html;

    location = /${path_subpage}.html {
        try_files \$uri =404;
    }

    location = /${path_subpage}.json {
        add_header profile-title "base64:YXV0b1hSQVk=";
        add_header routing "happ://routing/onadd/eyJOYW1lIjoiYXV0b1hSQVkiLCJHbG9iYWxQcm94eSI6InRydWUiLCJSb3V0ZU9yZGVyIjoiYmxvY2stcHJveHktZGlyZWN0IiwiUmVtb3RlRE5TVHlwZSI6IkRvSCIsIlJlbW90ZUROU0RvbWFpbiI6Imh0dHBzOi8vZG5zLmdvb2dsZS9kbnMtcXVlcnkiLCJSZW1vdGVETlNJUCI6IjguOC40LjQiLCJEb21lc3RpY0ROU1R5cGUiOiJEb0giLCJEb21lc3RpY0ROU0RvbWFpbiI6Imh0dHBzOi8vY29tbW9uLmRvdC5kbnMueWFuZGV4Lm5ldC9kbnMtcXVlcnkiLCJEb21lc3RpY0ROU0lQIjoiNzcuODguOC44IiwiR2VvaXB1cmwiOiJodHRwczovL2Nkbi5qc2RlbGl2ci5uZXQvZ2gvTG95YWxzb2xkaWVyL3YycmF5LXJ1bGVzLWRhdEByZWxlYXNlL2dlb2lwLmRhdCIsIkdlb3NpdGV1cmwiOiJodHRwczovL2Nkbi5qc2RlbGl2ci5uZXQvZ2gvTG95YWxzb2xkaWVyL3YycmF5LXJ1bGVzLWRhdEByZWxlYXNlL2dlb3NpdGUuZGF0IiwiTGFzdFVwZGF0ZWQiOiIxNzc1MjA2MTA4IiwiRG5zSG9zdHMiOnt9LCJEaXJlY3RTaXRlcyI6WyJnZW9zaXRlOmNhdGVnb3J5LXJ1IiwiZ2Vvc2l0ZTpwcml2YXRlIl0sIkRpcmVjdElwIjpbImdlb2lwOnByaXZhdGUiLCJnZW9pcDpydSJdLCJQcm94eVNpdGVzIjpbXSwiUHJveHlJcCI6W10sIkJsb2NrU2l0ZXMiOlsiZ2Vvc2l0ZTpjYXRlZ29yeS1hZHMiXSwiQmxvY2tJcCI6W10sIkRvbWFpblN0cmF0ZWd5IjoiSVBJZk5vbk1hdGNoIiwiRmFrZUROUyI6ImZhbHNlIiwiVXNlQ2h1bmtGaWxlcyI6ImZhbHNlIn0";
        add_header socks-auth-mode auto;
        add_header http-auth-mode auto;
        add_header routing-enable 0;
        try_files \$uri =404;
    }

    # XHTTP endpoint (режим stream-up через gRPC)
    # при малом числе юзеров и RTT >80мс можно поднять до 1m для увеличения скорости upload
    location /${path_xhttp} {
        client_max_body_size 0;
        client_body_buffer_size 512k;
        grpc_buffer_size 64k;

        client_body_timeout 120s;
        grpc_read_timeout 180s;
        grpc_send_timeout 180s;
        grpc_socket_keepalive on;

        grpc_set_header Host \$host;
        grpc_set_header X-Real-IP \$remote_addr;
        grpc_set_header X-Forwarded-For \$remote_addr;

        grpc_pass grpc://127.0.0.1:3333;
    }

    # Для сайта
    location /api/v1/authenticate {
        limit_except POST {
            deny all;
        }

        default_type application/json;

        add_header Set-Cookie "X-Auth-Token=\$request_id; Path=/; HttpOnly; Secure; SameSite=Lax" always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;

        return 401 '{"success":false,"code":"$AUTH_CODE","message":"$AUTH_MSG","request_id":"\$request_id"}';
    }

    location / {
        try_files \$uri \$uri/ =404;
    }

    location ~ /\.ht {
        deny all;
    }
}

server {
    listen 80;
    ${IPV6_LISTEN}
    server_name $DOMAIN;

    location /.well-known/acme-challenge/ {
        root /var/www/html;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF

nginx -t && systemctl restart nginx || { echo -e "${RED}❌ Ошибка в конфигурации Nginx!${NC}"; exit 1; }
echo -e "${GRN}✅ Конфигурация nginx обновлена.${NC}"

SCRIPT_DIR=/usr/local/etc/xray

# Генерируем или сохраняем ключи и переменные
if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_UUID" ]; then
    xray_uuid_vrv="$OLD_UUID"
else
    xray_uuid_vrv=$(xray uuid)
fi

if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_HY2_AUTH" ]; then
    xray_shortIds_vrv="$OLD_HY2_AUTH"
else
    xray_shortIds_vrv=$(openssl rand -hex 8)
fi

if [ "$UPDATE_MODE" = true ] && [ -n "$OLD_SOCKS_USER" ] && [ -n "$OLD_SOCKS_PASS" ]; then
    socksUser="$OLD_SOCKS_USER"
    socksPasw="$OLD_SOCKS_PASS"
else
    socksUser=$(openssl rand -base64 16 | tr -dc 'A-Za-z0-9' | head -c 6)
    socksPasw=$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 16)
fi

# Экспортируем переменные для envsubst
export xray_uuid_vrv xray_shortIds_vrv DOMAIN path_subpage path_xhttp WEB_PATH socksUser socksPasw fpBro

# Создаем JSON конфигурацию сервера Xray
cat << 'EOF' | envsubst > "$SCRIPT_DIR/config.json"
{
  "log": {
    "dnsLog": false,
    "access": "none",
    "error": "none",
    "loglevel": "none"
  },
  "dns": {
    "servers": [
      "https+local://8.8.4.4/dns-query",
      "https+local://8.8.8.8/dns-query",
      "https+local://1.1.1.1/dns-query",
      "localhost"
    ],
    "queryStrategy": "UseIPv4"
  },
  "inbounds": [
    {
      "tag": "vsRAWtlsVISION",
      "port": 443,
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "flow": "xtls-rprx-vision",
            "id": "${xray_uuid_vrv}"
          }
        ],
        "decryption": "none",
        "fallbacks": [
          {
            "dest": "/dev/shm/nginx.sock",
            "xver": 2
          }
        ]
      },
      "streamSettings": {
        "network": "raw",
        "security": "tls",
        "tlsSettings": {
          "certificates": [
            {
              "certificateFile": "/var/lib/xray/cert/fullchain.pem",
              "keyFile": "/var/lib/xray/cert/privkey.pem"
            }
          ],
          "minVersion": "1.2",
          "cipherSuites": "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256:TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256:TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384:TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384:TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256:TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256", 
          "alpn": [
            "h2", "http/1.1"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    },
    {
      "tag": "Hysteria2",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "hysteria",
      "settings": {
        "version": 2,
        "clients": [
          {
            "auth": "${xray_shortIds_vrv}"
          }
        ]
      },
      "streamSettings": {
        "network": "hysteria",
        "security": "tls",
        "tlsSettings": {
          "serverName": "$DOMAIN",
          "alpn": [
            "h3"
          ],
          "certificates": [
            {
              "usage": "encipherment",
              "certificateFile": "/var/lib/xray/cert/fullchain.pem",
              "keyFile": "/var/lib/xray/cert/privkey.pem"
            }
          ]
        },
        "hysteriaSettings": {
          "version": 2
        },
        "finalmask": {
          "quicParams": {
            "congestion": "bbr"
          }
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    },
    {
      "tag": "vsXHTTPtls",
      "port": 3333,
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${xray_uuid_vrv}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": {
          "mode": "stream-up",
          "path": "/${path_xhttp}"
        },
        "security": "none",
        "sockopt": {
          "acceptProxyProtocol": false,
          "trustedXForwardedFor": [ "X-Real-IP" ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    },
    {
      "tag": "socks5",
      "port": 10443,
      "listen": "127.0.0.1",
      "protocol": "mixed",
      "settings": {
        "ip": "127.0.0.1",
        "udp": true,
        "auth": "password",
        "accounts": [
          {
            "user": "${socksUser}",
            "pass": "${socksPasw}"
          }
        ]
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {},
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "ForceIPv4"
        }
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    },
	{
	  "tag": "warp",
	  "protocol": "socks",
	  "settings": {
		"servers": [
		  {
			"address": "127.0.0.1",
			"port": 40000
		  }
		]
	  },
	  "targetStrategy": "ForceIPv4v6"
	}
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "ip": [
          "geoip:private"
        ],
        "outboundTag": "block"
      },
      {
        "port": "25, 135, 137-139, 445",
        "outboundTag": "block"
      },
      {
        "protocol": [
          "bittorrent"
        ],
        "outboundTag": "block"
      },
      {
        "domain": [
          "geosite:category-ads",
          "geosite:private"
        ],
        "outboundTag": "block"
      },
      {
        "domain": [
          "domain:habr.com",
          "geosite:canva"
        ],
        "outboundTag": "direct"
      },
      {
        "domain": [
          "domain:ifconfig.me",
          "domain:checkip.amazonaws.com",
          "domain:ipify.org",
          "domain:2ip.io",
          "geosite:category-ip-geo-detect",
          "domain:vk.com",
          "domain:vk.company",
          "domain:mradx.net",
          "domain:userapi.com",
          "domain:vk-cdn.net",
          "domain:vkuservideo.net",
          "domain:vkuservideo.com",
          "domain:ru",
          "domain:su",
          "domain:xn--p1ai",
          "geosite:yandex",
          "geosite:vk",
          "geosite:category-ru"
        ],
        "outboundTag": "block"
      },
      {
        "ip": [
          "geoip:ru"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF

# Создаем JSON конфигурацию клиента
print_config() {
  local PROXY_OUTBOUND="$1"
  local REMARK="$2"

  cat << TPL
{
  "log": {
    "loglevel": "warning"
  },
  "dns": {
    "servers": [
      {
        "address": "https+local://77.88.8.8/dns-query",
        "domains": [
          "geosite:category-ru",
          "geosite:yandex",
          "geosite:vk",
          "domain:ru",
          "domain:su",
          "domain:xn--p1ai"
        ],
        "skipFallback": true
      },
      "https://8.8.4.4/dns-query",
      "https://8.8.8.8/dns-query",
      "https://1.1.1.1/dns-query"
    ],
    "queryStrategy": "UseIPv4"
  },
  "routing": {
    "domainMatcher": "hybrid",
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "domain": [
          "geosite:category-ads"
        ],
        "outboundTag": "block"
      },
      {
        "protocol": [
          "bittorrent"
        ],
        "outboundTag": "direct"
      },
      {
        "domain": [
          "domain:habr.com",
          "domain:apkmirror.com"
        ],
        "outboundTag": "proxy"
      },
      {
        "domain": [
          "geosite:private",
          "domain:ifconfig.me",
          "domain:checkip.amazonaws.com",
          "domain:ipify.org",
          "domain:2ip.io",
          "domain:ru",
          "domain:su",
          "domain:xn--p1ai",
          "geosite:category-ip-geo-detect",
          "geosite:apple",
          "geosite:apple-pki",
          "geosite:f-droid",
          "geosite:yandex",
          "geosite:vk",
          "geosite:category-ru"
        ],
        "outboundTag": "direct"
      },
      {
        "ip": [
          "geoip:ru",
          "geoip:private"
        ],
        "outboundTag": "direct"
      }
    ]
  },
  "inbounds": [
    {
      "tag": "socks-in",
      "protocol": "socks",
      "listen": "127.0.0.1",
      "port": 10808,
      "settings": {
        "udp": true
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    },
    {
      "tag": "socks-sb",
      "protocol": "mixed",
      "listen": "127.0.0.1",
      "port": 2080,
      "settings": {
        "udp": true
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    },
    {
      "tag": "http-in",
      "protocol": "http",
      "listen": "127.0.0.1",
      "port": 10809,
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    }
  ],
  "outbounds": [
    $PROXY_OUTBOUND,
    {
      "tag": "direct",
      "protocol": "freedom"
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "remarks": "$REMARK"
}
TPL
}

# --- Config 1: VLESS XHTTP TLS (Оптимальный для личного сервера: Stealth + High Upload + Буфер 20)
OUT_XHTTP='{
  "tag": "proxy",
  "protocol": "vless",
  "settings": {
    "vnext": [{
      "address": "$DOMAIN",
      "port": 443,
      "users": [{ "id": "${xray_uuid_vrv}", "encryption": "none" }]
    }]
  },
  "streamSettings": {
    "network": "xhttp",
    "xhttpSettings": {
      "mode": "stream-up",
      "path": "/${path_xhttp}",
      "extra": {
        "noGRPCHeader": true,
        "xPaddingBytes": "150-400",
        "scMaxEachPostBytes": 500000,
        "scMinPostsIntervalMs": "5-15",
        "scMaxBufferedPosts": 20,
        "scStreamUpServerSecs": "90-180",
        "xmux": {
          "maxConcurrency": "2-4",
          "cMaxReuseTimes": "800-1500",
          "hMaxReusableSecs": "900-1200"
        }
      }
    },
    "security": "tls",
    "tlsSettings": {
      "serverName": "$DOMAIN",
      "alpn": [
        "h2"
      ],
      "fingerprint": "$fpBro"
    }
  }
}'

# --- Config 2: VLESS RAW TLS VISION (Port 443 TCP)
OUT_VISION='{
  "tag": "proxy",
  "protocol": "vless",
  "settings": {
    "vnext": [{
      "address": "$DOMAIN",
      "port": 443,
      "users": [{ "id": "${xray_uuid_vrv}", "flow": "xtls-rprx-vision", "encryption": "none" }]
    }]
  },
  "streamSettings": {
    "network": "raw",
    "security": "tls",
    "tlsSettings": {
      "serverName": "$DOMAIN",
      "fingerprint": "$fpBro"
    }
  }
}'

# --- Config 3: HYSTERIA2 (Port 443 UDP)
HYSTERIA2='{
"tag": "proxy",
"protocol": "hysteria",
"settings": {
	"address": "$DOMAIN",
	"port": 443,
	"version": 2
},
"streamSettings": {
	"network": "hysteria",
	"security": "tls",
	"tlsSettings": {
		"serverName": "$DOMAIN",
		"alpn": [
			"h3"
		],
		"fingerprint": "$fpBro"
	},
	"hysteriaSettings": {
		"version": 2,
		"auth": "${xray_shortIds_vrv}"
	},
	"finalmask": {
		"quicParams": {
			"congestion": "bbr"
		}
	}
}
}'

# Порядок в клиентском конфиге: XHTTP -> RAW VISION -> HYSTERIA2
(
  echo "["
  print_config "$OUT_XHTTP"     "🇪🇺 VLESS XHTTP TLS stream-up"
  echo ","
  print_config "$OUT_VISION"    "🇪🇺 VLESS RAW TLS VISION"
  echo ","
  print_config "$HYSTERIA2"      "🇪🇺 HYSTERIA2"
  echo "]"
) | envsubst > "$WEB_PATH/$path_subpage.json"

systemctl restart xray
echo -e "Перезапуск XRAY"

# Формирование ссылок
subPageLink="https://$DOMAIN/$path_subpage.json"

linkTLS2="vless://${xray_uuid_vrv}@$DOMAIN:443?security=tls&alpn=h2&type=xhttp&mode=stream-up&path=%2F${path_xhttp}&extra=%7B%22noGRPCHeader%22%3Atrue%2C%22xPaddingBytes%22%3A%22150-400%22%2C%22scMaxEachPostBytes%22%3A500000%2C%22scMinPostsIntervalMs%22%3A%225-15%22%2C%22scMaxBufferedPosts%22%3A20%2C%22scStreamUpServerSecs%22%3A%2290-180%22%2C%22xmux%22%3A%7B%22maxConcurrency%22%3A%222-4%22%2C%22cMaxReuseTimes%22%3A%22800-1500%22%2C%22hMaxReusableSecs%22%3A%22900-1200%22%7D%7D&sni=$DOMAIN&fp=$fpBro#vlessXHTTPtls-stream-up"
linkTLS1="vless://${xray_uuid_vrv}@$DOMAIN:443?security=tls&type=tcp&headerType=&path=&host=&flow=xtls-rprx-vision&sni=$DOMAIN&fp=$fpBro&spx=%2F#vlessRAWtlsVision-autoXRAY"
hy2="hy2://${xray_shortIds_vrv}@$DOMAIN:443/?sni=$DOMAIN&alpn=h3#Hysteria2"

configListLink="https://$DOMAIN/$path_subpage.html"

CONFIGS_ARRAY=(
    "VLESS XHTTP TLS stream-up (для моста)|$linkTLS2"
    "VLESS RAW TLS VISION|$linkTLS1"
    "HYSTERIA2|$hy2"
)
ALL_LINKS_TEXT=""

# --- ЗАПИСЬ HEAD (СТАТИКА, МИНИФИЦИРОВАННЫЕ СТИЛИ И JS) ---
cat > "$WEB_PATH/$path_subpage.html" <<'EOF'
<!DOCTYPE html><html lang="ru"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1.0">
<meta name="robots" content="noindex,nofollow">
<title>autoXRAY configs</title>
<link rel="icon" type="image/svg+xml" href='data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0ibm9uZSIgc3Ryb2tlPSIjMDBCRkZGIiBzdHJva2Utd2lkdGg9IjIiIHN0cm9rZS1saW5lY2FwPSJyb3VuZCIgc3Ryb2tlLWxpbmVqb2luPSJyb3VuZCI+PHBhdGggZD0iTTIxIDJsLTIgMm0tNy42MSA3LjYxYTUuNSA1LjUgMCAxIDEtNy43NzggNy43NzggNS41IDUuNSAwIDAgMSA3Ljc3Ny03Ljc3N3ptMCAwTDE1LjUgNy41bTAgMGwzIDNMMjIgN2wtMy0zbS0zLjUgMy41TDE5IDQiLz48L3N2Zz4='>
<script src="https://cdnjs.cloudflare.com/ajax/libs/qrcode/1.5.1/qrcode.min.js"></script>
<style>
body{font-family:monospace;background:#121212;color:#e0e0e0;padding:10px;max-width:900px;margin:0 auto}h2{color:#c3e88d;border-top:2px solid #333;padding-top:20px;margin:15px 0 10px;font-size:18px}.config-row{background:#1e1e1e;border:1px solid #333;border-radius:6px;padding:5px;display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-bottom:8px}.config-label{background:#2c2c2c;color:#82aaff;padding:6px 10px;border-radius:4px;font-weight:700;font-size:13px;white-space:nowrap;min-width:140px;text-align:center}.config-code{flex:1;white-space:nowrap;overflow-x:auto;padding:8px;background:#121212;border-radius:4px;color:#c3e88d;font-size:12px;scrollbar-width:none}.config-code::-webkit-scrollbar{display:none}.btn-action{border:1px solid #555;padding:6px 12px;border-radius:4px;cursor:pointer;font-weight:700;font-size:12px;transition:all .2s;height:32px;display:flex;align-items:center;justify-content:center}.copy-btn{background:#333;color:#e0e0e0;min-width:60px}.copy-btn:hover{background:#c3e88d;color:#121212;border-color:#c3e88d}.qr-btn{background:#333;color:#82aaff;border-color:#82aaff;min-width:40px}.qr-btn:hover{background:#82aaff;color:#121212}.btn-group{display:flex;gap:10px;margin:10px 0 20px}.btn{flex:1;background:#2c2c2c;color:#c3e88d;border:1px solid #c3e88d;padding:10px;text-align:center;border-radius:6px;text-decoration:none;font-weight:700;font-size:14px}.btn:hover{background:#c3e88d;color:#121212}.btn.download{border-color:#82aaff;color:#82aaff}.btn.download:hover{background:#82aaff;color:#121212}.modal-overlay{display:none;position:fixed;top:0;left:0;width:100%;height:100%;background:rgba(0,0,0,.85);z-index:999;justify-content:center;align-items:center;backdrop-filter:blur(3px)}.modal-content{background:#1e1e1e;padding:20px;border-radius:10px;border:1px solid #82aaff;text-align:center}#qrcode{background:#fff;padding:10px;border-radius:6px;margin-bottom:10px}#qrcode canvas,#qrcode img{display:block;margin:0 auto}.qr-err{color:#c31e1e;font-size:13px;padding:10px;background:#fff;border-radius:4px;font-weight:700}.close-modal-btn{background:#c31e1e;color:#fff;border:none;padding:8px 20px;border-radius:4px;cursor:pointer}@media(max-width:600px){.config-label{width:100%;margin-bottom:2px}.config-code{min-width:100%;order:3}.btn-action{flex:1;order:2}}
</style>
<script>
function copyText(e,t){navigator.clipboard.writeText(document.getElementById(e).innerText.trim()).then(()=>{let o=t.innerText;t.innerText="OK",t.style.cssText="background:#c3e88d;color:#121212",setTimeout(()=>{t.innerText=o,t.style.cssText=""},1500)}).catch(e=>console.error(e))}
function showQR(e){
    let t=document.getElementById(e).innerText.trim(),o=document.getElementById("qrModal"),n=document.getElementById("qrcode");
    n.innerHTML="";
    if(e==='cAll'||t.length>1800){
        n.innerHTML="<div class='qr-err'>❌ Слишком много данных для одного QR-кода.<br>Используйте кнопку Copy.</div>";
        o.style.display="flex";
        return;
    }
    let c=document.createElement("canvas");
    n.appendChild(c);
    QRCode.toCanvas(c,t,{width:256,margin:2,errorCorrectionLevel:'L'},function(err){
        if(err){
            console.error(err);
            n.innerHTML="<div class='qr-err'>❌ Ошибка создания QR.<br>Скопируйте ссылку вручную.</div>";
        }
    });
    o.style.display="flex";
}
function closeModal(){document.getElementById("qrModal").style.display="none"}
window.onclick=function(e){e.target==document.getElementById("qrModal")&&closeModal()};
</script>
</head><body>
EOF

# --- ЗАПИСЬ BODY (ДИНАМИЧЕСКИЕ ДАННЫЕ) ---
cat >> "$WEB_PATH/$path_subpage.html" <<EOF

<h2>📂 Ссылка на подписку (готовый конфиг клиента с роутингом)</h2>
<div class="config-row">
    <div class="config-label">Subscription</div>
    <div class="config-code" id="subLink">$subPageLink</div>
    <button class="btn-action copy-btn" onclick="copyText('subLink', this)">Copy</button>
    <button class="btn-action qr-btn" onclick="showQR('subLink')">QR</button>
</div>


<h2>📱 Приложение HAPP (Windows/Android/iOS/MAC/Linux)</h2>

<div class="btn-group">
    <a href="happ://add/$subPageLink" class="btn">⚡ Add to HAPP</a>
    <a href="https://www.happ.su/main/ru" target="_blank" class="btn download">⬇️ Download App</a>
</div>
<p>Маршрутизацию нужно выключить, она тут встроенная. По умолчанию она выключена - включается, если вы пользовались сторонними сервисами.</p>


<h2>➡️ Конфиги</h2>
EOF

# Цикл генерации строк конфигов (XHTTP -> RAW VISION -> HY2)
idx=1
for item in "${CONFIGS_ARRAY[@]}"; do
    title="${item%%|*}"
    link="${item#*|}"
    
    if [ -z "$ALL_LINKS_TEXT" ]; then ALL_LINKS_TEXT="$link"; else ALL_LINKS_TEXT="$ALL_LINKS_TEXT<br>$link"; fi
    
    cat >> "$WEB_PATH/$path_subpage.html" <<EOF
<div class="config-row">
    <div class="config-label">$title</div>
    <div class="config-code" id="c$idx">$link</div>
    <button class="btn-action copy-btn" onclick="copyText('c$idx', this)">Copy</button>
    <button class="btn-action qr-btn" onclick="showQR('c$idx')">QR</button>
</div>
EOF
    ((idx++))
done

# Дописываем конец страницы
cat >> "$WEB_PATH/$path_subpage.html" <<EOF
<h2>💠 Все конфиги вместе</h2>
<div class="config-row">
    <div class="config-code" id="cAll" style="max-height:60px;white-space:pre-wrap;word-break:break-all">$ALL_LINKS_TEXT</div>
    <button class="btn-action copy-btn" onclick="copyText('cAll', this)">Copy ALL</button>
</div>

<div><a style="color:white;margin:40px auto 20px;display:block;text-align:center;" href="https://github.com/xVRVx/autoXRAY">https://github.com/xVRVx/autoXRAY</a></div>

<div id="qrModal" class="modal-overlay"><div class="modal-content"><div id="qrcode"></div><button class="close-modal-btn" onclick="closeModal()">Close</button></div></div>
</body></html>
EOF

# --- ФИНАЛЬНАЯ ПРОВЕРКА ---
echo -e "\n${YEL}=== Финальная проверка статусов ===${NC}"

if systemctl is-active --quiet nginx; then
    echo -e "Nginx: ${GRN}RUNNING${NC}"
else
    echo -e "Nginx: ${RED}STOPPED/ERROR${NC}"
fi

if systemctl is-active --quiet xray; then
    echo -e "XRAY: ${GRN}RUNNING${NC}"
else
    echo -e "XRAY: ${RED}STOPPED/ERROR${NC}"
fi

echo -e "\n"

echo -e "${YEL}VLESS XHTTP TLS stream-up (Порт 443 TCP - для моста) ${NC}
$linkTLS2

${YEL}VLESS RAW TLS VISION (Порт 443 TCP) ${NC}
$linkTLS1

${YEL}HYSTERIA2 (Порт 443 UDP) ${NC}
$hy2

${YEL}Ваша json страничка подписки ${NC}
$subPageLink

${YEL}Ссылка на сохраненные конфиги ${NC}
${GRN}$configListLink ${NC}

Скопируйте подписку в специализированное приложение:
- iOS: Happ или v2RayTun или v2rayN
- Android: Happ или v2RayTun или v2rayNG
- Windows: конфиги Happ или winLoadXRAY или v2rayN
	для vless v2RayTun или Throne

Внутри клиента открыт socks5 на 10808, 2080 и http на 10809.

${GRN}Поддержать автора: https://github.com/xVRVx/autoXRAY ${NC}
"