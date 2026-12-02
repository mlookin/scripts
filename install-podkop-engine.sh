#!/bin/sh
# Install the tested release; changing this version is an explicit maintainer decision.
set -eu
umask 077

version=1.14.6-r30
expected=1.14.6-pdk-r30
api=https://api.github.com/repos/podkop-net/podkop-engine
tmpdir=

say() { printf '%s\n' "$*"; }
die() { say "Ошибка: $*" >&2; exit 1; }
cleanup() { [ -z "$tmpdir" ] || rm -rf "$tmpdir"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

main() {
    [ "$(id -u)" = 0 ] || die 'Запустите скрипт от root на роутере.'
    [ -r /etc/openwrt_release ] || die 'Поддерживается только OpenWrt.'
    [ -x /etc/init.d/podkop ] || die 'Сначала установите Podkop.'
    for tool in wget jsonfilter sha256sum mktemp; do
        command -v "$tool" >/dev/null 2>&1 || die "Не найдена команда $tool."
    done

    if command -v apk >/dev/null 2>&1; then
        manager=apk
        ext=apk
    elif command -v opkg >/dev/null 2>&1; then
        manager=opkg
        ext=ipk
    else
        die 'Не найден ни apk, ни opkg.'
    fi

    # apk may report only "aarch64"; OpenWrt records the precise package architecture.
    arch=$(. /etc/openwrt_release; printf '%s' "${DISTRIB_ARCH:-}")
    if [ -z "$arch" ]; then
        if [ "$manager" = opkg ]; then
            arch=$(opkg print-architecture | sort -nk3 | tail -n1 | awk '{print $2}')
        else
            arch=$(apk --print-arch)
        fi
    fi
    case "$arch" in
        ''|*[!a-zA-Z0-9_-]*) die 'Не удалось определить архитектуру OpenWrt.' ;;
    esac

    package=podkop-engine
    if [ "$manager" = apk ]; then
        if apk info -e podkop-engine-full >/dev/null 2>&1; then
            package=podkop-engine-full
        fi
    elif opkg status podkop-engine-full 2>/dev/null | grep -q '^Status:.* installed$'; then
        package=podkop-engine-full
    fi

    current=$(sing-box version 2>/dev/null | sed -n 's/^sing-box version //p' | head -n1)
    if [ "$current" = "$expected" ]; then
        say "Уже установлен sing-box $expected. Изменения не нужны."
        return
    fi

    asset="${package}_${version}_openwrt_${arch}.${ext}"
    say "OpenWrt: $arch; менеджер: $manager"
    say "Устанавливаем: $asset"
    tmpdir=$(mktemp -d /tmp/podkop-engine.XXXXXX) || die 'Не удалось создать временный каталог.'
    meta="$tmpdir/release.json"
    wget -T 30 -O "$meta" "$api/releases/tags/v$version" ||
        die 'Не удалось получить релиз GitHub. Проверьте доступ к api.github.com.'
    url=$(jsonfilter -i "$meta" -e "@.assets[@.name='$asset'].url") ||
        die 'GitHub вернул некорректный список пакетов.'
    [ -n "$url" ] || die "В релизе нет $asset. Проверьте DISTRIB_ARCH в /etc/openwrt_release."
    case "$url" in
        "$api"/releases/assets/*) ;;
        *) die 'GitHub вернул неожиданный адрес пакета.' ;;
    esac
    digest=$(jsonfilter -i "$meta" -e "@.assets[@.name='$asset'].digest") ||
        die 'Не удалось прочитать SHA256 пакета.'
    checksum=${digest#sha256:}
    [ "$checksum" != "$digest" ] && printf '%s\n' "$checksum" | grep -Eq '^[0-9a-f]{64}$' ||
        die 'В релизе нет корректной контрольной суммы SHA256.'

    download="$tmpdir/engine.$ext"
    wget -T 30 -O "$download" --header='Accept: application/octet-stream' "$url" ||
        die 'Не удалось скачать пакет. Установленные пакеты не менялись.'
    printf '%s  %s\n' "$checksum" "$download" | sha256sum -c - ||
        die 'SHA256 не совпала. Установка отменена.'

    "$manager" update || die 'Не удалось обновить списки пакетов. Установка отменена.'

    # opkg needs a separate removal. Stage the exact old package before touching it.
    previous=
    rollback=
    if [ "$manager" = opkg ]; then
        for candidate in sing-box sing-box-tiny; do
            info=$(opkg status "$candidate" 2>/dev/null) || info=
            if printf '%s\n' "$info" | grep -q '^Status:.* installed$'; then
                previous=$candidate
                old_version=$(printf '%s\n' "$info" | sed -n 's/^Version: //p')
                old_arch=$(printf '%s\n' "$info" | sed -n 's/^Architecture: //p')
                rollback="$tmpdir/${previous}_${old_version}_${old_arch}.ipk"
                (cd "$tmpdir" && opkg download "$previous") ||
                    die 'Не удалось скачать прежний sing-box для отката. Ничего не удалено.'
                [ -f "$rollback" ] ||
                    die "В репозитории нет установленной версии $previous $old_version для отката. Ничего не удалено."
                break
            fi
        done
    fi

    backup=$(mktemp -d /root/podkop-engine-backup.XXXXXX) || die 'Не удалось создать резервную копию.'
    for file in /etc/config/podkop /etc/config/sing-box /etc/init.d/sing-box; do
        if [ -f "$file" ]; then
            cp -p "$file" "$backup/$(basename "$file").$(basename "$(dirname "$file")")" ||
                die "Не удалось сохранить $file. Установка отменена."
        fi
    done
    printf 'manager=%s\nprevious=%s\ntarget=%s\n' "$manager" "$current" "$asset" > "$backup/install.txt"
    if [ -n "$rollback" ]; then
        cp "$rollback" "$backup/previous.ipk" || die 'Не удалось сохранить пакет для отката.'
    fi
    say "Резервная копия настроек: $backup (доступна только root)"

    if [ "$manager" = apk ]; then
        apk add --allow-untrusted "$download" ||
            die "apk не установил пакет. Резервная копия: $backup"
    else
        if [ -n "$previous" ]; then
            /etc/init.d/podkop stop || die 'Не удалось остановить Podkop перед заменой.'
            if ! opkg remove --force-depends "$previous"; then
                /etc/init.d/podkop restart || true
                die 'Не удалось удалить прежний sing-box.'
            fi
        fi
        if ! opkg install "$download"; then
            if [ -n "$rollback" ]; then
                if opkg install "$backup/previous.ipk"; then
                    for file in /etc/config/podkop /etc/config/sing-box /etc/init.d/sing-box; do
                        saved="$backup/$(basename "$file").$(basename "$(dirname "$file")")"
                        [ ! -f "$saved" ] || cp -p "$saved" "$file" ||
                            die "Не удалось восстановить $file. Резервная копия: $backup"
                    done
                    /etc/init.d/podkop restart || die "Прежний пакет возвращён, но Podkop не запустился. Копия: $backup"
                    die 'Установка не удалась. Прежний пакет и настройки восстановлены.'
                fi
                die "Откат не удался. Podkop оставлен остановленным. Пакет для восстановления: $backup/previous.ipk"
            fi
            die "opkg не установил пакет. Резервная копия: $backup"
        fi
    fi

    installed=$(sing-box version | sed -n 's/^sing-box version //p' | head -n1)
    [ "$installed" = "$expected" ] || die "После установки версия $installed вместо $expected. Копия: $backup"
    /etc/init.d/podkop restart || die "Не удалось перезапустить Podkop. Резервная копия: $backup"
    # procd starts Podkop asynchronously; it still has to generate the sing-box configuration.
    say 'Ожидаем запуск sing-box (до 60 с)...'
    attempts=0
    until /etc/init.d/sing-box running >/dev/null 2>&1; do
        [ "$attempts" -lt 30 ] ||
            die "За 60 с запуск sing-box не подтвердился. Проверьте /etc/init.d/sing-box status и logread -e sing-box. Резервная копия: $backup"
        sleep 2
        attempts=$((attempts + 1))
    done
    say "Готово: sing-box $installed; Podkop перезапущен."
    say 'Проверьте диагностику Podkop и открытие сайтов через прокси.'
}

main "$@"
