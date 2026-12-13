#!/bin/sh
# Standalone OpenWrt installer: AmneziaWG + domain/ASN policy routing.
# Packages are downloaded from Slava-Shchipunov/awg-openwrt releases.

set -u

fail() {
    printf '\033[31;1mОшибка: %s\033[0m\n' "$1" >&2
    exit 1
}

info() { printf '\033[32;1m%s\033[0m\n' "$1"; }

[ "$(id -u)" -eq 0 ] || fail "запустите скрипт от root"
command -v ubus >/dev/null 2>&1 || fail "это не OpenWrt: команда ubus не найдена"
command -v uci >/dev/null 2>&1 || fail "команда uci не найдена"
command -v jsonfilter >/dev/null 2>&1 || fail "не найдена команда jsonfilter"

if command -v apk >/dev/null 2>&1; then
    PKG_MANAGER=apk
    PKG_EXT=apk
elif command -v opkg >/dev/null 2>&1; then
    PKG_MANAGER=opkg
    PKG_EXT=ipk
else
    fail "не найден пакетный менеджер apk или opkg"
fi

pkg_installed() {
    if [ "$PKG_MANAGER" = apk ]; then
        apk info -e "$1" >/dev/null 2>&1
    else
        opkg list-installed 2>/dev/null | grep -q "^$1 "
    fi
}

install_pkg() {
    if [ "$PKG_MANAGER" = apk ]; then
        apk add "$1"
    else
        opkg install "$1"
    fi
}

ensure_curl() {
    if ! pkg_installed curl; then
        install_pkg curl || fail "не удалось установить curl"
    fi
    command -v curl >/dev/null 2>&1 || fail "команда curl не найдена после установки"
}

update_repositories() {
    info "Обновление списков пакетов..."
    if [ "$PKG_MANAGER" = apk ]; then
        apk update || fail "apk update завершился с ошибкой; проверьте интернет и дату"
    else
        opkg update || fail "opkg update завершился с ошибкой; проверьте интернет и дату"
    fi
}

get_pkgarch() {
    arch=$(ubus call system board 2>/dev/null | jsonfilter -e '@.release.arch' 2>/dev/null)
    if [ -n "$arch" ]; then
        printf '%s\n' "$arch"
        return
    fi
    if [ "$PKG_MANAGER" = opkg ]; then
        opkg print-architecture | awk 'BEGIN {max=0} {if ($3 > max) {max=$3; arch=$2}} END {print arch}'
    elif [ -f /etc/openwrt_release ]; then
        sed -n "s/^DISTRIB_ARCH='\(.*\)'/\1/p" /etc/openwrt_release | head -n 1
    else
        apk --print-arch
    fi
}

download_url() {
    download_path=$1
    download_source=$2
    rm -f "$download_path"

    if command -v curl >/dev/null 2>&1 && \
       curl -fLsS --connect-timeout 5 --max-time 60 "$download_source" -o "$download_path" && \
       [ -s "$download_path" ]; then
        return 0
    fi
    rm -f "$download_path"

    if command -v wget >/dev/null 2>&1 && \
       wget -T 10 -q -O "$download_path" "$download_source" && \
       [ -s "$download_path" ]; then
        return 0
    fi
    rm -f "$download_path"
    return 1
}

download_package() {
    package_name=$1
    postfix=$2
    output_dir=$3
    base_url=$4

    candidate="${package_name}${postfix}.${PKG_EXT}"
    if download_url "$output_dir/$candidate" "${base_url}${candidate}"; then
        printf '%s\n' "$candidate"
        return 0
    fi

    if [ "$PKG_EXT" = apk ]; then fallback_ext=ipk; else fallback_ext=apk; fi
    candidate="${package_name}${postfix}.${fallback_ext}"
    if download_url "$output_dir/$candidate" "${base_url}${candidate}"; then
        printf '%s\n' "$candidate"
        return 0
    fi
    return 1
}

install_awg_package() {
    package_name=$1
    if ! package_file=$(download_package "$package_name" "$PKGPOSTFIX" "$AWG_DIR" "$RELEASE_URL"); then
        fail "не удалось скачать пакет $package_name для этой версии/архитектуры OpenWrt"
    fi
    info "Установка $package_name..."
    if [ "$PKG_MANAGER" = apk ]; then
        apk add --allow-untrusted "$AWG_DIR/$package_file" || fail "не удалось установить $package_name"
    else
        opkg install "$AWG_DIR/$package_file" || fail "не удалось установить $package_name"
    fi
}

install_awg_packages() {
    BOARD=$(ubus call system board 2>/dev/null) || fail "не удалось определить модель OpenWrt"
    VERSION=$(printf '%s\n' "$BOARD" | jsonfilter -e '@.release.version' 2>/dev/null)
    TARGET=$(printf '%s\n' "$BOARD" | jsonfilter -e '@.release.target' 2>/dev/null | cut -d '/' -f 1)
    SUBTARGET=$(printf '%s\n' "$BOARD" | jsonfilter -e '@.release.target' 2>/dev/null | cut -d '/' -f 2)
    PKGARCH=$(get_pkgarch)

    [ -n "$VERSION" ] && [ -n "$TARGET" ] && [ -n "$SUBTARGET" ] && [ -n "$PKGARCH" ] || \
        fail "не удалось определить версию OpenWrt, target, subtarget или архитектуру"

    if [ "$TARGET" = x86 ] && [ "$SUBTARGET" = 64 ]; then
        # The release assets use x86_64 as one target suffix, not x86_64_64.
        PKGPOSTFIX="_v${VERSION}_${PKGARCH}_x86_64"
    else
        PKGPOSTFIX="_v${VERSION}_${PKGARCH}_${TARGET}_${SUBTARGET}"
    fi
    RELEASE_URL="https://github.com/Slava-Shchipunov/awg-openwrt/releases/download/v${VERSION}/"
    MAJOR_VERSION=$(printf '%s\n' "$VERSION" | awk -F. '{print $1+0}')
    MINOR_VERSION=$(printf '%s\n' "$VERSION" | awk -F. '{print $2+0}')

    # Выбор совместимого UCI/LuCI протокола по версии OpenWrt.
    if [ "$MAJOR_VERSION" -gt 25 ] || \
       { [ "$MAJOR_VERSION" -eq 25 ] && [ "$MINOR_VERSION" -ge 5 ]; } || \
       { [ "$MAJOR_VERSION" -eq 24 ] && [ "$MINOR_VERSION" -ge 8 ]; }; then
        AWG_VERSION=3.1
        LUCI_PACKAGE=luci-proto-amneziawg
    elif [ "$MAJOR_VERSION" -gt 24 ] || \
         { [ "$MAJOR_VERSION" -eq 24 ] && [ "$MINOR_VERSION" -ge 3 ]; } || \
         { [ "$MAJOR_VERSION" -eq 23 ] && [ "$MINOR_VERSION" -ge 6 ]; }; then
        AWG_VERSION=2.0
        LUCI_PACKAGE=luci-proto-amneziawg
    else
        AWG_VERSION=1.0
        LUCI_PACKAGE=luci-app-amneziawg
    fi

    printf '\nOpenWrt %s, architecture %s; selected AWG protocol configuration: %s\n' "$VERSION" "$PKGARCH" "$AWG_VERSION"
    AWG_DIR=/tmp/amneziawg-install
    mkdir -p "$AWG_DIR" || fail "не удалось создать временный каталог"

    # Ставим release-пакеты поверх уже установленных, чтобы обновить их до сборки
    # для текущего релиза OpenWrt и избежать старых копий из feeds.
    install_awg_package kmod-amneziawg
    install_awg_package amneziawg-tools
    install_awg_package "$LUCI_PACKAGE"

    printf '\nУстановить русскую локализацию LuCI? [y/N]: '
    read -r INSTALL_RU || INSTALL_RU=n
    case "$INSTALL_RU" in
        y|Y)
            if [ "$AWG_VERSION" != 1.0 ]; then
                if package_file=$(download_package luci-i18n-amneziawg-ru "$PKGPOSTFIX" "$AWG_DIR" "$RELEASE_URL"); then
                    if [ "$PKG_MANAGER" = apk ]; then
                        apk add --allow-untrusted "$AWG_DIR/$package_file" || echo "Предупреждение: не удалось установить перевод"
                    else
                        opkg install "$AWG_DIR/$package_file" || echo "Предупреждение: не удалось установить перевод"
                    fi
                else
                    echo "Русский перевод для этой сборки не найден; продолжаю без него."
                fi
            else
                echo "Для выбранного поколения AWG пакет перевода не предусмотрен."
            fi
            ;;
        *) echo "Русская локализация пропущена." ;;
    esac
    rm -rf "$AWG_DIR"
}

configure_awg_interface() {
    info "Настройка интерфейса awg1"
    printf 'PrivateKey из [Interface]: '
    read -r AWG_PRIVATE_KEY || fail "не удалось прочитать private key"
    [ -n "$AWG_PRIVATE_KEY" ] || fail "PrivateKey не может быть пустым"

    while :; do
        printf 'Address из [Interface] (например 10.0.0.2/32): '
        read -r AWG_ADDRESS || fail "не удалось прочитать Address"
        if printf '%s\n' "$AWG_ADDRESS" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'; then break; fi
        echo "Некорректный IPv4-адрес/маска. Повторите ввод."
    done

    printf 'DNS из [Interface] (адреса через пробел/запятую, можно пусто): '
    read -r AWG_DNS || fail "не удалось прочитать DNS"
    printf 'PublicKey из [Peer]: '
    read -r AWG_PUBLIC_KEY || fail "не удалось прочитать PublicKey"
    [ -n "$AWG_PUBLIC_KEY" ] || fail "PublicKey не может быть пустым"
    printf 'PresharedKey из [Peer] (если отсутствует — пусто): '
    read -r AWG_PRESHARED_KEY || fail "не удалось прочитать PresharedKey"
    printf 'Endpoint host без порта: '
    read -r AWG_ENDPOINT || fail "не удалось прочитать endpoint"
    [ -n "$AWG_ENDPOINT" ] || fail "Endpoint host не может быть пустым"
    printf 'Endpoint port [51820]: '
    read -r AWG_ENDPOINT_PORT || fail "не удалось прочитать порт"
    AWG_ENDPOINT_PORT=${AWG_ENDPOINT_PORT:-51820}
    case "$AWG_ENDPOINT_PORT" in *[!0-9]*|'') fail "порт должен быть числом" ;; esac
    [ "$AWG_ENDPOINT_PORT" -ge 1 ] && [ "$AWG_ENDPOINT_PORT" -le 65535 ] || fail "порт должен быть в диапазоне 1–65535"
    printf 'PersistentKeepalive [25]: '
    read -r AWG_KEEPALIVE || fail "не удалось прочитать PersistentKeepalive"
    AWG_KEEPALIVE=${AWG_KEEPALIVE:-25}

    printf 'Jc: '; read -r AWG_JC || fail "ввод прерван"
    printf 'Jmin: '; read -r AWG_JMIN || fail "ввод прерван"
    printf 'Jmax: '; read -r AWG_JMAX || fail "ввод прерван"
    printf 'S1: '; read -r AWG_S1 || fail "ввод прерван"
    printf 'S2: '; read -r AWG_S2 || fail "ввод прерван"
    printf 'H1: '; read -r AWG_H1 || fail "ввод прерван"
    printf 'H2: '; read -r AWG_H2 || fail "ввод прерван"
    printf 'H3: '; read -r AWG_H3 || fail "ввод прерван"
    printf 'H4: '; read -r AWG_H4 || fail "ввод прерван"

    AWG_S3= AWG_S4= AWG_I1= AWG_I2= AWG_I3= AWG_I4= AWG_I5=
    AWG_HEADER_PROTECTION_KEY= AWG_CONTENT_PADDING_ADDITION= AWG_REKEY_AFTER_TIME=
    AWG_REKEY_TIMEOUT= AWG_REJECT_AFTER_TIME= AWG_KEEPALIVE_TIMEOUT=
    AWG_MAX_HANDSHAKE_ATTEMPTS= AWG_RANDOM_TRAILERS= AWG_DISABLE_COOKIES=
    if [ "$AWG_VERSION" != 1.0 ]; then
        printf 'S3 (необязательно): '; read -r AWG_S3 || fail "ввод прерван"
        printf 'S4 (необязательно): '; read -r AWG_S4 || fail "ввод прерван"
        printf 'I1 (необязательно): '; read -r AWG_I1 || fail "ввод прерван"
        printf 'I2 (необязательно): '; read -r AWG_I2 || fail "ввод прерван"
        printf 'I3 (необязательно): '; read -r AWG_I3 || fail "ввод прерван"
        printf 'I4 (необязательно): '; read -r AWG_I4 || fail "ввод прерван"
        printf 'I5 (необязательно): '; read -r AWG_I5 || fail "ввод прерван"
    fi
    if [ "$AWG_VERSION" = 3.1 ]; then
        printf 'HeaderProtectionKey (необязательно): '; read -r AWG_HEADER_PROTECTION_KEY || fail "ввод прерван"
        printf 'ContentPaddingAddition (необязательно): '; read -r AWG_CONTENT_PADDING_ADDITION || fail "ввод прерван"
        printf 'RekeyAfterTime (необязательно): '; read -r AWG_REKEY_AFTER_TIME || fail "ввод прерван"
        printf 'RekeyTimeout (необязательно): '; read -r AWG_REKEY_TIMEOUT || fail "ввод прерван"
        printf 'RejectAfterTime (необязательно): '; read -r AWG_REJECT_AFTER_TIME || fail "ввод прерван"
        printf 'KeepaliveTimeout (необязательно): '; read -r AWG_KEEPALIVE_TIMEOUT || fail "ввод прерван"
        printf 'MaxHandshakeAttempts (необязательно): '; read -r AWG_MAX_HANDSHAKE_ATTEMPTS || fail "ввод прерван"
        printf 'RandomTrailers (0/1, необязательно): '; read -r AWG_RANDOM_TRAILERS || fail "ввод прерван"
        printf 'DisableCookies (0/1, необязательно): '; read -r AWG_DISABLE_COOKIES || fail "ввод прерван"
    fi

    # У интерфейса нет автоматического default route: только домены с mark 0x1
    # пойдут через отдельную таблицу маршрутизации.
    uci set network.awg1=interface || fail "uci не создал интерфейс awg1"
    uci set network.awg1.proto=amneziawg || fail "не удалось задать протокол awg1"
    uci set "network.awg1.private_key=$AWG_PRIVATE_KEY" || fail "не удалось записать PrivateKey"
    uci set network.awg1.listen_port=51821 || fail "не удалось задать listen_port"
    uci set "network.awg1.addresses=$AWG_ADDRESS" || fail "не удалось задать Address"

    uci -q delete network.awg1.dns
    if [ -n "$AWG_DNS" ]; then
        AWG_DNS_LIST=$(printf '%s\n' "$AWG_DNS" | tr ',' ' ')
        # DNS принимается как список IP-адресов, поэтому разбиваем по пробелам.
        for dns_server in $AWG_DNS_LIST; do
            uci add_list "network.awg1.dns=$dns_server" || fail "не удалось задать DNS"
        done
    fi

    uci set "network.awg1.awg_jc=$AWG_JC"
    uci set "network.awg1.awg_jmin=$AWG_JMIN"
    uci set "network.awg1.awg_jmax=$AWG_JMAX"
    uci set "network.awg1.awg_s1=$AWG_S1"
    uci set "network.awg1.awg_s2=$AWG_S2"
    uci set "network.awg1.awg_h1=$AWG_H1"
    uci set "network.awg1.awg_h2=$AWG_H2"
    uci set "network.awg1.awg_h3=$AWG_H3"
    uci set "network.awg1.awg_h4=$AWG_H4"

    if [ "$AWG_VERSION" != 1.0 ]; then
        [ -z "$AWG_S3" ] || uci set "network.awg1.awg_s3=$AWG_S3"
        [ -z "$AWG_S4" ] || uci set "network.awg1.awg_s4=$AWG_S4"
        [ -z "$AWG_I1" ] || uci set "network.awg1.awg_i1=$AWG_I1"
        [ -z "$AWG_I2" ] || uci set "network.awg1.awg_i2=$AWG_I2"
        [ -z "$AWG_I3" ] || uci set "network.awg1.awg_i3=$AWG_I3"
        [ -z "$AWG_I4" ] || uci set "network.awg1.awg_i4=$AWG_I4"
        [ -z "$AWG_I5" ] || uci set "network.awg1.awg_i5=$AWG_I5"
    fi
    if [ "$AWG_VERSION" = 3.1 ]; then
        [ -z "$AWG_HEADER_PROTECTION_KEY" ] || uci set "network.awg1.awg_header_protection_key=$AWG_HEADER_PROTECTION_KEY"
        [ -z "$AWG_CONTENT_PADDING_ADDITION" ] || uci set "network.awg1.awg_content_padding_addition=$AWG_CONTENT_PADDING_ADDITION"
        [ -z "$AWG_REKEY_AFTER_TIME" ] || uci set "network.awg1.awg_rekey_after_time=$AWG_REKEY_AFTER_TIME"
        [ -z "$AWG_REKEY_TIMEOUT" ] || uci set "network.awg1.awg_rekey_timeout=$AWG_REKEY_TIMEOUT"
        [ -z "$AWG_REJECT_AFTER_TIME" ] || uci set "network.awg1.awg_reject_after_time=$AWG_REJECT_AFTER_TIME"
        [ -z "$AWG_KEEPALIVE_TIMEOUT" ] || uci set "network.awg1.awg_keepalive_timeout=$AWG_KEEPALIVE_TIMEOUT"
        [ -z "$AWG_MAX_HANDSHAKE_ATTEMPTS" ] || uci set "network.awg1.awg_max_handshake_attempts=$AWG_MAX_HANDSHAKE_ATTEMPTS"
        [ -z "$AWG_RANDOM_TRAILERS" ] || uci set "network.awg1.awg_random_trailers=$AWG_RANDOM_TRAILERS"
        [ -z "$AWG_DISABLE_COOKIES" ] || uci set "network.awg1.awg_disable_cookies=$AWG_DISABLE_COOKIES"
    fi

    if ! uci show network | grep -Fq amneziawg_awg1; then
        uci add network amneziawg_awg1 >/dev/null || fail "не удалось создать peer AWG"
    fi
    uci set 'network.@amneziawg_awg1[0]=amneziawg_awg1'
    uci set 'network.@amneziawg_awg1[0].name=awg1_client'
    uci set "network.@amneziawg_awg1[0].public_key=$AWG_PUBLIC_KEY"
    uci set "network.@amneziawg_awg1[0].preshared_key=$AWG_PRESHARED_KEY"
    uci set 'network.@amneziawg_awg1[0].route_allowed_ips=0'
    uci set "network.@amneziawg_awg1[0].persistent_keepalive=$AWG_KEEPALIVE"
    uci set "network.@amneziawg_awg1[0].endpoint_host=$AWG_ENDPOINT"
    uci set 'network.@amneziawg_awg1[0].allowed_ips=0.0.0.0/0'
    uci add_list 'network.@amneziawg_awg1[0].allowed_ips=::/0'
    uci set "network.@amneziawg_awg1[0].endpoint_port=$AWG_ENDPOINT_PORT"
    uci commit network || fail "не удалось сохранить настройки AWG"

    if ! uci show firewall | grep -q "@zone.*name='awg1'"; then
        uci add firewall zone >/dev/null || fail "не удалось создать firewall-зону"
        uci set firewall.@zone[-1].name=awg1
        uci set firewall.@zone[-1].network=awg1
        uci set firewall.@zone[-1].forward=REJECT
        uci set firewall.@zone[-1].output=ACCEPT
        uci set firewall.@zone[-1].input=REJECT
        uci set firewall.@zone[-1].masq=1
        uci set firewall.@zone[-1].mtu_fix=1
        uci set firewall.@zone[-1].family=ipv4
        uci commit firewall || fail "не удалось сохранить firewall-зону"
    fi
    if ! uci show firewall | grep -q "@forwarding.*name='awg1-lan'"; then
        uci add firewall forwarding >/dev/null || fail "не удалось создать forwarding"
        uci set firewall.@forwarding[-1].name=awg1-lan
        uci set firewall.@forwarding[-1].dest=awg1
        uci set firewall.@forwarding[-1].src=lan
        uci set firewall.@forwarding[-1].family=ipv4
        uci commit firewall || fail "не удалось сохранить forwarding"
    fi
}

ensure_manual_domain_support() {
    section_dump=$(uci -q show dhcp.vpn_pbr_custom_domains 2>/dev/null || true)
    if [ -z "$section_dump" ]; then
        uci set dhcp.vpn_pbr_custom_domains=ipset || fail "не удалось создать секцию пользовательских доменов"
        section_dump=$(uci -q show dhcp.vpn_pbr_custom_domains 2>/dev/null || true)
    elif ! printf '%s\n' "$section_dump" | grep -q '=ipset$'; then
        fail "dhcp.vpn_pbr_custom_domains уже существует, но не является секцией ipset"
    fi
    if ! printf '%s\n' "$section_dump" | grep -Fqx "dhcp.vpn_pbr_custom_domains.name='vpn_domains'"; then
        uci add_list dhcp.vpn_pbr_custom_domains.name='vpn_domains' || fail "не удалось связать пользовательские домены с vpn_domains"
    fi
    uci commit dhcp || fail "не удалось сохранить настройки пользовательских доменов"
}

add_manual_domain() {
    domain=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    domain=${domain%.}
    [ -n "$domain" ] && [ "${#domain}" -le 253 ] || fail "укажите корректное доменное имя"
    printf '%s\n' "$domain" | awk '
        BEGIN { FS = "." }
        {
            if (NF < 2) exit 1
            for (i = 1; i <= NF; i++) {
                label = $i
                if (length(label) < 1 || length(label) > 63) exit 1
                if (length(label) == 1) {
                    if (label !~ /^[a-z0-9]$/) exit 1
                } else if (label !~ /^[a-z0-9][a-z0-9-]*[a-z0-9]$/) exit 1
            }
        }
    ' || fail "некорректное доменное имя: $domain"

    ensure_manual_domain_support
    if ! uci -q show dhcp.vpn_pbr_custom_domains | grep -Fqx "dhcp.vpn_pbr_custom_domains.domain='$domain'"; then
        uci add_list "dhcp.vpn_pbr_custom_domains.domain=$domain" || fail "не удалось добавить домен"
        uci commit dhcp || fail "не удалось сохранить домен"
    fi
    /etc/init.d/dnsmasq restart || fail "не удалось перезапустить dnsmasq"
    printf 'Добавлен домен %s и его поддомены в vpn_domains.\n' "$domain"
}

check_domain_pbr_ready() {
    [ "$(uci -q get network.pbr_vpn_domains.lookup 2>/dev/null || true)" = vpn ] || \
        fail "сначала настройте доменную PBR-маршрутизацию основным установщиком"
    [ "$(uci -q get firewall.pbr_vpn_domains_set.name 2>/dev/null || true)" = vpn_domains ] || \
        fail "firewall-набор vpn_domains не настроен"
}

configure_domain_pbr() {
    info "Настройка маршрутизации доменов"
    ensure_curl
    if ! pkg_installed dnsmasq-full; then
        if [ "$PKG_MANAGER" = apk ]; then
            install_pkg dnsmasq-full || fail "не удалось установить dnsmasq-full"
        else
            cd /tmp || fail "не удалось перейти в /tmp"
            opkg download dnsmasq-full || fail "не удалось скачать dnsmasq-full"
            opkg remove dnsmasq || fail "не удалось удалить dnsmasq"
            opkg install dnsmasq-full --cache /tmp/ || fail "не удалось установить dnsmasq-full"
            if [ -f /etc/config/dhcp-opkg ]; then
                [ ! -f /etc/config/dhcp ] || cp /etc/config/dhcp /etc/config/dhcp-old
                mv /etc/config/dhcp-opkg /etc/config/dhcp || fail "не удалось восстановить конфигурацию DHCP"
            fi
        fi
    fi

    mkdir -p /etc/iproute2 /etc/hotplug.d/iface /etc/hotplug.d/net /tmp/dnsmasq.d || fail "не удалось создать системные каталоги"
    grep -qE '^[[:space:]]*99[[:space:]]+vpn([[:space:]]|$)' /etc/iproute2/rt_tables 2>/dev/null || echo '99 vpn' >> /etc/iproute2/rt_tables
    cat > /etc/hotplug.d/iface/30-vpnroute <<'EOF'
#!/bin/sh
ip route replace table vpn default dev awg1
EOF
    cat > /etc/hotplug.d/net/30-vpnroute <<'EOF'
#!/bin/sh
ip route replace table vpn default dev awg1
EOF
    chmod +x /etc/hotplug.d/iface/30-vpnroute /etc/hotplug.d/net/30-vpnroute

    uci set network.pbr_vpn_domains=rule
    uci set network.pbr_vpn_domains.name=pbr_vpn_domains
    uci set network.pbr_vpn_domains.mark=0x1
    uci set network.pbr_vpn_domains.priority=100
    uci set network.pbr_vpn_domains.lookup=vpn
    uci commit network || fail "не удалось сохранить PBR rule"

    uci set firewall.pbr_vpn_domains_set=ipset
    uci set firewall.pbr_vpn_domains_set.name=vpn_domains
    uci set firewall.pbr_vpn_domains_set.match=dst_net
    uci set firewall.pbr_vpn_domains_rule=rule
    uci set firewall.pbr_vpn_domains_rule.name=mark_domains
    uci set firewall.pbr_vpn_domains_rule.src=lan
    uci set firewall.pbr_vpn_domains_rule.dest='*'
    uci set firewall.pbr_vpn_domains_rule.proto=all
    uci set firewall.pbr_vpn_domains_rule.ipset=vpn_domains
    uci set firewall.pbr_vpn_domains_rule.set_mark=0x1
    uci set firewall.pbr_vpn_domains_rule.target=MARK
    uci set firewall.pbr_vpn_domains_rule.family=ipv4
    uci commit firewall || fail "не удалось сохранить правила маркировки"

    mkdir -p /tmp/dnsmasq.d || fail "не удалось создать /tmp/dnsmasq.d"
    uci set 'dhcp.@dnsmasq[0].confdir=/tmp/dnsmasq.d' || fail "не удалось настроить dnsmasq confdir"
    uci commit dhcp || fail "не удалось сохранить настройки dnsmasq"
    ensure_manual_domain_support

    printf '\nВыберите список доменов:\n'
    printf '1) Россия: вы находитесь в России\n2) Россия: вы находитесь за пределами России\n3) Украина\n'
    while :; do
        printf 'Номер [1-3]: '
        read -r COUNTRY_CHOICE || fail "ввод прерван"
        case "$COUNTRY_CHOICE" in
            1) DOMAIN_URL=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Russia/inside-dnsmasq-nfset.lst; break ;;
            2) DOMAIN_URL=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Russia/outside-dnsmasq-nfset.lst; break ;;
            3) DOMAIN_URL=https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Ukraine/inside-dnsmasq-nfset.lst; break ;;
            *) echo 'Введите 1, 2 или 3.' ;;
        esac
    done

    cat > /etc/init.d/getdomains <<EOF
#!/bin/sh /etc/rc.common
START=99
DOMAIN_URL='$DOMAIN_URL'

start() {
    mkdir -p /tmp/dnsmasq.d || return 1
    attempt=1
    while [ "\$attempt" -le 5 ]; do
        if curl -fLsS --connect-timeout 5 --max-time 20 "\$DOMAIN_URL" -o /tmp/dnsmasq.d/domains.lst && [ -s /tmp/dnsmasq.d/domains.lst ]; then
            break
        fi
        rm -f /tmp/dnsmasq.d/domains.lst
        if [ "\$attempt" -eq 5 ]; then
            echo "Не удалось загрузить список доменов: \$DOMAIN_URL"
            return 1
        fi
        echo 'Сеть ещё не готова; повторная загрузка списка через 5 секунд...'
        sleep 5
        attempt=\$((attempt + 1))
    done
    if dnsmasq --conf-file=/tmp/dnsmasq.d/domains.lst --test 2>&1 | grep -q 'syntax check OK'; then
        /etc/init.d/dnsmasq restart
    else
        echo 'Список доменов не прошёл проверку dnsmasq'
        return 1
    fi
}
EOF
    chmod +x /etc/init.d/getdomains || fail "не удалось установить права getdomains"
    /etc/init.d/getdomains enable || fail "не удалось включить getdomains при загрузке"
    if ! crontab -l 2>/dev/null | grep -qF '/etc/init.d/getdomains start'; then
        (crontab -l 2>/dev/null; echo '0 */8 * * * /etc/init.d/getdomains start') | crontab - || fail "не удалось настроить cron"
    fi
}

configure_asn_pbr() {
    info "Настройка маршрутизации префиксов ASN через VPN"
    mkdir -p /etc/vpn-pbr || fail "не удалось создать /etc/vpn-pbr"
    if [ ! -f /etc/vpn-pbr/asns.conf ]; then
        cat > /etc/vpn-pbr/asns.conf <<'EOF'
# Один номер ASN на строку. Префиксы обновляются из RIPEstat.
# Telegram
62041
59930
# Meta (включая WhatsApp и другие сервисы Meta)
32934
# Apple (включая iMessage, FaceTime и другие сервисы Apple)
714
6185
EOF
        chmod 600 /etc/vpn-pbr/asns.conf || fail "не удалось защитить список ASN"
    fi

    uci set firewall.vpn_asn_set=ipset
    uci set firewall.vpn_asn_set.name=vpn_asn
    uci set firewall.vpn_asn_set.match=dst_net
    uci set firewall.vpn_asn_set.family=ipv4
    uci set firewall.vpn_asn_rule=rule
    uci set firewall.vpn_asn_rule.name=mark_asn_destinations
    uci set firewall.vpn_asn_rule.src=lan
    uci set firewall.vpn_asn_rule.dest='*'
    uci set firewall.vpn_asn_rule.proto=all
    uci set firewall.vpn_asn_rule.ipset=vpn_asn
    uci set firewall.vpn_asn_rule.set_mark=0x1
    uci set firewall.vpn_asn_rule.target=MARK
    uci set firewall.vpn_asn_rule.family=ipv4
    uci commit firewall || fail "не удалось сохранить правило маркировки ASN"

    cat > /usr/sbin/update-vpn-asns <<'ASN_EOF'
#!/bin/sh
set -eu

ASN_CONFIG=${ASN_CONFIG:-/etc/vpn-pbr/asns.conf}
LOCK_DIR=/tmp/update-vpn-asns.lock
MAX_PREFIXES=20000
DRY_RUN=0
case "${1:-}" in
    '') ;;
    --dry-run) DRY_RUN=1 ;;
    *) echo 'Использование: update-vpn-asns [--dry-run]' >&2; exit 2 ;;
esac

for tool in curl jsonfilter awk sort nft; do
    command -v "$tool" >/dev/null 2>&1 || { echo "Не найдена команда: $tool" >&2; exit 1; }
done
[ "$(id -u)" -eq 0 ] || { echo 'Запустите update-vpn-asns от root' >&2; exit 1; }
[ -r "$ASN_CONFIG" ] || { echo "Не читается список ASN: $ASN_CONFIG" >&2; exit 1; }

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    echo 'Обновление ASN уже выполняется; пропускаю запуск.'
    exit 0
fi
TMP_DIR="/tmp/update-vpn-asns.$$"
mkdir "$TMP_DIR" || { rmdir "$LOCK_DIR"; exit 1; }
cleanup() {
    rm -rf "$TMP_DIR"
    rmdir "$LOCK_DIR" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    {
        value = $1
        sub(/^AS/, "", value)
        if (value !~ /^[0-9]+$/) {
            print "Некорректный ASN в конфигурации: " $1 > "/dev/stderr"
            exit 1
        }
        value += 0
        if (value < 1 || value > 4294967295) {
            print "Некорректный ASN в конфигурации: " $1 > "/dev/stderr"
            exit 1
        }
        print value
    }
' "$ASN_CONFIG" > "$TMP_DIR/asns.unsorted" || exit 1
sort -u "$TMP_DIR/asns.unsorted" > "$TMP_DIR/asns"
[ -s "$TMP_DIR/asns" ] || { echo 'Список ASN пуст' >&2; exit 1; }

: > "$TMP_DIR/prefixes"
while IFS= read -r asn; do
    json_file="$TMP_DIR/AS${asn}.json"
    raw_file="$TMP_DIR/AS${asn}.prefixes"
    valid_file="$TMP_DIR/AS${asn}.ipv4"
    url="https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS${asn}"
    echo "Загружаю анонсированные префиксы AS${asn}..."
    if ! curl -fLsS --connect-timeout 5 --max-time 25 --retry 2 --retry-delay 2 "$url" -o "$json_file"; then
        echo "Ошибка получения данных для AS${asn}; прежний набор не изменён." >&2
        exit 1
    fi
    if ! jsonfilter -i "$json_file" -e '@.data.prefixes[*].prefix' > "$raw_file" || [ ! -s "$raw_file" ]; then
        echo "RIPEstat не вернул префиксы для AS${asn}; прежний набор не изменён." >&2
        exit 1
    fi
    awk -F'[./]' '
        function ipnum(a, b, c, d) { return (((a * 256 + b) * 256 + c) * 256 + d) }
        function ipstr(s, p, n) { n = split(s, p, "."); if (n != 4) return -1; return ipnum(p[1], p[2], p[3], p[4]) }
        function add_reserved(cidr, p, fields, n, bits, first) {
            n = split(cidr, fields, "/")
            bits = fields[2] + 0
            first = ipstr(fields[1])
            reserved_start[++reserved_count] = first
            reserved_end[reserved_count] = first + cidr_block_size[bits] - 1
        }
        function overlaps_reserved(first, last, i) {
            for (i = 1; i <= reserved_count; i++)
                if (first <= reserved_end[i] && last >= reserved_start[i]) return 1
            return 0
        }
        BEGIN {
            cidr_block_size[32] = 1
            for (bits = 31; bits >= 8; bits--) cidr_block_size[bits] = cidr_block_size[bits + 1] * 2
            add_reserved("0.0.0.0/8")
            add_reserved("10.0.0.0/8")
            add_reserved("100.64.0.0/10")
            add_reserved("127.0.0.0/8")
            add_reserved("169.254.0.0/16")
            add_reserved("172.16.0.0/12")
            add_reserved("192.0.0.0/24")
            add_reserved("192.0.2.0/24")
            add_reserved("192.88.99.0/24")
            add_reserved("192.168.0.0/16")
            add_reserved("198.18.0.0/15")
            add_reserved("198.51.100.0/24")
            add_reserved("203.0.113.0/24")
            add_reserved("224.0.0.0/4")
            add_reserved("240.0.0.0/4")
        }
        {
            if (index($0, ":") || NF != 5) next
            valid = 1
            for (i = 1; i <= 4; i++)
                if ($i !~ /^[0-9]+$/ || $i > 255) valid = 0
            if ($5 !~ /^[0-9]+$/ || $5 < 8 || $5 > 32) valid = 0
            if (!valid) next
            block_size = cidr_block_size[$5]
            first = int(ipnum($1, $2, $3, $4) / block_size) * block_size
            last = first + block_size - 1
            if (overlaps_reserved(first, last)) next
            print $0
        }
    ' "$raw_file" > "$valid_file" || exit 1
    if [ ! -s "$valid_file" ]; then
        echo "Для AS${asn} не осталось допустимых IPv4-префиксов; прежний набор не изменён." >&2
        exit 1
    fi
    cat "$valid_file" >> "$TMP_DIR/prefixes"
done < "$TMP_DIR/asns"

sort -u "$TMP_DIR/prefixes" > "$TMP_DIR/prefixes.sorted"
prefix_count=$(awk 'END {print NR+0}' "$TMP_DIR/prefixes.sorted")
[ "$prefix_count" -gt 0 ] || { echo 'Не получено ни одного IPv4-префикса; набор не изменён.' >&2; exit 1; }
[ "$prefix_count" -le "$MAX_PREFIXES" ] || { echo "Слишком много префиксов ($prefix_count); набор не изменён." >&2; exit 1; }
asn_count=$(awk 'END {print NR+0}' "$TMP_DIR/asns")

if [ "$DRY_RUN" -eq 1 ]; then
    echo "Проверка завершена: $prefix_count IPv4-префиксов из $asn_count ASN; nft-набор не менялся."
    exit 0
fi

nft list set inet fw4 vpn_asn >/dev/null 2>&1 || { echo 'Набор inet fw4 vpn_asn не найден; сначала примените конфигурацию firewall.' >&2; exit 1; }
{
    echo 'flush set inet fw4 vpn_asn'
    printf 'add element inet fw4 vpn_asn { '
    awk 'BEGIN { separator = "" } { printf "%s%s", separator, $0; separator = ", " } END { print " }" }' "$TMP_DIR/prefixes.sorted"
} > "$TMP_DIR/update.nft"
nft -c -f "$TMP_DIR/update.nft" >/dev/null
nft -f "$TMP_DIR/update.nft"
echo "Обновлён набор vpn_asn: $prefix_count IPv4-префиксов из $asn_count ASN."
ASN_EOF
    chmod 755 /usr/sbin/update-vpn-asns || fail "не удалось установить права updater"

    cat > /etc/init.d/update-vpn-asns <<'EOF'
#!/bin/sh /etc/rc.common
START=99

start() {
    /usr/sbin/update-vpn-asns
}
EOF
    chmod 755 /etc/init.d/update-vpn-asns || fail "не удалось установить права службы ASN"
    /etc/init.d/update-vpn-asns enable || fail "не удалось включить службу ASN при загрузке"
    if ! crontab -l 2>/dev/null | grep -qF '/etc/init.d/update-vpn-asns start'; then
        (crontab -l 2>/dev/null; echo '15 */8 * * * /etc/init.d/update-vpn-asns start') | crontab - || fail "не удалось настроить cron обновления ASN"
    fi
}

if [ "${1:-}" = "--domain-support-only" ]; then
    [ "$#" -eq 1 ] || fail "режим --domain-support-only не принимает другие параметры"
    check_domain_pbr_ready
    ensure_manual_domain_support
    /etc/init.d/dnsmasq restart || fail "не удалось перезапустить dnsmasq"
    printf '\n\033[32;1mПоддержка постоянных пользовательских доменов настроена.\033[0m\n'
    exit 0
fi

if [ "${1:-}" = "--add-domain" ]; then
    [ "$#" -eq 2 ] || fail "использование: $0 --add-domain example.com"
    check_domain_pbr_ready
    add_manual_domain "$2"
    exit 0
fi

if [ "${1:-}" = "--asn-only" ]; then
    [ "$#" -eq 1 ] || fail "режим --asn-only не принимает другие параметры"
    [ "$(uci -q get network.pbr_vpn_domains.lookup 2>/dev/null || true)" = vpn ] || \
        fail "сначала настройте PBR-таблицу vpn; AWG-конфигурация не изменялась"
    configure_asn_pbr
    /etc/init.d/firewall restart || fail "не удалось перезапустить firewall"
    if ! /etc/init.d/update-vpn-asns start; then
        echo "Предупреждение: ASN-префиксы пока не обновлены; cron повторит попытку позже."
    fi
    printf '\n\033[32;1mМаршрутизация пяти ASN настроена; интерфейс AWG не перенастраивался.\033[0m\n'
    exit 0
fi

update_repositories
ensure_curl
install_awg_packages
configure_awg_interface
configure_domain_pbr
configure_asn_pbr

info "Перезапуск dnsmasq, firewall и сети..."
/etc/init.d/dnsmasq restart || fail "не удалось перезапустить dnsmasq"
/etc/init.d/firewall restart || fail "не удалось перезапустить firewall"
/etc/init.d/network restart || fail "не удалось перезапустить сеть"
/etc/init.d/getdomains start || fail "не удалось загрузить/применить список доменов"
if ! /etc/init.d/update-vpn-asns start; then
    echo "Предупреждение: ASN-префиксы пока не обновлены; служба повторит попытку позже."
fi

printf '\n\033[32;1mГотово: доменные списки и выбранные ASN маршрутизируются через AmneziaWG (awg1).\033[0m\n'
printf '\033[33;1mНастроен IPv4 PBR. IPv6-трафик этим правилом не маркируется.\033[0m\n'
