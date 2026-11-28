#!/bin/sh
# start.sh — запуск nfqws2 с выбранным профилем и настройка iptables.

BASE=${BASE:-/data/opt/zapret2}
MARK=0x40000000
QNUM=${QNUM:-200}
HOSTLIST=$BASE/hosts.txt

IFACE=${IFACE:-$(ip route 2>/dev/null | awk '/^default/{print $5; exit}')}
[ -n "$IFACE" ] || IFACE=wlan0

# Проверяем наличие nfqws2.
[ -x "$BASE/bin/nfqws2" ] || {
    echo "[zapret2] ERROR: $BASE/bin/nfqws2 not found" >&2
    exit 1
}

# Читаем ID выбранного профиля.
STRATEGY=legacy
if [ -f "$BASE/strategy" ]; then
    STRATEGY=$(cat "$BASE/strategy" 2>/dev/null)
fi

# Разрешаем только известные профили.
case "$STRATEGY" in
    official-v1.0.6)
        echo "[zapret2] migrating obsolete strategy official-v1.0.6 to official-v1.0.8"
        STRATEGY=official-v1.0.8
        ;;
    legacy|official-v1.0.8)
        ;;
    *)
        echo "[zapret2] WARNING: unknown strategy '$STRATEGY', using legacy" >&2
        STRATEGY=legacy
        ;;
esac

PROFILE_FILE="$BASE/strategies/$STRATEGY.conf"

[ -f "$PROFILE_FILE" ] || {
    echo "[zapret2] ERROR: profile not found: $PROFILE_FILE" >&2
    exit 1
}

# HOSTLIST определён заранее, поэтому переменные профиля
# подставятся при чтении конфигурации.
. "$PROFILE_FILE"

[ -n "$NFQWS2_OPT" ] || {
    echo "[zapret2] ERROR: NFQWS2_OPT is empty in $PROFILE_FILE" >&2
    exit 1
}

case "$NFQWS2_UDP" in
    0|1) ;;
    *)
        echo "[zapret2] ERROR: invalid NFQWS2_UDP in $PROFILE_FILE" >&2
        exit 1
        ;;
esac

echo "[zapret2] Using strategy: $STRATEGY"

# Останавливаем предыдущий экземпляр.
"$BASE/stop.sh" >/dev/null 2>&1

# Подготавливаем аргументы профиля.
# Отключаем pathname expansion, чтобы символы профиля
# не раскрывались как имена файлов.
set -f
set -- $NFQWS2_OPT

# Запускаем nfqws2.
"$BASE/bin/nfqws2" --qnum="$QNUM" --fwmark="$MARK" \
    --lua-init="@$BASE/lua/zapret-lib.lua" \
    --lua-init="@$BASE/lua/zapret-antidpi.lua" \
    --lua-init="@$BASE/lua/zapret-auto.lua" \
    "$@" \
    >>"$BASE/nfqws2.log" 2>&1 &

echo $! > "$BASE/nfqws2.pid"

sleep 1

if ! kill -0 "$(cat "$BASE/nfqws2.pid")" 2>/dev/null; then
    echo "[zapret2] ERROR: nfqws2 failed to start, see $BASE/nfqws2.log" >&2
    rm -f "$BASE/nfqws2.pid"
    exit 1
fi

# Ограничение количества пакетов.
CONNB=""
CONNB_UDP=""

if grep -qw connbytes /proc/net/ip_tables_matches 2>/dev/null; then
    CONNB="-m connbytes --connbytes-dir=original --connbytes-mode=packets --connbytes 1:20"
    CONNB_UDP="-m connbytes --connbytes-dir=original --connbytes-mode=packets --connbytes 1:5"
fi

# Создаём цепочку.
iptables -t mangle -N ZAPRET2 2>/dev/null
iptables -t mangle -F ZAPRET2

# Защита от повторной обработки пакетов nfqws2.
iptables -t mangle -A ZAPRET2 -m mark --mark "$MARK/$MARK" -j RETURN

# TCP HTTP и HTTPS.
iptables -t mangle -A ZAPRET2 -o "$IFACE" -p tcp --dport 80 $CONNB \
    -j NFQUEUE --queue-num "$QNUM" --queue-bypass

iptables -t mangle -A ZAPRET2 -o "$IFACE" -p tcp --dport 443 $CONNB \
    -j NFQUEUE --queue-num "$QNUM" --queue-bypass

# QUIC: только если профиль включает UDP и доступен connbytes.
if [ "$NFQWS2_UDP" = "1" ]; then
    if [ -n "$CONNB_UDP" ]; then
        iptables -t mangle -A ZAPRET2 -o "$IFACE" -p udp --dport 443 $CONNB_UDP \
            -j NFQUEUE --queue-num "$QNUM" --queue-bypass
        echo "[zapret2] QUIC enabled (UDP, first 5 packets)"
    else
        echo "[zapret2] WARNING: connbytes unavailable, QUIC interception disabled" >&2
    fi
fi

# Подключаем цепочку к POSTROUTING.
iptables -t mangle -C POSTROUTING -j ZAPRET2 2>/dev/null ||
    iptables -t mangle -I POSTROUTING -j ZAPRET2

echo "[zapret2] Started successfully"
exit 0
