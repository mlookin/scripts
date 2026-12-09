#!/bin/sh
# SPDX-License-Identifier: MIT
# updage-podkop-dnscrypt.sh - обновление Podkop с сохранением DNS-записей dnsmasq.
#
# Запуск от root на роутере; upgrade-podkop.sh должен лежать в той же папке:
#   scp upgrade-podkop.sh updage-podkop-dnscrypt.sh root@router:/tmp/
#   ssh root@router 'sh /tmp/updage-podkop-dnscrypt.sh'
#   ssh root@router 'sh /tmp/updage-podkop-dnscrypt.sh --check'
#
# Зачем: Podkop при старте переносит все dnsmasq server в свой podkop_server,
# оставляет server=127.0.0.42, noresolv=1, cachesize=0, а при остановке
# возвращает обратно. Если остановка или обновление сорвались, в dnsmasq может
# не остаться даже 127.0.0.42, и на роутере ничего не резолвится. Скрипт
# включает dont_touch_dhcp (Podkop не трогает dnsmasq), до и после обновления
# держит полный список форвардов и проверяет, что DNS действительно отвечает.
set -eu
umask 077

podkop_dns=127.0.0.42
dnsmasq='dhcp.@dnsmasq[0]'
podkop_section=
# uci get склеивает элементы списка пробелами; -d переключает разделитель.
newline='
'
here=$(cd "$(dirname "$0")" && pwd)
updater="$here/upgrade-podkop.sh"
tmpdir=
backup=
wanted=
dns_saved=0
restored=0
check=0

say() { printf '%s\n' "$*"; }
die() { say "Ошибка: $*" >&2; exit 1; }

# Первым идёт форвард Podkop, затем пользовательские записи по одному разу.
build_wanted() {
    printf '%s\n' "$podkop_dns"
    awk 'NF && !seen[$0]++' | grep -Fxv "$podkop_dns" || :
}

# Пока Podkop управляет DNS (dont_touch_dhcp=0), пользовательские записи лежат
# в podkop_server. При dont_touch_dhcp=1 список server уже полный: старый
# podkop_server не подмешиваем, иначе удалённые записи вернутся.
list_servers() {
    local dont_touch
    uci -q -d "$newline" get "$dnsmasq.server" 2>/dev/null || :
    dont_touch=$(uci -q get "podkop.$podkop_section.dont_touch_dhcp" 2>/dev/null || :)
    if [ "$dont_touch" != 1 ]; then
        uci -q -d "$newline" get "$dnsmasq.podkop_server" 2>/dev/null || :
    fi
}

save_dns() {
    # Старый/чужой скрипт мог склеить записи в одну строку с пробелом.
    # Валидный dnsmasq server пробелов и кавычек не содержит — чиним при чтении.
    list_servers | tr -d "'" | tr ' ' '\n' | build_wanted > "$wanted"
}

apply_dns() {
    local value
    [ -s "$wanted" ] || return 1
    uci -q delete "$dnsmasq.server" 2>/dev/null || :
    while IFS= read -r value; do
        if [ -n "$value" ]; then
            uci add_list "$dnsmasq.server=$value" || return 1
        fi
    done < "$wanted"
    uci set "$dnsmasq.noresolv=1" || return 1
    uci set "$dnsmasq.cachesize=0" || return 1
    uci commit dhcp || return 1
    /etc/init.d/dnsmasq restart >/dev/null 2>&1 || return 1
}

set_dont_touch() {
    local current
    current=$(uci -q get "podkop.$podkop_section.dont_touch_dhcp" 2>/dev/null || :)
    if [ "$current" = 1 ]; then
        say "dont_touch_dhcp уже включён ($podkop_section)."
        return 0
    fi
    uci set "podkop.$podkop_section.dont_touch_dhcp=1" || return 1
    uci commit podkop || return 1
    say "Включён dont_touch_dhcp ($podkop_section): Podkop не переписывает dnsmasq."
}

verify_dns() {
    local attempt=0
    while [ "$attempt" -lt 30 ]; do
        if nslookup openwrt.org 127.0.0.1 >/dev/null 2>&1 &&
            nslookup openwrt.org "$podkop_dns" >/dev/null 2>&1; then
            break
        fi
        sleep 2
        attempt=$((attempt + 1))
    done
    [ "$attempt" -lt 30 ] || return 1
    [ "$(uci -q -d "$newline" get "$dnsmasq.server")" = "$(cat "$wanted")" ] || return 1
    [ "$(uci -q get "$dnsmasq.noresolv")" = 1 ] || return 1
    [ "$(uci -q get "$dnsmasq.cachesize")" = 0 ] || return 1
}

restore_dns() {
    if [ "$dns_saved" = 0 ]; then
        return 0
    fi
    apply_dns || return 1
    restored=1
    return 0
}

finish() {
    rc=$?
    trap - EXIT INT TERM
    if [ "$check" = 0 ] && [ "$dns_saved" = 1 ] && [ "$restored" = 0 ]; then
        if restore_dns; then
            say 'DNS-записи dnsmasq восстановлены.'
        else
            say "Не удалось вернуть DNS-записи. Копия: $backup" >&2
            if [ "$rc" = 0 ]; then
                rc=1
            fi
        fi
    fi
    if [ -n "$tmpdir" ]; then
        rm -rf "$tmpdir"
    fi
    exit "$rc"
}

selfcheck() {
    local got want
    want='127.0.0.42
/*.ru/77.88.8.1
10.1.2.3'
    got=$(printf '%s\n' '/*.ru/77.88.8.1' '127.0.0.42' '' '/*.ru/77.88.8.1' '10.1.2.3' | build_wanted)
    if [ "$got" != "$want" ]; then
        die 'Самопроверка build_wanted не пройдена.'
    fi
    say 'Самопроверка пройдена.'
}

main() {
    local rc=0 forwards
    case "${1:-}" in
        --selfcheck) selfcheck; return 0 ;;
    esac
    [ "$#" -le 1 ] || die 'Слишком много аргументов.'
    case "${1:-}" in
        '') ;;
        --check) check=1 ;;
        *) die 'Использование: sh updage-podkop-dnscrypt.sh [--check|--selfcheck]' ;;
    esac
    [ "$(id -u)" = 0 ] || die 'Запустите от root на роутере.'
    [ -r /etc/openwrt_release ] || die 'Нужен OpenWrt.'
    [ -x /etc/init.d/podkop ] || die 'Podkop не установлен.'
    [ -x /etc/init.d/dnsmasq ] || die 'dnsmasq не установлен.'
    [ -f /etc/config/podkop ] || die 'Нет /etc/config/podkop.'
    [ -f "$updater" ] || die "Нет $updater: положите upgrade-podkop.sh рядом со скриптом."
    for tool in uci awk grep nslookup sed; do
        command -v "$tool" >/dev/null 2>&1 || die "Не найдена команда $tool."
    done
    uci -q get "$dnsmasq" >/dev/null 2>&1 || die 'В /etc/config/dhcp нет секции dnsmasq.'
    uci -q export dhcp >/dev/null 2>&1 || die 'UCI не может прочитать /etc/config/dhcp.'
    if uci -q get podkop.settings >/dev/null 2>&1; then
        podkop_section=settings
    elif uci -q get podkop.main >/dev/null 2>&1; then
        podkop_section=main
    else
        die 'Формат /etc/config/podkop не распознан (нет ни settings, ни main).'
    fi
    tmpdir=$(mktemp -d /tmp/podkop-dns.XXXXXX) || die 'Не удалось создать временный каталог.'
    wanted="$tmpdir/wanted"
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    save_dns
    if [ "$check" = 1 ]; then
        say 'Будут сохранены DNS-записи dnsmasq:'
        sed 's/^/  /' "$wanted"
        say 'dont_touch_dhcp будет включён.'
        sh "$updater" --check
        return 0
    fi
    # Не коммитим чужие несохранённые правки из LuCI/ssh.
    if [ -n "$(uci changes dhcp)" ] || [ -n "$(uci changes podkop)" ]; then
        die 'В dhcp/podkop есть несохранённые изменения UCI. Сохраните или отмените их.'
    fi
    backup=$(mktemp -d /root/podkop-dns-backup.XXXXXX 2>/dev/null) ||
        backup=$(mktemp -d /tmp/podkop-dns-backup.XXXXXX) ||
        die 'Не удалось создать каталог для резервной копии.'
    cp -p /etc/config/dhcp "$backup/dhcp.before" || die 'Не удалось сохранить /etc/config/dhcp.'
    forwards=$(wc -l < "$wanted" | tr -d ' ')
    say "Резервная копия dnsmasq: $backup/dhcp.before"
    say 'DNS-записи, которые останутся после обновления:'
    sed 's/^/  /' "$wanted"
    say 'dnsmasq: noresolv=1, cachesize=0 (требование режима dont_touch_dhcp).'
    if [ "$forwards" -le 1 ]; then
        say 'Внимание: своих DNS-форвардов в dnsmasq нет, останется только 127.0.0.42.'
    fi
    dns_saved=1
    set_dont_touch || die 'Не удалось включить dont_touch_dhcp.'
    apply_dns || die 'Не удалось записать DNS-настройки dnsmasq.'
    say 'DNS-записи записаны; запускаю обновление.'
    sh "$updater" || rc=$?
    if [ "$rc" != 0 ]; then
        say "Обновление не выполнено (код $rc). Возвращаю DNS-записи." >&2
        restore_dns ||
            say 'Не удалось вернуть DNS-записи — восстановите вручную из dhcp.before.' >&2
        exit "$rc"
    fi
    restore_dns || die 'Не удалось вернуть DNS-записи dnsmasq.'
    if ! verify_dns; then
        say 'DNS не отвечает — перезапускаю Podkop.' >&2
        /etc/init.d/podkop restart >/dev/null 2>&1 || :
        if ! verify_dns; then
            die "DNS не работает. Смотрите logread -e podkop; копия /etc/config/dhcp: $backup"
        fi
    fi
    say "Готово: sing-box $(sing-box version 2>/dev/null | sed -n 's/^sing-box version //p' | head -n1), DNS-записи dnsmasq сохранены."
    say "Копия /etc/config/dhcp: $backup/dhcp.before"
}

main "$@"
