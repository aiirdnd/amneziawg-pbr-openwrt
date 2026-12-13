#!/bin/sh
# Ubuntu host: AmneziaWG upstream tunnel + Docker-container policy routing.

set -eu
umask 077

fail() { printf 'Ошибка: %s\n' "$1" >&2; exit 1; }
info() { printf '\033[32;1m%s\033[0m\n' "$1"; }

[ "$(id -u)" -eq 0 ] || fail "запустите скрипт от root"
[ -r /etc/os-release ] || fail "не удалось определить дистрибутив"
. /etc/os-release
[ "${ID:-}" = ubuntu ] || fail "скрипт предназначен для Ubuntu"
command -v apt-get >/dev/null 2>&1 || fail "не найден apt-get"

printf 'Файл клиентской конфигурации AmneziaWG [например /root/upstream.conf]: '
IFS= read -r SOURCE_CONF || fail "ввод прерван"
case "$SOURCE_CONF" in /*) ;; *) fail "укажите абсолютный путь к конфигурации" ;; esac
printf '%s\n' "$SOURCE_CONF" | grep -Eq '^[a-zA-Z0-9_./-]+$' || fail "путь не должен содержать пробелы или специальные символы"
[ -f "$SOURCE_CONF" ] && [ -r "$SOURCE_CONF" ] || fail "файл конфигурации не найден или недоступен"

printf 'Имя интерфейса [awg-upstream]: '
IFS= read -r IFACE || fail "ввод прерван"
IFACE=${IFACE:-awg-upstream}
printf '%s\n' "$IFACE" | grep -Eq '^[a-zA-Z0-9_=.-]{1,15}$' || fail "некорректное имя интерфейса"

printf 'IPv4-адрес(а) Docker bridge на хосте [172.17.0.1]: '
IFS= read -r DOCKER_GATEWAYS || fail "ввод прерван"
DOCKER_GATEWAYS=${DOCKER_GATEWAYS:-172.17.0.1}
printf '%s\n' "$DOCKER_GATEWAYS" | grep -Eq '^[0-9. ,]+$' || fail "укажите IPv4-адреса через пробел или запятую"
DOCKER_GATEWAYS=$(printf '%s' "$DOCKER_GATEWAYS" | tr ',' ' ')
for address in $DOCKER_GATEWAYS; do
    printf '%s\n' "$address" | awk -F. 'NF != 4 { exit 1 } { for (i=1; i<=4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1 }' || fail "некорректный IPv4-адрес Docker gateway: $address"
done

printf '\nСписок доменов для маршрутизации:\n1) Россия: сервер находится в России\n2) Россия: сервер находится за пределами России\n3) Украина\nНомер [1-3]: '
IFS= read -r COUNTRY || fail "ввод прерван"
case "$COUNTRY" in
    1) DOMAIN_URL=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Russia/inside-dnsmasq-nfset.lst ;;
    2) DOMAIN_URL=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Russia/outside-dnsmasq-nfset.lst ;;
    3) DOMAIN_URL=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Ukraine/inside-dnsmasq-nfset.lst ;;
    *) fail "выберите 1, 2 или 3" ;;
esac

printf '\nБудут установлены системные пакеты и настроены AWG, nftables и dnsmasq. Продолжить? [y/N]: '
IFS= read -r CONFIRM || fail "ввод прерван"
case "$CONFIRM" in y|Y|yes|YES) ;; *) fail "отменено пользователем" ;; esac

# The upstream Ubuntu instructions require at least one enabled deb-src source.
HAS_DEB_SRC=0
for source_file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "$source_file" ] || continue
    if awk '
        tolower($1) == "deb-src" { found=1 }
        tolower($1) == "types:" { for (i=2; i<=NF; i++) if (tolower($i) == "deb-src") found=1 }
        END { exit(found ? 0 : 1) }
    ' "$source_file"; then
        HAS_DEB_SRC=1
        break
    fi
done
[ "$HAS_DEB_SRC" -eq 1 ] || fail "включите хотя бы один deb-src источник APT (для Ubuntu 24.04 — Types: deb deb-src в ubuntu.sources), как требует инструкция AmneziaWG"

export DEBIAN_FRONTEND=noninteractive
KERNEL_HEADERS="linux-headers-$(uname -r)"
apt-get update || fail "apt-get update завершился с ошибкой"
apt-get install -y iproute2 nftables dnsmasq curl jq ca-certificates \
    software-properties-common python3-launchpadlib gnupg2 "$KERNEL_HEADERS" || \
    fail "не удалось установить зависимости, включая headers для ядра $(uname -r)"
add-apt-repository -y ppa:amnezia/ppa || fail "не удалось подключить PPA ppa:amnezia/ppa"
apt-get update || fail "apt-get update после подключения PPA завершился с ошибкой"
apt-get install -y amneziawg || fail "не удалось установить пакет amneziawg из PPA Amnezia"
command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1 || fail "после установки amneziawg не найдены awg и awg-quick"
modprobe amneziawg || fail "не удалось загрузить модуль amneziawg; проверьте DKMS и headers для текущего ядра"

BASE=/etc/awg-pbr
CONF_DIR=/etc/amnezia/awg
mkdir -p "$BASE" "$CONF_DIR" /etc/dnsmasq.d
chmod 700 "$BASE" "$CONF_DIR"
CONF="$CONF_DIR/$IFACE.conf"
[ ! -e "$CONF" ] || fail "$CONF уже существует; сначала сохраните или удалите его вручную"

# Keep the provided peer parameters, but disable awg-quick's automatic routing;
# the dedicated policy-routing table below owns only marked destinations.
awk '
    /^\[Interface\][[:space:]]*$/ { in_interface=1; found_interface=1; print; next }
    /^\[/ { if ($0 !~ /^\[Interface\][[:space:]]*$/) in_interface=0 }
    in_interface && /^[[:space:]]*(Table|DNS)[[:space:]]*=/ { next }
    { print }
    END { if (!found_interface) exit 2 }
' "$SOURCE_CONF" > "$CONF.tmp" || { rm -f "$CONF.tmp"; fail "не удалось прочитать [Interface] из конфигурации"; }
# Insert Table=off immediately after [Interface].
awk '{ print; if ($0 ~ /^\[Interface\][[:space:]]*$/) { print "Table = off"; found=1 } } END { if (!found) exit 2 }' "$CONF.tmp" > "$CONF" || { rm -f "$CONF.tmp" "$CONF"; fail "в конфигурации нет секции [Interface]"; }
rm -f "$CONF.tmp"
chmod 600 "$CONF"
umask 022
if ! awg-quick strip "$CONF" >/dev/null 2>&1; then
    rm -f "$CONF"
    fail "awg-quick не принял конфигурацию; исходный файл не изменён"
fi

mkdir -p /etc/iproute2
if ! grep -Eq '^[[:space:]]*100[[:space:]]+awg_pbr([[:space:]]|$)' /etc/iproute2/rt_tables; then
    printf '100 awg_pbr\n' >> /etc/iproute2/rt_tables
fi

cat > "$BASE/nftables.nft" <<'NFT_EOF'
table inet awg_pbr {
    set vpn_domains {
        type ipv4_addr
        flags interval
    }
    set vpn_asn {
        type ipv4_addr
        flags interval
        auto-merge
    }
    chain mark_docker_traffic {
        type filter hook prerouting priority mangle; policy accept;
        iifname "docker0" ip daddr @vpn_domains meta mark set 0x1
        iifname "docker0" ip daddr @vpn_asn meta mark set 0x1
        iifname "br-*" ip daddr @vpn_domains meta mark set 0x1
        iifname "br-*" ip daddr @vpn_asn meta mark set 0x1
    }
}
NFT_EOF

cat > /usr/local/sbin/awg-pbr-apply <<'APPLY_EOF'
#!/bin/sh
set -eu
NFT=/etc/awg-pbr/nftables.nft
IFACE='__IFACE__'
# Create only this script's own table once; leave Docker/host rules and live sets intact.
if ! nft list table inet awg_pbr >/dev/null 2>&1; then
    nft -f "$NFT"
fi
while ip rule del priority 10010 fwmark 0x1/0xffffffff table awg_pbr 2>/dev/null; do :; done
ip rule add priority 10010 fwmark 0x1/0xffffffff table awg_pbr
ip route replace default dev "$IFACE" table awg_pbr
APPLY_EOF
sed -i "s/__IFACE__/$IFACE/g" /usr/local/sbin/awg-pbr-apply
chmod 755 /usr/local/sbin/awg-pbr-apply
cat > /etc/sysctl.d/90-awg-pbr.conf <<'SYSCTL_EOF'
net.ipv4.ip_forward=1
SYSCTL_EOF
sysctl -q -w net.ipv4.ip_forward=1 || fail "не удалось включить IPv4 forwarding"

# systemd owns tunnel lifecycle; an explicit config path also works when AWG
# packages use a non-standard default configuration directory.
AWG_QUICK=$(command -v awg-quick)
cat > "/etc/systemd/system/awg-upstream.service" <<UNIT_EOF
[Unit]
Description=AmneziaWG upstream tunnel for Docker PBR
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$AWG_QUICK up $CONF
ExecStartPost=/usr/local/sbin/awg-pbr-apply
ExecStop=$AWG_QUICK down $CONF

[Install]
WantedBy=multi-user.target
UNIT_EOF

cat > /etc/systemd/system/awg-pbr.service <<'UNIT_EOF'
[Unit]
Description=Policy routing for selected Docker traffic via AmneziaWG
Requires=awg-upstream.service
After=awg-upstream.service network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/awg-pbr-apply

[Install]
WantedBy=multi-user.target
UNIT_EOF

# Make dnsmasq listen on Docker bridge gateway addresses so containers can use
# it as their DNS resolver and populate the nft set from queried domains.
DNS_LISTEN=""
for address in $DOCKER_GATEWAYS; do
    DNS_LISTEN="$DNS_LISTEN $address"
done
cat > /etc/dnsmasq.d/awg-pbr.conf <<DNS_EOF
bind-dynamic
listen-address=$DNS_LISTEN
DNS_EOF

# Ubuntu's resolvconf integration may point dnsmasq at a missing
# /run/dnsmasq/resolv.conf. Use systemd-resolved's live upstream list instead;
# this instance is only for Docker bridges, not the host's loopback resolver.
if [ -r /run/systemd/resolve/resolv.conf ]; then
    mkdir -p /etc/systemd/system/dnsmasq.service.d
    cat > /etc/systemd/system/dnsmasq.service.d/awg-pbr.conf <<'DNS_UNIT_EOF'
[Service]
Environment=RESOLV_CONF=/run/systemd/resolve/resolv.conf
Environment=DNSMASQ_EXCEPT=lo
DNS_UNIT_EOF
fi

printf 'Загружаю доменный список...\n'
curl -fLsS --connect-timeout 5 --max-time 60 "$DOMAIN_URL" -o "$BASE/domains.raw" || fail "не удалось загрузить доменный список"
[ -s "$BASE/domains.raw" ] || fail "загруженный доменный список пуст"
# The source list targets OpenWrt's fw4 table; redirect its nftset entries to ours.
sed 's/#inet#fw4#vpn_domains/#inet#awg_pbr#vpn_domains/g' "$BASE/domains.raw" > /etc/dnsmasq.d/awg-pbr-domains.conf
chmod 644 /etc/dnsmasq.d/awg-pbr-domains.conf

cat > /usr/local/sbin/update-awg-pbr-domains <<'DOMAIN_SCRIPT_EOF'
#!/bin/sh
set -eu
URL='__DOMAIN_URL__'
TMP=$(mktemp --suffix=.conf /etc/dnsmasq.d/awg-pbr-domains.XXXXXX)
trap 'rm -f "$TMP" "$TMP.raw"' EXIT HUP INT TERM
curl -fLsS --connect-timeout 5 --max-time 60 "$URL" -o "$TMP.raw"
sed 's/#inet#fw4#vpn_domains/#inet#awg_pbr#vpn_domains/g' "$TMP.raw" > "$TMP"
rm -f "$TMP.raw"
[ -s "$TMP" ] || { echo 'Доменный список пуст; прежний файл не изменён' >&2; exit 1; }
chmod 644 "$TMP"
dnsmasq --test >/dev/null
mv "$TMP" /etc/dnsmasq.d/awg-pbr-domains.conf
systemctl restart dnsmasq
echo 'Доменный список обновлён.'
DOMAIN_SCRIPT_EOF
sed -i "s|__DOMAIN_URL__|$DOMAIN_URL|" /usr/local/sbin/update-awg-pbr-domains
chmod 755 /usr/local/sbin/update-awg-pbr-domains
cat > /etc/systemd/system/update-awg-pbr-domains.service <<'UNIT_EOF'
[Unit]
Description=Update AmneziaWG PBR domain list
After=network-online.target awg-pbr.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/update-awg-pbr-domains
UNIT_EOF
cat > /etc/systemd/system/update-awg-pbr-domains.timer <<'UNIT_EOF'
[Unit]
Description=Refresh AmneziaWG PBR domain list every 8 hours

[Timer]
OnBootSec=5min
OnUnitActiveSec=8h
Persistent=true

[Install]
WantedBy=timers.target
UNIT_EOF

cat > "$BASE/asns.conf" <<'ASN_EOF'
# Один ASN на строку. Префиксы обновляются из RIPEstat.
# Telegram
62041
59930
# Meta (включая WhatsApp)
32934
# Apple (включая iMessage и FaceTime)
714
6185
ASN_EOF
chmod 600 "$BASE/asns.conf"

cat > /usr/local/sbin/update-awg-pbr-asns <<'ASN_SCRIPT_EOF'
#!/bin/sh
set -eu
CONFIG=/etc/awg-pbr/asns.conf
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    { value=$1; sub(/^AS/, "", value); if (value !~ /^[0-9]+$/ || value < 1 || value > 4294967295) exit 1; print value }
' "$CONFIG" > "$TMP/asns.raw" || { echo 'Некорректный ASN в asns.conf' >&2; exit 1; }
sort -nu "$TMP/asns.raw" > "$TMP/asns"
[ -s "$TMP/asns" ] || { echo 'Список ASN пуст' >&2; exit 1; }
: > "$TMP/prefixes"
while IFS= read -r asn; do
    curl -fLsS --connect-timeout 5 --max-time 30 --retry 2 \
      "https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS$asn" -o "$TMP/AS$asn.json"
    jq -er '.data.prefixes[].prefix | select(test("^[0-9.]+/[0-9]+$"))' "$TMP/AS$asn.json" >> "$TMP/prefixes"
done < "$TMP/asns"
# Validate and normalize IPv4 CIDRs before atomically replacing the nft set.
awk -F'[./]' '
    NF != 5 { next }
    $1>255 || $2>255 || $3>255 || $4>255 || $5<8 || $5>32 { next }
    $1!~/^[0-9]+$/ || $2!~/^[0-9]+$/ || $3!~/^[0-9]+$/ || $4!~/^[0-9]+$/ || $5!~/^[0-9]+$/ { next }
    { print }
' "$TMP/prefixes" | sort -u > "$TMP/valid"
count=$(wc -l < "$TMP/valid")
[ "$count" -gt 0 ] && [ "$count" -le 20000 ] || { echo "Некорректное количество IPv4-префиксов: $count; набор не изменён" >&2; exit 1; }
{
    echo 'flush set inet awg_pbr vpn_asn'
    printf 'add element inet awg_pbr vpn_asn { '
    awk 'BEGIN { s="" } { printf "%s%s", s, $0; s=", " } END { print " }" }' "$TMP/valid"
} > "$TMP/update.nft"
nft -c -f "$TMP/update.nft" >/dev/null
nft -f "$TMP/update.nft"
echo "Обновлён набор vpn_asn: $count IPv4-префиксов."
ASN_SCRIPT_EOF
chmod 755 /usr/local/sbin/update-awg-pbr-asns

cat > /etc/systemd/system/update-awg-pbr-asns.service <<'UNIT_EOF'
[Unit]
Description=Update AmneziaWG PBR ASN prefixes
After=network-online.target awg-pbr.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/update-awg-pbr-asns
UNIT_EOF
cat > /etc/systemd/system/update-awg-pbr-asns.timer <<'UNIT_EOF'
[Unit]
Description=Refresh AmneziaWG PBR ASN prefixes every 8 hours

[Timer]
OnBootSec=5min
OnUnitActiveSec=8h
Persistent=true

[Install]
WantedBy=timers.target
UNIT_EOF

if ! dnsmasq --test >/dev/null 2>&1; then
    rm -f /etc/dnsmasq.d/awg-pbr.conf /etc/dnsmasq.d/awg-pbr-domains.conf "$CONF"
    fail "dnsmasq не принял конфигурацию; AWG-конфигурация удалена, проверьте конфликт DNS-порта/адреса"
fi

systemctl daemon-reload
systemctl enable --now awg-upstream.service || fail "не удалось поднять AWG-туннель"
# The PBR route must be installed after the interface exists.
/usr/local/sbin/awg-pbr-apply || fail "не удалось установить маршрут PBR через AWG"
systemctl enable --now awg-pbr.service || fail "не удалось включить службу PBR"
systemctl enable dnsmasq || fail "не удалось включить dnsmasq"
systemctl restart dnsmasq || fail "не удалось перезапустить dnsmasq с новой конфигурацией"
systemctl enable --now update-awg-pbr-domains.timer || fail "не удалось включить таймер доменного списка"
systemctl enable --now update-awg-pbr-asns.timer || fail "не удалось включить таймер ASN"
if ! /usr/local/sbin/update-awg-pbr-asns; then
    echo 'Предупреждение: ASN-префиксы пока не обновлены; таймер повторит попытку.' >&2
fi

info "Готово. AWG-интерфейс: $IFACE; таблица PBR: awg_pbr."
printf 'DNS хоста для профилей VPN-клиентов: %s\n' "$DOCKER_GATEWAYS"
printf 'Проверки: awg show; ip rule; ip route show table awg_pbr; nft list set inet awg_pbr vpn_domains\n'
printf 'IPv4 обрабатывается этим PBR; IPv6 не маркируется. Это не kill switch.\n'
