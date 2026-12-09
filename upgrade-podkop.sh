#!/bin/sh
# SPDX-License-Identifier: MIT
# Pinned pair: changing either version requires testing the migration and generated JSON.
set -e
umask 077

PODKOP_VERSION=0.7.24
ENGINE_VERSION=1.14.6-r30
ENGINE_EXPECTED=1.14.6-pdk-r30
JQ_REQUIRED_VERSION=1.7.1
PODKOP_API=https://api.github.com/repos/itdoginfo/podkop
ENGINE_API=https://api.github.com/repos/podkop-net/podkop-engine
COMMUNITY_LISTS='russia_inside russia_outside ukraine_inside geoblock block porn news anime youtube hdrezka tiktok google_ai google_play hodca discord meta twitter cloudflare cloudfront digitalocean hetzner ovh telegram roblox'
tmpdir=
backup=
locked=0
changed=0

say() { printf '%s\n' "$*"; }
die() { say "Ошибка: $*" >&2; exit 1; }

# Only writes to an isolated UCI directory, never to the router's active config.
stage_uci() { uci -c "$tmpdir/config" -t "$tmpdir/delta" "$@"; }
put() { stage_uci set "podkop.$1.$2=$3"; }
add_item() { stage_uci add_list "podkop.$2.$3=$1"; }
copy_option() {
    local src="$1" key="$2" dst="$3" dest="${4:-$2}" value length
    config_get length "$src" "${key}_LENGTH"
    if [ -n "$length" ]; then
        config_list_foreach "$src" "$key" add_item "$dst" "$dest"
    else
        config_get value "$src" "$key"
        [ -z "$value" ] || put "$dst" "$dest" "$value"
    fi
}
copy_enabled() {
    local src="$1" flag="$2" key="$3" dest="${4:-$3}" enabled
    config_get_bool enabled "$src" "$flag" 0
    [ "$enabled" != 1 ] || copy_option "$src" "$key" "$src" "$dest"
}

community_item() {
    local value="$1"
    case "$value" in
        ru_inside) value=russia_inside ;;
        ru_outside) value=russia_outside ;;
        ua) value=ukraine_inside ;;
    esac
    case " $COMMUNITY_LISTS " in
        *" $value "*) add_item "$value" "$2" community_lists ;;
        *) die "Неизвестный community list в секции $2. Требуется ручной перенос." ;;
    esac
}

migrate_section() {
    local section="$1" type mode key enabled value listtype kind
    config_get type "$section" TYPE
    # Older 'second' used prefixed keys and cannot be translated by guessing.
    case "$type" in main|section) ;; *) die "Неизвестный старый тип секции $type ($section)." ;; esac
    config_get mode "$section" mode
    case "$mode" in proxy|vpn|block) ;; *) die "Неизвестный mode в секции $section." ;; esac
    stage_uci set "podkop.$section=section"
    put "$section" connection_type "$mode"
    for key in proxy_config_type outbound_json interface urltest_proxy_links \
        domain_resolver_enabled domain_resolver_dns_type domain_resolver_dns_server; do
        copy_option "$section" "$key" "$section"
    done
    copy_option "$section" proxy_string "$section"
    config_get kind "$section" proxy_config_type url
    if [ "$mode" = proxy ] && [ "$kind" = url ]; then
        config_get value "$section" proxy_string
        # Match the old backend's first non-comment line; keep the original in the backup.
        value=$(printf '%s\n' "$value" | grep -v '^[[:space:]]*//' | head -n1)
        put "$section" proxy_string "$value"
    fi
    copy_option "$section" ss_uot "$section" enable_udp_over_tcp
    # The supported old schemas enable the browser proxy on main:2080 only.
    if [ "$section" = main ]; then
        config_get_bool enabled main socks5 0
        if [ "$enabled" = 1 ]; then
            put main mixed_proxy_enabled 1
            put main mixed_proxy_port 2080
            put settings service_listen_address 0.0.0.0
        fi
    fi
    config_get_bool enabled "$section" community_lists_enabled 0
    config_get_bool enabled "$section" domain_list_enabled "$enabled"
    if [ "$enabled" = 1 ]; then
        config_get value "$section" community_lists
        if [ -n "$value" ]; then
            config_list_foreach "$section" community_lists community_item "$section"
        else
            config_list_foreach "$section" domain_list community_item "$section"
        fi
    fi
    for key in domains subnets; do
        if [ "$key" = domains ]; then
            config_get listtype "$section" user_domain_list_type
            config_get listtype "$section" custom_domains_list_type "${listtype:-disabled}"
        else
            config_get listtype "$section" user_subnet_list_type
            config_get listtype "$section" custom_subnets_list_enabled "${listtype:-disabled}"
        fi
        case "$listtype" in
            disable|disabled|0|'') listtype=disabled ;;
            dynamic|text) ;;
            *) die "Неизвестный тип списка $key в секции $section." ;;
        esac
        if [ "$key" = domains ]; then
            put "$section" user_domain_list_type "$listtype"
        else
            put "$section" user_subnet_list_type "$listtype"
        fi
        # Keep both editing representations; the *_list_type still selects the active one.
        copy_option "$section" "user_$key" "$section"
        copy_option "$section" "user_${key}_text" "$section"
        copy_option "$section" "custom_$key" "$section" "user_$key"
        copy_option "$section" "custom_${key}_text" "$section" "user_${key}_text"
    done
    for key in domain subnet; do
        copy_enabled "$section" "local_${key}_lists_enabled" "local_${key}_lists"
        copy_enabled "$section" "remote_${key}_lists_enabled" "remote_${key}_lists"
    done
    copy_enabled "$section" custom_local_domains_list_enabled custom_local_domains local_domain_lists
    copy_enabled "$section" custom_download_domains_list_enabled custom_download_domains remote_domain_lists
    copy_enabled "$section" custom_download_subnets_list_enabled custom_download_subnets remote_subnet_lists
    copy_enabled "$section" all_traffic_from_ip_enabled all_traffic_ip fully_routed_ips
}

check_legacy_key() {
    local section="$1" key="$2" value alias other
    config_get value "$section" "$key"
    alias=
    case "$key" in
        domain_list_enabled) alias=community_lists_enabled ;;
        domain_list) alias=community_lists ;;
        custom_domains_list_type) alias=user_domain_list_type ;;
        custom_domains) alias=user_domains ;;
        custom_domains_text) alias=user_domains_text ;;
        custom_subnets_list_enabled) alias=user_subnet_list_type ;;
        custom_subnets) alias=user_subnets ;;
        custom_subnets_text) alias=user_subnets_text ;;
        custom_local_domains_list_enabled) alias=local_domain_lists_enabled ;;
        custom_local_domains) alias=local_domain_lists ;;
        custom_download_domains_list_enabled) alias=remote_domain_lists_enabled ;;
        custom_download_domains) alias=remote_domain_lists ;;
        custom_download_subnets_list_enabled) alias=remote_subnet_lists_enabled ;;
        custom_download_subnets) alias=remote_subnet_lists ;;
        cache_file) alias=cache_path ;;
    esac
    if [ -n "$alias" ]; then
        config_get other "$section" "$alias"
        if uci -q get "podkop.$section.$alias" >/dev/null 2>&1; then
            [ "$value" = "$other" ] || die "Противоречащие параметры $section.$key и $alias. Требуется ручной разбор."
        fi
    fi
    case "$key" in
        mode|proxy_config_type|proxy_string|outbound_json|interface|urltest_proxy_links|ss_uot|\
        community_lists_enabled|community_lists|domain_list_enabled|domain_list|\
        user_domain_list_type|user_domains|user_domains_text|user_subnet_list_type|user_subnets|user_subnets_text|\
        local_domain_lists_enabled|local_domain_lists|remote_domain_lists_enabled|remote_domain_lists|\
        local_subnet_lists_enabled|local_subnet_lists|remote_subnet_lists_enabled|remote_subnet_lists|\
        custom_domains_list_type|custom_domains|custom_domains_text|custom_subnets_list_enabled|custom_subnets|custom_subnets_text|\
        custom_local_domains_list_enabled|custom_local_domains|custom_download_domains_list_enabled|custom_download_domains|\
        custom_download_subnets_list_enabled|custom_download_subnets|\
        all_traffic_from_ip_enabled|all_traffic_ip|exclude_from_ip_enabled|exclude_traffic_ip|\
        yacd|socks5|exclude_ntp|quic_disable|dont_touch_dhcp|update_interval|dns_type|dns_server|bootstrap_dns_server|\
        dns_rewrite_ttl|config_path|cache_path|cache_file|iface|mon_restart_ifaces|restart_ifaces|procd_reload_delay|\
        detour|shutdown_correctly|domain_resolver_enabled|domain_resolver_dns_type|domain_resolver_dns_server) ;;
        split_dns_enabled|split_dns_type|split_dns_server)
            # shortcut: unused since 0.5.7; earlier active split DNS needs a manual design.
            if [ "$legacy_split_dns" = 1 ]; then
                config_get_bool value main split_dns_enabled 0
                [ "$value" != 1 ] || die 'Активный split DNS до 0.5.7 требует ручного переноса; конфиг не изменён.'
            fi ;;
        subnets_list_enabled|delist_domains_enabled)
            case "$value" in ''|0|disabled|disable) ;; *) die "Старый параметр $key требует ручного переноса." ;; esac ;;
        subnets|delist_domains)
            [ -z "$value" ] || die "Старый список $key требует ручного переноса." ;;
        *) die "Неизвестный старый параметр $section.$key; обновление отменено до изменений." ;;
    esac
}

validate_section() {
    local section="$1" mode kind value item
    config_get mode "$section" connection_type
    case "$mode" in
        proxy)
            config_get kind "$section" proxy_config_type url
            case "$kind" in
                url) item=proxy_string ;;
                outbound) item=outbound_json ;;
                selector) item=selector_proxy_links ;;
                urltest) item=urltest_proxy_links ;;
                *) die "Неизвестный proxy_config_type в секции $section." ;;
            esac
            config_get value "$section" "$item"
            [ -n "$value" ] || die "Пустой $item в секции $section."
            ;;
        vpn) config_get value "$section" interface; [ -n "$value" ] || die "Пустой VPN-интерфейс в $section." ;;
        block) ;;
        *) die "Неизвестный connection_type в $section." ;;
    esac
    config_get value "$section" community_lists
    for item in $value; do
        case " $COMMUNITY_LISTS " in *" $item "*) ;; *) die "Неизвестный community list в $section." ;; esac
    done
}

prepare_config() (
    # lib/functions.sh decodes UCI quoting/lists, including multiline JSON. Never source raw config.
    . /lib/functions.sh
    LOAD_STATE=
    option_cb() { printf '%s %s\n' "$CONFIG_SECTION" "$1" >> "$tmpdir/keys"; }
    list_cb() { option_cb "$1"; }
    : > "$tmpdir/keys"
    UCI_CONFIG_DIR=/etc/config
    config_load podkop || die 'UCI не может прочитать исходный конфиг.'
    local schema main_type key value
    config_get schema settings TYPE
    config_get main_type main TYPE
    if [ "$schema" = settings ]; then
        for key in $CONFIG_SECTIONS; do
            config_get value "$key" TYPE
            case "$value" in settings|section) ;; *) die 'Смешанная или неизвестная структура Podkop.' ;; esac
        done
        cp -p /etc/config/podkop "$tmpdir/config/podkop"
    elif [ -z "$schema" ] && [ "$main_type" = main ]; then
        : > "$tmpdir/config/podkop"
        sort -u "$tmpdir/keys" > "$tmpdir/sorted-keys"
        while read -r section key; do check_legacy_key "$section" "$key"; done < "$tmpdir/sorted-keys"
        stage_uci set podkop.settings=settings
        for key in dns_type dns_server bootstrap_dns_server dns_rewrite_ttl config_path cache_path \
            dont_touch_dhcp update_interval exclude_ntp shutdown_correctly; do
            copy_option main "$key" settings
        done
        copy_option main cache_file settings cache_path
        copy_option main iface settings source_network_interfaces
        copy_option main yacd settings enable_yacd
        copy_option main quic_disable settings disable_quic
        copy_option main mon_restart_ifaces settings enable_badwan_interface_monitoring
        copy_option main restart_ifaces settings badwan_monitored_interfaces
        copy_option main procd_reload_delay settings badwan_reload_delay
        copy_option main detour settings download_lists_via_proxy
        config_get_bool value main exclude_from_ip_enabled 0
        [ "$value" != 1 ] || copy_option main exclude_traffic_ip settings routing_excluded_ips
        config_get value main update_interval 1d
        case "$value" in *' '*) die 'Расписание cron старого Podkop требует ручного переноса.' ;; esac
        config_foreach migrate_section ''
        # These are the old backend's defaults, not a downloaded default configuration.
        for key in 'config_path=/etc/sing-box/config.json' 'cache_path=/tmp/sing-box/cache.db' \
            'bootstrap_dns_server=77.88.8.8' 'dns_type=doh' 'dns_server=1.1.1.1' 'update_interval=1d'; do
            stage_uci -q get "podkop.settings.${key%%=*}" >/dev/null ||
                put settings "${key%%=*}" "${key#*=}"
        done
        stage_uci -q get podkop.settings.source_network_interfaces >/dev/null ||
            add_item br-lan settings source_network_interfaces
        stage_uci commit podkop
        say 'Старый формат преобразован: настройки → settings, маршруты → section.'
    else
        die 'Формат конфига не распознан. Требуется ручной перенос; исходник не изменён.'
    fi
    option_cb() { :; }; list_cb() { :; }
    UCI_CONFIG_DIR="$tmpdir/config"
    config_load podkop || die 'Полученный конфиг не читается UCI.'
    local sections=0
    for key in $CONFIG_SECTIONS; do
        config_get value "$key" TYPE
        if [ "$value" = section ]; then validate_section "$key"; sections=$((sections + 1)); fi
    done
    [ "$sections" -gt 0 ] || die 'Нет ни одной секции маршрутизации.'
    for key in config_path cache_path; do
        config_get value settings "$key"
        case "$value" in /*) ;; *) die "Некорректный $key." ;; esac
    done
    say "Секций маршрутизации: $sections. UCI-конфиг проверен."
)

pkg_version() {
    if [ "$manager" = opkg ]; then
        opkg status "$1" 2>/dev/null | awk '/^Version: / {v=$2} /^Status:.* installed$/ {ok=1} END {if(ok) print v}'
    else
        # -v alone prints descriptions; --exists queries only installed providers.
        # Match the actual package name, not a provider such as sing-box-tiny.
        apk info --exists --verbose "$1" 2>/dev/null |
            sed -n "s/^$1-\([0-9v][^[:space:]]*\)$/\1/p" | head -n1
    fi
}

check_tmp_space() {
    local additional="$1" free_kb ram_kb
    free_kb=$(df -Pk /tmp | awk 'END {print $4}')
    ram_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    case "$free_kb:$ram_kb" in *[!0-9:]*|:*|*:) die 'Не удалось определить свободное место /tmp или доступную RAM.' ;; esac
    [ "$free_kb" -ge "$((additional + 2048))" ] || die "Недостаточно места в /tmp: свободно $free_kb КиБ, нужно ещё $((additional + 2048)) КиБ."
    [ "$ram_kb" -ge "$((additional + 32768))" ] || die "Недостаточно RAM: доступно $ram_kb КиБ, нужно $((additional + 32768)) КиБ с запасом."
}

check_install_space() {
    local file size total=0 needed free_kb
    for file in "$tmpdir"/packages/*; do
        if [ "$manager" = opkg ]; then
            tar -xOzf "$file" ./control.tar.gz > "$tmpdir/size-control.tar.gz" || die 'Не удалось прочитать размер IPK.'
            size=$(tar -xOzf "$tmpdir/size-control.tar.gz" ./control | awk '/^Installed-Size: / {print $2}')
        else
            apk adbdump --format json "$file" > "$tmpdir/size-apk.json" || die 'Не удалось прочитать размер APK.'
            size=$(jsonfilter -i "$tmpdir/size-apk.json" -e '@.info["installed-size"]') || die 'В APK нет installed-size.'
        fi
        case "$size" in ''|*[!0-9]*) die 'Некорректный распакованный размер пакета.' ;; esac
        [ "$size" -gt 0 ] || die 'Пустой распакованный размер пакета.'
        total=$((total + size))
    done
    # Keep the full unpacked set plus 1 MiB; do not assume removing ROM files frees flash.
    needed=$(((total + 1023) / 1024 + 1024))
    free_kb=$(df -Pk /root | awk 'END {print $4}')
    case "$free_kb" in ''|*[!0-9]*) die 'Не удалось определить свободное место flash.' ;; esac
    say "Flash: свободно $free_kb КиБ; для новых пакетов с запасом нужно $needed КиБ. Резерв хранится в /tmp."
    [ "$free_kb" -ge "$needed" ] || die 'Во flash не хватает места для новых пакетов; старый Podkop ещё не остановлен.'
    check_tmp_space 4096
}

download_asset() {
    local api="$1" meta="$2" name="$3" output="$4" url digest checksum size
    url=$(jsonfilter -i "$meta" -e "@.assets[@.name='$name'].url") || die 'Некорректные метаданные GitHub.'
    case "$url" in "$api"/releases/assets/*) ;; *) die "В релизе нет подходящего пакета $name." ;; esac
    digest=$(jsonfilter -i "$meta" -e "@.assets[@.name='$name'].digest") || die 'Не удалось прочитать digest.'
    checksum=${digest#sha256:}
    [ "$checksum" != "$digest" ] && printf '%s\n' "$checksum" | grep -Eq '^[0-9a-f]{64}$' || die "Нет SHA256 для $name."
    size=$(jsonfilter -i "$meta" -e "@.assets[@.name='$name'].size") || die 'Не удалось прочитать размер загрузки.'
    case "$size" in ''|*[!0-9]*) die "Нет корректного размера для $name." ;; esac
    check_tmp_space "$(((size + 1023) / 1024))"
    wget -T 30 -O "$output" --header='Accept: application/octet-stream' "$url" || die "Не удалось скачать $name."
    printf '%s  %s\n' "$checksum" "$output" | sha256sum -c - || die "SHA256 не совпала: $name."
}

check_jq() {
    local version lowest
    version=$(jq --version 2>/dev/null) || die "Для Podkop $PODKOP_VERSION нужен jq >= $JQ_REQUIRED_VERSION."
    version=${version#jq-}
    printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+(\.[0-9]+)?$' || die 'Не удалось определить версию jq.'
    lowest=$(printf '%s\n%s\n' "$version" "$JQ_REQUIRED_VERSION" | sort -V | head -n1)
    [ "$lowest" = "$JQ_REQUIRED_VERSION" ] || die "Установлен jq $version; для Podkop $PODKOP_VERSION нужен >= $JQ_REQUIRED_VERSION."
    say "jq $version: подходит."
}

check_opkg_dependents() {
    local dependents
    opkg whatdepends "$old_engine" > "$tmpdir/engine-dependents" || die 'Не удалось проверить зависимости движка.'
    grep -qx 'What depends on root set' "$tmpdir/engine-dependents" || die 'Не распознан вывод opkg whatdepends.'
    dependents=$(awk '$3 == "depends" && $4 == "on" && $1 !~ /^(podkop|luci-app-podkop|luci-i18n-podkop-ru)$/ {print $1}' "$tmpdir/engine-dependents")
    [ -z "$dependents" ] || die "Движок также используют пакеты: $dependents. Требуется ручная проверка их совместимости."
}

snapshot_ipk() {
    # Repack the *installed* files: old sing-box releases often no longer exist in feeds.
    local pkg="$1" info=/usr/lib/opkg/info path suffix work="$tmpdir/repack-$1" expected actual_name actual_version compressed
    mkdir -p "$work/control"
    [ -s "$info/$pkg.control" ] && [ -s "$info/$pkg.list" ] || die "Нет файлов opkg для сохранения $pkg."
    for suffix in control conffiles preinst postinst prerm postrm; do
        [ ! -f "$info/$pkg.$suffix" ] || cp -p "$info/$pkg.$suffix" "$work/control/$suffix"
    done
    : > "$work/files"
    while IFS= read -r path; do
        case "$path" in /*) ;; *) die "Некорректный путь в списке $pkg." ;; esac
        case "$path" in *'/../'*|*/..|*'/./'*) die "Небезопасный путь в списке $pkg." ;; esac
        # Include empty directories without recursively saving unrelated files in shared directories.
        if [ -L "$path" ] || [ -f "$path" ] || { [ -d "$path" ] && [ -z "$(ls -A "$path")" ]; }; then
            printf '%s\n' "${path#/}" >> "$work/files"
        fi
    done < "$info/$pkg.list"
    # Measure compressed data without storing a second large copy in RAM.
    compressed=$(tar -czf - -C / -T "$work/files" | wc -c)
    check_tmp_space "$(((compressed + 1023) / 1024 * 2 + 1024))"
    tar -czf "$work/data.tar.gz" -C / -T "$work/files" || die "Не удалось сохранить файлы $pkg."
    tar -czf "$work/control.tar.gz" -C "$work/control" .
    printf '2.0\n' > "$work/debian-binary"
    tar -czf "$backup/packages/$pkg.ipk" -C "$work" ./debian-binary ./control.tar.gz ./data.tar.gz
    tar -tzf "$backup/packages/$pkg.ipk" >/dev/null || die "Повреждён резервный пакет $pkg."
    tar -tzf "$work/data.tar.gz" >/dev/null || die "Повреждены сохранённые файлы $pkg."
    tar -xOzf "$backup/packages/$pkg.ipk" ./control.tar.gz > "$work/control.check.tar.gz"
    tar -xOzf "$work/control.check.tar.gz" ./control > "$work/control.check"
    expected=$(pkg_version "$pkg")
    actual_name=$(awk '/^Package: / {print $2}' "$work/control.check")
    actual_version=$(awk '/^Version: / {print $2}' "$work/control.check")
    [ -n "$expected" ] && [ "$actual_name" = "$pkg" ] && [ "$actual_version" = "$expected" ] ||
        die "Резервный IPK $pkg не совпадает с установленной версией $expected. Обновление не начато."
    rm -f "$work/data.tar.gz" "$work/control.check.tar.gz"
}

check_apk_identity() {
    local file="$1" pkg="$2" expected="$3" actual_name actual_version
    apk adbdump --format json "$file" > "$tmpdir/apk-identity.json" ||
        die "Не удалось прочитать внутренние метаданные APK $pkg."
    actual_name=$(jsonfilter -i "$tmpdir/apk-identity.json" -e '@.info.name') || die 'Некорректное имя в APK.'
    actual_version=$(jsonfilter -i "$tmpdir/apk-identity.json" -e '@.info.version') || die 'Некорректная версия в APK.'
    [ "$actual_name" = "$pkg" ] && [ "$actual_version" = "$expected" ] ||
        die "Резервный APK $pkg не совпадает с установленной версией $expected. Обновление не начато."
}

save_previous_apk() {
    local pkg="$1" version release_version api tag name fetch_dir archive meta="$tmpdir/previous-$1.json"
    version=$(pkg_version "$pkg")
    [ -n "$version" ] || die "Не определена установленная версия $pkg для отката."
    say "Сохраняем для отката: $pkg $version"
    case "$pkg" in
        podkop|luci-app-podkop|luci-i18n-podkop-ru)
            # These packages come from GitHub, not the OpenWrt feeds used by apk fetch.
            api=$PODKOP_API
            release_version=$version
            # LuCI translations have timestamp versions; release assets are renamed to the Podkop tag.
            [ "$pkg" != luci-i18n-podkop-ru ] || release_version=$(pkg_version podkop)
            tag=$(printf '%s\n' "$release_version" | sed -n 's/^v*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*$/\1/p')
            [ -n "$tag" ] || die "Неизвестная версия $pkg для отката."
            name="$pkg-$version.apk"
            [ "$pkg" != luci-i18n-podkop-ru ] || name="$pkg-$tag.apk"
            wget -T 30 -O "$meta" "$api/releases/tags/$tag" ||
                wget -T 30 -O "$meta" "$api/releases/tags/v$tag" || die "Не удалось получить прежний релиз $pkg."
            ;;
        podkop-engine|podkop-engine-full)
            api=$ENGINE_API
            name="${pkg}_${version}_openwrt_${arch}.apk"
            wget -T 30 -O "$meta" "$api/releases/tags/v$version" || die "Не удалось получить прежний релиз $pkg."
            ;;
        *)
            # apk 3.0.5 mishandles non-recursive name=version queries; collect by name and select locally.
            fetch_dir="$tmpdir/rollback-$pkg"
            mkdir -p "$fetch_dir"
            check_tmp_space 32768
            apk fetch --all-matches --output "$fetch_dir" "$pkg" ||
                die "Не удалось скачать $pkg для отката. Обновление не начато."
            archive="$fetch_dir/$pkg-$version.apk"
            [ -s "$archive" ] || die "В репозитории нет установленной версии $pkg=$version для отката. Обновление не начато."
            check_apk_identity "$archive" "$pkg" "$version"
            mv "$archive" "$backup/packages/$pkg-$version.apk" || die "Не удалось сохранить резервный пакет $pkg."
            rm -f "$fetch_dir"/*.apk
            return ;;
    esac
    download_asset "$api" "$meta" "$name" "$backup/packages/$name"
    check_apk_identity "$backup/packages/$name" "$pkg" "$version"
}

backup_reference() {
    local path="$1"
    case "$path" in /*) ;; *) die 'Локальный список должен иметь абсолютный путь.' ;; esac
    case "$path" in *'/../'*|*/..) die 'Некорректный путь локального списка.' ;; esac
    [ -f "$path" ] || die 'Один из локальных файлов списка не найден.'
    printf '%s\n' "${path#/}" >> "$backup/references"
}

save_backup() (
    mkdir -p "$backup/packages"
    cp -p /etc/config/podkop "$backup/podkop.before"
    cp -p /etc/config/dhcp "$backup/dhcp.before"
    [ ! -f /etc/config/sing-box ] || cp -p /etc/config/sing-box "$backup/sing-box.before"
    cp -p "$tmpdir/config/podkop" "$backup/podkop.migrated"
    : > "$backup/references"
    for path in /etc/config/podkop /etc/config/dhcp /etc/config/sing-box /etc/dnsmasq.conf /etc/apk/world \
        /etc/crontabs/root /etc/iproute2/rt_tables; do
        [ ! -f "$path" ] || printf '%s\n' "${path#/}" >> "$backup/references"
    done
    . /lib/functions.sh
    LOAD_STATE=
    UCI_CONFIG_DIR="$tmpdir/config"
    config_load podkop
    for section in $CONFIG_SECTIONS; do
        for key in local_domain_lists local_subnet_lists; do
            config_list_foreach "$section" "$key" backup_reference
        done
    done
    config_get path settings config_path
    [ ! -f "$path" ] || backup_reference "$path"
    sort -u "$backup/references" > "$backup/files"
    compressed=$(tar -czf - -C / -T "$backup/files" | wc -c)
    check_tmp_space "$(((compressed + 1023) / 1024 + 1024))"
    tar -czf "$backup/configs.tar.gz" -C / -T "$backup/files"
    for pkg in $original_packages; do
        if [ "$manager" = opkg ]; then snapshot_ipk "$pkg"; else save_previous_apk "$pkg"; fi
    done
)

wait_running() {
    local attempt=0
    while [ "$attempt" -lt 45 ]; do
        if /etc/init.d/sing-box running >/dev/null 2>&1; then return 0; fi
        sleep 2
        attempt=$((attempt + 1))
    done
    return 1
}

rollback() {
    say "Ошибка обновления. Возвращаю пакеты и настройки из $backup..." >&2
    /etc/init.d/podkop stop > "$backup/rollback.log" 2>&1 || true
    /etc/init.d/podkop-engine stop >> "$backup/rollback.log" 2>&1 || true
    if [ "$manager" = opkg ]; then
        opkg remove --force-depends luci-i18n-podkop-ru luci-app-podkop podkop podkop-engine podkop-engine-full >> "$backup/rollback.log" 2>&1 || true
        opkg install --force-downgrade "$backup"/packages/*.ipk >> "$backup/rollback.log" 2>&1 || return 1
    else
        # Negative constraints remove the replacement when the old provider was sing-box.
        set -- "$backup"/packages/*.apk
        case " $original_packages " in *' luci-app-podkop '*) ;; *) set -- "$@" '!luci-app-podkop' ;; esac
        case " $original_packages " in *' luci-i18n-podkop-ru '*) ;; *) set -- "$@" '!luci-i18n-podkop-ru' ;; esac
        case "$old_engine" in sing-box|sing-box-tiny) set -- "$@" '!podkop-engine' '!podkop-engine-full' ;; esac
        apk add --allow-untrusted "$@" >> "$backup/rollback.log" 2>&1 || return 1
    fi
    tar -xzf "$backup/configs.tar.gz" -C / >> "$backup/rollback.log" 2>&1 || return 1
    /etc/init.d/dnsmasq restart >> "$backup/rollback.log" 2>&1 || return 1
    /etc/init.d/podkop restart >> "$backup/rollback.log" 2>&1 || return 1
    wait_running || return 1
    say 'Прежние пакеты и настройки восстановлены. Обновление НЕ выполнено.' >&2
}

write_rollback() {
    # Keep an offline recovery command after the downloaded installer has been deleted.
    {
        printf '#!/bin/sh\nset -e\numask 077\n'
        printf "backup='%s'\nmanager='%s'\nold_engine='%s'\noriginal_packages='%s'\n" \
            "$backup" "$manager" "$old_engine" "$original_packages"
        printf 'say() { printf "%%s\\n" "$*"; }\n'
        sed -n '/^wait_running() {$/,/^}$/p' "$0"
        sed -n '/^rollback() {$/,/^}$/p' "$0"
        printf 'if rollback; then printf "rolled_back\\n" > "$backup/status"; else printf "rollback_failed\\n" > "$backup/status"; exit 1; fi\n'
    } > "$backup/rollback.sh"
    chmod 700 "$backup/rollback.sh"
    sh -n "$backup/rollback.sh" || die 'Не удалось подготовить команду отката.'
}

finish() {
    local result=$?
    trap - EXIT INT TERM
    if [ "$changed" = 1 ]; then
        if rollback; then
            printf 'rolled_back\n' > "$backup/status"
        else
            printf 'rollback_failed\n' > "$backup/status"
            say "Автоматический откат не завершён. Копия: $backup; подробности в rollback.log. Нужен локальный SSH-доступ." >&2
        fi
        result=1
    fi
    [ -z "$tmpdir" ] || rm -rf "$tmpdir"
    [ "$locked" = 0 ] || rmdir /tmp/podkop-upgrade.lock
    exit "$result"
}

main() {
    local check=0 release arch pkg version normalized latest names asset free_kb info
    case "${1:-}" in
        '') ;;
        --check) check=1 ;;
        *) die 'Использование: sh upgrade-podkop.sh [--check]' ;;
    esac
    [ "$#" -le 1 ] || die 'Слишком много аргументов.'
    [ "$(id -u)" = 0 ] || die 'Запустите от root на роутере.'
    [ -r /etc/openwrt_release ] && [ -x /etc/init.d/podkop ] || die 'Нужен OpenWrt с установленным Podkop.'
    for pkg in uci wget jsonfilter sha256sum tar mktemp sort cmp df nslookup sing-box; do
        command -v "$pkg" >/dev/null 2>&1 || die "Не найдена команда $pkg."
    done
    release=$(. /etc/openwrt_release; printf '%s' "$DISTRIB_RELEASE")
    case "$release" in 24.10.*|24.10|25.12.*|25.12) ;; *) die "OpenWrt $release не проверен. Поддерживаются 24.10 и 25.12." ;; esac
    if command -v apk >/dev/null 2>&1; then manager=apk; ext=apk
    elif command -v opkg >/dev/null 2>&1; then manager=opkg; ext=ipk
    else die 'Не найден opkg или apk.'; fi
    arch=$(. /etc/openwrt_release; printf '%s' "${DISTRIB_ARCH:-}")
    if [ -z "$arch" ]; then
        if [ "$manager" = opkg ]; then arch=$(opkg print-architecture | awk '$1 == "arch" && $3 ~ /^[0-9]+$/ && $3 > priority {priority=$3; arch=$2} END {print arch}')
        else arch=$(apk --print-arch); fi
    fi
    case "$arch" in ''|*[!a-zA-Z0-9_-]*) die 'Не удалось определить архитектуру OpenWrt.' ;; esac
    version=$(pkg_version podkop)
    [ -n "$version" ] || die 'Версия пакета Podkop не определена. Обновление отменено.'
    normalized=$(printf '%s\n' "$version" | sed -n 's/^v*\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*$/\1/p')
    [ -n "$normalized" ] || die 'Нестандартная версия Podkop; нужен ручной разбор.'
    latest=$(printf '%s\n%s\n' "$normalized" "$PODKOP_VERSION" | sort -V | tail -n1)
    [ "$latest" = "$PODKOP_VERSION" ] || die "Установлен Podkop новее $PODKOP_VERSION; понижение запрещено."
    legacy_split_dns=1
    latest=$(printf '%s\n0.5.7\n' "$normalized" | sort -V | head -n1)
    [ "$latest" != 0.5.7 ] || legacy_split_dns=0
    say "OpenWrt $release; архитектура $arch; $manager; Podkop $version → $PODKOP_VERSION."
    mkdir /tmp/podkop-upgrade.lock 2>/dev/null || die 'Другой запуск уже работает (или остался /tmp/podkop-upgrade.lock).'
    locked=1
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    tmpdir=$(mktemp -d /tmp/podkop-upgrade.XXXXXX)
    mkdir -p "$tmpdir/config" "$tmpdir/delta" "$tmpdir/packages"
    for pkg in podkop dhcp sing-box; do
        [ -z "$(uci changes "$pkg")" ] || die "В $pkg есть несохранённые изменения UCI. Сохраните их перед обновлением."
    done
    prepare_config
    old_engine=
    original_packages=
    engine_package=podkop-engine
    for pkg in sing-box sing-box-tiny podkop-engine podkop-engine-full; do
        info=$(pkg_version "$pkg")
        if [ -n "$info" ]; then
            [ -z "$old_engine" ] || die "Обнаружено несколько пакетов движка: $old_engine и $pkg. Требуется ручная проверка; автоматически не удаляю."
            old_engine=$pkg
            [ "$pkg" != podkop-engine-full ] || engine_package=podkop-engine-full
        fi
    done
    [ -n "$old_engine" ] || die 'Нет зарегистрированного пакета движка. Ручная установка не поддерживается.'
    for pkg in podkop luci-app-podkop luci-i18n-podkop-ru "$old_engine"; do
        [ -z "$(pkg_version "$pkg")" ] || original_packages="$original_packages $pkg"
    done
    for pkg in podkop-exp luci-app-podkop-exp https-dns-proxy nextdns luci-app-passwall luci-app-passwall2; do
        [ -z "$(pkg_version "$pkg")" ] || die "Обнаружен конфликтующий $pkg. Автоматически не удаляю."
    done
    say "Движок: $old_engine → $engine_package $ENGINE_VERSION."
    if [ "$old_engine" = podkop-engine ] || [ "$old_engine" = podkop-engine-full ]; then
        info=$(pkg_version "$old_engine")
        latest=$(printf '%s\n%s\n' "$info" "$ENGINE_VERSION" | sort -V | tail -n1)
        [ "$latest" = "$ENGINE_VERSION" ] || die 'Установлен более новый engine; понижение запрещено.'
    fi
    [ "$manager" != opkg ] || check_opkg_dependents
    if [ "$check" = 0 ] && [ "$normalized" = "$PODKOP_VERSION" ] &&
        [ "$(sing-box version | sed -n 's/^sing-box version //p' | head -n1)" = "$ENGINE_EXPECTED" ] &&
        cmp -s /etc/config/podkop "$tmpdir/config/podkop"; then
        say 'Целевые версии уже установлены, формат настроек актуален. Изменения не нужны.'
        return
    fi
    check_tmp_space 2048
    [ "$check" != 1 ] || check_jq
    wget -T 30 -O "$tmpdir/podkop.json" "$PODKOP_API/releases/tags/$PODKOP_VERSION" || die 'Не удалось получить релиз Podkop.'
    wget -T 30 -O "$tmpdir/engine.json" "$ENGINE_API/releases/tags/v$ENGINE_VERSION" || die 'Не удалось получить релиз engine.'
    names=$(jsonfilter -i "$tmpdir/podkop.json" -e '@.assets[*].name') || die 'Некорректные метаданные Podkop.'
    targets='podkop luci-app-podkop'
    [ -z "$(pkg_version luci-i18n-podkop-ru)" ] || targets="$targets luci-i18n-podkop-ru"
    for pkg in $targets; do
        asset=$(printf '%s\n' "$names" | grep -E "^${pkg}[-_]v?${PODKOP_VERSION}([-_].*)?\\.$ext$" || true)
        [ "$(printf '%s\n' "$asset" | wc -l)" = 1 ] && [ -n "$asset" ] || die "Не найден единственный пакет $pkg ($ext)."
        download_asset "$PODKOP_API" "$tmpdir/podkop.json" "$asset" "$tmpdir/packages/$pkg.$ext"
    done
    asset="${engine_package}_${ENGINE_VERSION}_openwrt_${arch}.$ext"
    download_asset "$ENGINE_API" "$tmpdir/engine.json" "$asset" "$tmpdir/packages/engine.$ext"
    check_install_space
    if [ "$check" = 1 ]; then
        say "Проверены миграция, jq, SHA256 архивов Podkop/$engine_package для $arch, flash и доступная RAM."
        say 'Установленные пакеты, активные настройки и службы не изменены. Место под резерв ещё не проверено; будущий JSON sing-box и работу прокси эта проверка не подтверждает.'
        return
    fi
    # apk fetch cannot find a rollback package without current repository indexes.
    "$manager" update || die 'Не удалось обновить списки пакетов. Основное обновление не начато.'
    backup=$(mktemp -d /tmp/podkop-upgrade-backup.XXXXXX)
    save_backup
    write_rollback
    printf 'prepared\n' > "$backup/status"
    printf 'OpenWrt=%s\narch=%s\nmanager=%s\nold_podkop=%s\nnew_podkop=%s\nold_engine=%s\nnew_engine=%s\n' \
        "$release" "$arch" "$manager" "$version" "$PODKOP_VERSION" "$old_engine" "$ENGINE_VERSION" > "$backup/versions.txt"
    say "Резервная копия (содержит секреты): $backup"
    say 'Резерв в RAM: сохранится после скрипта, но исчезнет после перезагрузки. При проблемах не перезагружайте роутер до отката.'
    # Install dependencies while the old DNS/proxy is still available.
    if [ "$manager" = opkg ]; then
        opkg install curl jq kmod-nft-tproxy coreutils-base64 bind-dig luci-base || die 'Не удалось подготовить зависимости.'
    else
        apk add curl jq kmod-nft-tproxy coreutils-base64 bind-dig luci-base || die 'Не удалось подготовить зависимости.'
    fi
    check_jq
    check_install_space
    # Refuse concurrent LuCI edits made during the downloads.
    cmp -s /etc/config/podkop "$backup/podkop.before" && [ -z "$(uci changes podkop)" ] || die 'Конфиг изменился во время подготовки. Запустите обновление заново.'
    cmp -s /etc/config/dhcp "$backup/dhcp.before" || die 'Настройки DNS изменились во время подготовки. Запустите обновление заново.'
    for pkg in dhcp sing-box; do
        [ -z "$(uci changes "$pkg")" ] || die "В $pkg появились несохранённые изменения UCI."
    done
    changed=1
    printf 'applying\n' > "$backup/status"
    /etc/init.d/podkop stop || die 'Не удалось остановить старый Podkop.'
    # Keep the pre-stop DNS snapshot for rollback; the old backend may restore DNS when stopping.
    if [ "$manager" = opkg ]; then
        case "$old_engine" in sing-box|sing-box-tiny) opkg remove --force-depends "$old_engine" || die 'Не удалось удалить старый движок.' ;; esac
        opkg install "$tmpdir/packages/engine.ipk" || die 'Не удалось установить engine.'
        opkg install "$tmpdir/packages/podkop.ipk" "$tmpdir/packages/luci-app-podkop.ipk" || die 'Не удалось обновить Podkop/LuCI.'
        [ ! -f "$tmpdir/packages/luci-i18n-podkop-ru.ipk" ] || opkg install "$tmpdir/packages/luci-i18n-podkop-ru.ipk" || die 'Не удалось обновить перевод.'
    else
        apk add --allow-untrusted "$tmpdir"/packages/*.apk || die 'Не удалось обновить пакеты.'
    fi
    # Do not let the package manager's conffile policy reset user settings.
    cp -p "$backup/podkop.migrated" /etc/config/podkop
    [ ! -f "$backup/sing-box.before" ] || cp -p "$backup/sing-box.before" /etc/config/sing-box
    installed=$(sing-box version | sed -n 's/^sing-box version //p' | head -n1)
    [ "$installed" = "$ENGINE_EXPECTED" ] || die 'После установки получена неожиданная версия engine.'
    installed=$(pkg_version podkop | sed 's/^v//;s/-r[0-9]*$//')
    [ "$installed" = "$PODKOP_VERSION" ] || die 'После установки получена неожиданная версия Podkop.'
    # Old stop restored DNS; the new start must now save and configure it afresh.
    uci set podkop.settings.shutdown_correctly=1
    uci commit podkop
    /etc/init.d/podkop restart || die 'Не удалось перезапустить Podkop.'
    wait_running || die 'За 90 секунд запуск sing-box не подтвердился.'
    config_path=$(uci -q get podkop.settings.config_path)
    sing-box check -c "$config_path" > "$backup/config-check.log" 2>&1 || die 'Сгенерированный JSON не прошёл sing-box check.'
    # OpenWrt may omit the timeout applet; use the resolver directly.
    nslookup openwrt.org > "$backup/dns-check.log" 2>&1 || die 'DNS роутера после обновления не отвечает.'
    printf 'enabled_verified\n' > "$backup/status"
    changed=0
    say "Готово: Podkop $PODKOP_VERSION + $ENGINE_EXPECTED. Настройки перенесены. Резерв: $backup"
    say 'Проверьте сайты через прокси и диагностику Podkop. При старом виде LuCI обновите страницу со сбросом кэша.'
}

main "$@"
