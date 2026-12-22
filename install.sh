#!/usr/bin/env bash
set -Eeuo pipefail
umask 022
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
repo=https://github.com/Webterrorist419/cloud.git
base=/opt/kelvorian-releases
web=/var/www/cloud
conf=/etc/nginx/conf.d/kelvorian-cloud.conf
unit=/etc/systemd/system/kelvorian-cloud.service
settings=/etc/kelvorian-cloud/settings
command_path=/usr/local/bin/kelvorian-cloud
hook=/etc/letsencrypt/renewal-hooks/deploy/kelvorian-cloud
acme=/var/lib/kelvorian-acme
die(){ echo "Ошибка: $*" >&2; exit 1; }
ask(){ read -r -p "$1" "$2" </dev/tty || die "Нужен интерактивный терминал."; }
[[ $EUID = 0 ]] || die "Запустите установщик через sudo или от root."
[[ -d /run/systemd/system ]] || die "Требуется Ubuntu или Debian с systemd."
choice='' agree='' value=''
action=${1:-menu}
if [[ $action = menu ]]; then
    printf '\nKelvorian Cloud\n1. Установить\n2. Обновить\n3. Изменить домен, IP или SSL\n4. Состояние службы\n0. Выход\n'
    ask 'Выберите действие: ' choice
    case $choice in
        1) action=install;; 2) action=update;; 3) action=configure;;
        4) exec systemctl status kelvorian-cloud --no-pager;;
        0) exit 0;; *) die "Нет такого пункта.";;
    esac
fi
case $action in
    install) [[ ! -e $settings ]] || die "Сайт установлен. Используйте kelvorian-cloud update.";;
    update|configure) [[ -f $settings ]] || die "Сначала выполните установку.";;
    *) die "Допустимые команды: install, update, configure.";;
esac

# Каждое обновление использует установщик из того же коммита, что и приложение.
if [[ ${2:-} != --deploy ]]; then
    exec 9>/run/kelvorian-cloud.lock
    flock -n 9 || die "Уже запущен другой установщик."
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    if ! command -v git >/dev/null || [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]; then
        apt-get update
        apt-get install -y git ca-certificates
    fi
    if [[ $action = configure ]]; then
        bash "$command_path" configure --deploy "$work"
        exit
    else
        echo "Получаю ветку main с GitHub…"
        git clone --quiet --depth 1 -b main "$repo" "$work/src"
        src=$work/src
    fi
    bash "$src/install.sh" "$action" --deploy "$work"
    exit
fi
work=$3
src=$(cd "$(dirname "$0")" && pwd -P)
domain=cloud.kelvorian.online
mode=1
email=''
cert=''
key=''
listen_ip=''
if [[ -f $settings ]]; then
    mapfile -t saved < "$settings"
    domain=${saved[0]}; mode=${saved[1]}; email=${saved[2]}
    cert=${saved[3]}; key=${saved[4]}
    listen_ip=${saved[5]:-0.0.0.0}
elif [[ -e $web || -L $web || -e $conf || -e $unit || -e $base/current || -e $command_path ]]; then
    die "Обнаружена прежняя установка или занятые пути. Сохраните её и освободите пути по инструкции в README."
fi
if [[ $action != update ]]; then
    ask "Домен без https:// [$domain]: " value
    domain=${value:-$domain}
    domain=${domain,,}
    addresses=()
    if command -v ip >/dev/null; then
        mapfile -t addresses < <(ip -o -4 addr show scope global | awk -F '[ /]+' '{print $4}' | sort -u)
    fi
    if (( ${#addresses[@]} )); then
        echo "IPv4 на сервере: ${addresses[*]}"
        if [[ -z $listen_ip && ${#addresses[@]} = 1 ]]; then listen_ip=${addresses[0]}; fi
    fi
    echo "Укажите IPv4 интерфейса для портов 80 и 443. За NAT вводите локальный адрес."
    echo "0.0.0.0 — все IPv4, 127.0.0.1 — только локальные подключения."
    ask "IPv4 для Nginx${listen_ip:+ [$listen_ip]}: " value
    listen_ip=${value:-$listen_ip}
    [[ -n $listen_ip ]] || die "Введите IPv4 сервера."
    printf '1. Выпустить SSL через Lets Encrypt (нужны DNS и порт 80)\n2. Использовать готовый сертификат и ключ\n'
    ask "Вариант SSL [$mode]: " value
    mode=${value:-$mode}
    case $mode in
        1) ask "Почта для Lets Encrypt [$email]: " value
           email=${value:-$email}
           ask "Принимаете условия Lets Encrypt (https://letsencrypt.org/repository/)? [да/нет]: " agree
           [[ $agree = да ]] || die "Выпуск сертификата отменён.";;
        2) ask "Полный путь до fullchain.pem [$cert]: " value; cert=${value:-$cert}
           ask "Полный путь до privkey.pem [$key]: " value; key=${value:-$key};;
        *) die "Неизвестный вариант SSL.";;
    esac
fi
[[ ${#domain} -le 253 && $domain =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || die "Некорректный домен."
packages=(python3 python3-venv curl openssl)
if ! command -v nginx >/dev/null; then packages+=(nginx); fi
if [[ $mode = 1 ]]; then
    [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "Некорректная почта."
    command -v certbot >/dev/null || packages+=(certbot)
    cert=/etc/letsencrypt/live/$domain/fullchain.pem
    key=/etc/letsencrypt/live/$domain/privkey.pem
elif [[ $mode = 2 ]]; then
    for path in "$cert" "$key"; do
        [[ $path =~ ^/[a-zA-Z0-9_./-]+$ && -s $path ]] || die "Не найден сертификат или ключ: $path"
    done
else die "Проверьте настройки SSL."; fi
missing=()
for pkg in "${packages[@]}"; do
    dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed' || missing+=("$pkg")
done
if (( ${#missing[@]} )); then
    echo "Устанавливаю пакеты: ${missing[*]}"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
fi
python3 -c 'import sys; sys.exit(sys.version_info < (3,10))' || die "Нужен Python 3.10 или новее."
# Проверяем адрес до изменения конфигурации и выпуска сертификата.
python3 - "$listen_ip" <<'PY'
import ipaddress, socket, sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
    if ip.is_multicast or ip.is_reserved or str(ip) != sys.argv[1]:
        raise ValueError
except ValueError:
    sys.exit('Ошибка: нужен корректный IPv4 без порта и маски.')
try:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind((str(ip), 0))
except OSError:
    sys.exit(f'Ошибка: адрес {ip} недоступен для привязки на этом сервере.')
PY
probe_ip=$listen_ip
if [[ $listen_ip = 0.0.0.0 ]]; then probe_ip=127.0.0.1; fi
echo "Адреса сайта: $listen_ip:80 и $listen_ip:443"
nginx -T > "$work/nginx"
grep -Eq '^[[:space:]]*include[[:space:]]+/etc/nginx/conf\.d/\*\.conf;' "$work/nginx" || die "Подключите /etc/nginx/conf.d/*.conf в секции http Nginx."
if awk -v file="$conf:" -v host="$domain" '
    /^# configuration file / {skip=($4==file)}
    !skip && $1=="server_name" {for(i=2;i<=NF;i++){sub(/;$/,"",$i);if($i==host)found=1}}
    END{exit !found}' "$work/nginx"; then
    die "Домен $domain уже настроен в другом конфиге Nginx."
fi
install -d /var/www "$base" /etc/nginx/conf.d "$acme/.well-known/acme-challenge"
install -d -m 700 /etc/kelvorian-cloud
if [[ $action = configure ]]; then
    release=$(readlink -e "$base/current")
else
    release=$(mktemp -d "$base/release-XXXXXXXX")
    discard_unfinished(){
        if [[ ! "$release" -ef "$base/current" && ! "$release/public" -ef "$web" ]]; then
            rm -rf --one-file-system -- "$release"
        fi
    }
    trap discard_unfinished EXIT
    chmod 755 "$release"
    git -C "$src" archive HEAD app.py favicon.svg index.html cloud.conf kelvorian-cloud.service requirements.txt test_cloud.py | tar -x -C "$release"
    git -C "$src" rev-parse --short HEAD > "$release/version"
    echo "Устанавливаю зависимости и проверяю приложение…"
    python3 -m venv "$release/venv"
    "$release/venv/bin/pip" install --no-cache-dir -q -r "$release/requirements.txt"
    "$release/venv/bin/python" -B "$release/test_cloud.py"
    rm -f -- "$release/requirements.txt" "$release/test_cloud.py"
fi
mkdir -p "$release/public"
cp "$release/favicon.svg" "$release/public/"
sed "s/cloud\.kelvorian\.online/$domain/g" "$release/index.html" > "$work/index.html"
printf '%s\n' "$domain" "$mode" "$email" "$cert" "$key" "$listen_ip" > "$work/settings"

files=("$conf" "$unit" "$base/current" "$web" "$settings" "$command_path" "$release/public/index.html" "$hook")
for i in "${!files[@]}"; do
    f=${files[i]}
    if [[ -e $f || -L $f ]]; then
        [[ ! -d $f || -L $f ]] || die "Не заменяю каталог $f."
        cp -a "$f" "$work/save$i"
    fi
done
rollback(){
    local code=$?
    (( code != 0 )) || return 0
    set +e
    echo "Установка не завершена. Возвращаю прежние настройки…" >&2
    if [[ $action = install ]]; then systemctl disable --now kelvorian-cloud 2>/dev/null; fi
    for i in "${!files[@]}"; do
        f=${files[i]}
        rm -f -- "$f"
        if [[ -e $work/save$i || -L $work/save$i ]]; then cp -a "$work/save$i" "$f"; fi
    done
    systemctl daemon-reload
    if [[ $action != install ]]; then systemctl restart kelvorian-cloud; fi
    nginx -t && systemctl reload nginx
    if [[ $action != configure ]]; then discard_unfinished; fi
}
trap rollback EXIT
trap 'exit 1' INT TERM
activate(){
    nginx -t
    systemctl enable --now nginx
    systemctl reload nginx
}
cat > "$work/http" <<EOF
server {
    listen $listen_ip:80;
    server_name $domain;
    location ^~ /.well-known/acme-challenge/ { root $acme; }
    location / { return 301 https://$domain\$request_uri; }
}
EOF
if [[ $mode = 1 ]]; then
    if [[ $action != update || ! -s $cert ]]; then
        install -m 644 "$work/http" "$conf"
        activate
        echo "Запрашиваю сертификат для $domain…"
        certbot certonly --webroot -w "$acme" -d "$domain" --cert-name "$domain" \
            --email "$email" --agree-tos --non-interactive --keep-until-expiring
    fi
    install -d "$(dirname "$hook")"
    printf '#!/bin/sh\nnginx -t && systemctl reload nginx\n' > "$hook"
    chmod 755 "$hook"
    if systemctl cat certbot.timer >/dev/null 2>&1; then systemctl enable --now certbot.timer; fi
fi
openssl x509 -in "$cert" -noout -checkend 0 || die "Сертификат просрочен."
cat "$work/http" > "$work/site"
sed -e "s|@IP@|$listen_ip|g" -e "s|@DOMAIN@|$domain|g" -e "s|@CERT@|$cert|g" -e "s|@KEY@|$key|g" "$release/cloud.conf" >> "$work/site"
install -m 644 "$work/index.html" "$release/public/index.html"
ln -sfnT "$release" "$base/current"
ln -sfnT "$release/public" "$web"
install -m 644 "$release/kelvorian-cloud.service" "$unit"
install -m 644 "$work/site" "$conf"
nginx -t
systemctl daemon-reload
systemctl enable kelvorian-cloud
systemctl restart kelvorian-cloud
activate
# reload возвращает управление до запуска новых рабочих процессов Nginx.
probe_cloud(){
    local route expected
    curl --noproxy '*' -fsS --max-time 3 -o "$work/status" \
        http://127.0.0.1:18640/api/me || return 1
    local redirect
    redirect=$(curl --noproxy '*' -sS --resolve "$domain:80:$probe_ip" --max-time 3 \
        -o /dev/null -w '%{http_code} %{redirect_url}' "http://$domain/") || return 1
    if [[ $redirect != "301 https://$domain/" ]]; then
        echo "На $probe_ip:80 нет ожидаемого перенаправления на HTTPS." >&2
        return 1
    fi
    for route in / /api/me; do
        curl --noproxy '*' -fsS --resolve "$domain:443:$probe_ip" --max-time 4 \
            -o "$work/result" "https://$domain$route" || return 1
        expected=$work/status
        if [[ $route = / ]]; then expected=$web/index.html; fi
        cmp -s "$work/result" "$expected" || {
            echo "Ответ https://$domain$route не совпадает с текущей версией сайта." >&2
            return 1
        }
    done
}
wait_cloud(){
    local deadline=$((SECONDS + 30))
    echo "Проверяю запуск приложения и HTTPS для $domain на $probe_ip:443…"
    until probe_cloud 2>"$work/probe.log"; do
        if (( SECONDS >= deadline )); then
            cat "$work/probe.log" >&2
            echo "Проверка не прошла. Состояние до отката:" >&2
            if command -v ss >/dev/null; then
                ss -ltnp '( sport = :80 or sport = :443 or sport = :18640 )' >&2 || true
            fi
            systemctl is-active nginx kelvorian-cloud >&2 || true
            if [[ -r /var/log/nginx/error.log ]]; then
                tail -n 80 /var/log/nginx/error.log | grep -E 'bind\(\).*:443|still could not bind|\[emerg\]' | tail -n 6 >&2 || true
            fi
            echo "Проверьте, может ли Nginx слушать $listen_ip:80 и $listen_ip:443 и не занят ли порт другой службой." >&2
            return 1
        fi
        sleep 1
    done
}
wait_cloud
install -m 600 "$work/settings" "$settings"
if [[ $action != configure ]]; then install -m 755 "$src/install.sh" "$command_path"; fi
trap - EXIT

# До успешной проверки HTTPS предыдущая версия нужна для отката.
if [[ $action != configure && "$release" -ef "$base/current" && "$release/public" -ef "$web" ]]; then
    for old in "$base"/release-????????; do
        [[ -d $old && ! -L $old && ! "$old" -ef "$release" ]] || continue
        [[ ${old##*/} =~ ^release-[a-zA-Z0-9]{8}$ ]] || continue
        [[ -f $old/app.py && -f $old/kelvorian-cloud.service && -f $old/version ]] || continue
        grep -Eq '^[0-9a-f]{7,40}$' "$old/version" || continue
        rm -rf --one-file-system -- "$old" || echo "Не удалось удалить старую версию $old" >&2
    done
    # Удаляем только неизменённую копию из прежней инструкции.
    bootstrap=/root/kelvorian-install.sh
    if [[ -f $bootstrap && ! -L $bootstrap ]] &&
        echo "4420897d2255d91de7f871f6721c8d77c4d82587bc05b8dec09661753b4f4870  $bootstrap" | sha256sum --status -c -; then
        rm -f -- "$bootstrap" || echo "Не удалось убрать старый установщик." >&2
    fi
fi
echo "Готово! https://$domain/ · версия $(cat "$release/version")"
echo "Обновление: sudo kelvorian-cloud update"
echo "Домен, IP и SSL: sudo kelvorian-cloud configure"
