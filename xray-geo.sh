#!/bin/sh
# OpenWrt 25.12 / transparent and SOCKS LAN proxy.
set -eu
umask 077

VERSION=1.4.2
STATE=/etc/xray-geo
CONFIG=$STATE/config.json
MODE=$STATE/mode
COMMAND=/usr/bin/xray-geo
PACKAGES=$STATE/installed-packages
UCI_BACKUP=$STATE/xray.uci-before
BOOT_BACKUP=$STATE/xray.boot-before
ASSETS=/usr/share/xray
FIREWALL=/etc/nftables.d/95-xray-geo.nft
ROUTE=/etc/init.d/xray-geo-route
HOTPLUG=/etc/hotplug.d/iface/99-xray-geo
ROUTE_PAUSED=/var/run/xray-geo-route.paused
TPROXY_CHAIN=xray_geo_tproxy
XRAY_INIT=/etc/init.d/xray
XRAY_UCI=/etc/config/xray
PORT=12347
SOCKS_PORT=1080

fail() { printf '%s\n' "xray-geo: $*" >&2; exit 1; }
usage() {
    printf 'Usage: %s check|apply [--mode transparent|proxy] [--socks-port PORT]\n' "${0##*/}"
    printf '       %s             [--rules FILE] [--profile FILE|-] [--lan-device DEVICE]\n' "${0##*/}"
    printf '       %s update|migrate|geo-version|geo-update|xray-update|status|show-config|disable|uninstall\n' "${0##*/}"
    printf '       %s --version\n' "${0##*/}"
    cat <<'HELP'
Rules default to /etc/xray-geo/rules.txt. Use --profile on the first run.
Use one rule per line: example.org, domain:example.org, geosite:youtube or geoip:de.
A profile contains vless:// XHTTP links, one per line. '-' reads from standard input.
Two or more distinct profiles are used in round-robin order for matching traffic.
Without --profile, the existing managed profile is reused.
Without --mode, reuse the last applied mode (initially transparent).
proxy serves TCP SOCKS5 on the LAN IPv4 address, port 1080 by default.
check installs missing dependencies and validates without activating the proxy.
It also checks GitHub and offers to install a newer version in an interactive terminal.
update installs a newer xray-geo script from GitHub.
migrate upgrades the active transparent runtime without rebuilding the Xray configuration.
geo-version refreshes APK indexes and compares installed and repository geodata versions.
geo-update upgrades GeoIP and GeoSite from APK and reloads a running managed Xray.
xray-update upgrades xray-core from APK and restarts a running managed Xray.
show-config prints formatted JSON for the running managed Xray, including credentials.
uninstall removes xray-geo, its saved configuration and rules, and tracked dependencies.
HELP
}

install_missing_packages() {
    local package count=$#
    # Keep existing packages in their original APK world state.
    while [ "$count" -gt 0 ]; do
        package=$1
        shift
        count=$((count - 1))
        apk info -e "$package" >/dev/null 2>&1 || set -- "$@" "$package"
    done
    [ "$#" -gt 0 ] || return 0

    # Record the candidates before APK runs, so a failed add can be cleaned up.
    mkdir -p "$STATE"
    {
        if [ -f "$PACKAGES" ]; then cat "$PACKAGES"; fi
        printf '%s\n' "$@"
    } > "$work/packages"
    sort -u "$work/packages" > "$PACKAGES.new"
    mv -f "$PACKAGES.new" "$PACKAGES"
    apk add "$@" || fail 'could not install missing packages'
}

remove_firewall() {
    [ -f "$FIREWALL" ] || return 0
    mv "$FIREWALL" "$work/firewall"
    if ! fw4 reload; then
        mv "$work/firewall" "$FIREWALL"
        fw4 reload || :
        fail 'firewall reload failed; previous include restored'
    fi
}

route_is_new() {
    [ -f "$ROUTE" ] && grep -Fq 'procd_set_param command /usr/bin/xray-geo route-watch' "$ROUTE"
}

route_is_legacy() {
    [ -f "$ROUTE" ] && grep -Fxq 'START=18' "$ROUTE" && grep -Fxq 'route_table=190' "$ROUTE"
}

remove_route() {
    local lan_device
    if [ -f "$HOTPLUG" ] && grep -Fxq '# Managed by xray-geo.' "$HOTPLUG"; then
        rm -f "$HOTPLUG" || return 1
    fi
    [ -x "$ROUTE" ] || return 0
    lan_device=$(route_device) && [ -n "$lan_device" ] || return 1
    "$ROUTE" disable || return 1
    if route_is_new; then
        if "$ROUTE" running; then "$ROUTE" unwatch || return 1; fi
        route_remove_owned || return 1
    elif route_is_legacy; then
        route_remove_legacy || return 1
    else
        return 1
    fi
    rm -f "$ROUTE_PAUSED"
}

stop_xray_process() {
    local service command pid attempt=0
    service=$(ubus call service list '{"name":"xray"}') || return 1
    command=$(jsonfilter -s "$service" -e '@.xray.instances.xray.command[*]' || :)
    [ -n "$command" ] || return 0
    [ "$command" = "$(managed_xray_command)" ] || return 1
    pid=$(jsonfilter -s "$service" -e '@.xray.instances.xray.pid' || :)
    "$XRAY_INIT" stop || return 1
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    [ "$pid" -gt 1 ] || return 0
    while kill -0 "$pid" 2>/dev/null; do
        [ "$attempt" -lt 15 ] || return 1
        attempt=$((attempt + 1))
        sleep 1
    done
}

stop_xray() {
    stop_xray_process || return 1
    "$XRAY_INIT" disable
}

deactivate() {
    local stop_service=$1
    # Keep the LAN access rule in place until any managed SOCKS listener is closed.
    if [ "$stop_service" = 1 ] &&
       [ "$(jsonfilter -i "$CONFIG" -e '@.inbounds[0].protocol' 2>/dev/null || :)" = socks ]; then
        stop_xray || fail 'could not stop managed Xray'
        stop_service=0
    fi
    remove_firewall
    remove_route || fail 'could not remove managed policy routing'
    if [ "$stop_service" = 1 ]; then stop_xray || fail 'could not stop managed Xray'; fi
}

saved_mode() {
    local saved=transparent
    if [ -f "$MODE" ]; then saved=$(cat "$MODE") || return 1; fi
    case "$saved" in
        transparent|proxy) printf '%s\n' "$saved" ;;
        *) fail "$MODE: invalid saved mode" ;;
    esac
}

uninstall() {
    local package managed=0 legacy=0
    set --
    if [ -f "$PACKAGES" ]; then
        command -v apk >/dev/null || fail 'APK is required to remove tracked packages'
        while IFS= read -r package; do
            case "$package" in
                xray-core|v2ray-geoip|v2ray-geosite|ip-full|kmod-nft-tproxy)
                    set -- "$@" "$package" ;;
                *) fail "invalid entry in $PACKAGES" ;;
            esac
        done < "$PACKAGES"
    fi

    if [ -f "$CONFIG" ] || [ -f "$UCI_BACKUP" ]; then
        if [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ]; then
            managed=1
            [ -f "$UCI_BACKUP" ] || legacy=1
        elif [ -f "$UCI_BACKUP" ] && cmp -s "$XRAY_UCI" "$UCI_BACKUP"; then
            # The original config may already be restored after an interrupted uninstall.
            :
        elif [ -e "$XRAY_UCI" ]; then
            fail "$XRAY_UCI no longer uses the managed configuration; resolve it before uninstalling"
        fi
    fi

    # Finish deactivation even if the SSH session is interrupted.
    trap '' HUP INT TERM
    if [ "$managed" = 1 ] && [ -x "$XRAY_INIT" ]; then deactivate 1; else deactivate 0; fi
    if [ -f "$UCI_BACKUP" ]; then
        if [ "$managed" = 1 ]; then
            cp -p "$UCI_BACKUP" "$XRAY_UCI.new"
            mv -f "$XRAY_UCI.new" "$XRAY_UCI"
        fi
        if [ "$(cat "$BOOT_BACKUP")" = enabled ] && [ -x "$XRAY_INIT" ]; then
            "$XRAY_INIT" enable
        fi
    elif [ "$legacy" = 1 ]; then
        rm -f "$XRAY_UCI"
        printf '%s\n' 'xray-geo: previous Xray configuration was not recorded; removed the managed configuration' >&2
    fi
    if [ "$#" -gt 0 ]; then
        apk del "$@" || fail 'could not remove tracked packages; rerun uninstall to retry'
    fi
    if [ "$legacy" = 1 ]; then
        printf '%s\n' 'xray-geo: packages from before ownership tracking were kept' >&2
    fi
    rm -f "$ROUTE" "$ROUTE_PAUSED" "$CONFIG" "$MODE" "$STATE/rules.txt"
    rm -f "$PACKAGES" "$PACKAGES.new" "$UCI_BACKUP" "$UCI_BACKUP.new" "$BOOT_BACKUP"
    rmdir "$STATE" 2>/dev/null || :
    rm -f "$COMMAND"
    printf '%s\n' 'xray-geo removed'
}

read_script_version() {
    LC_ALL=C awk '
        /^VERSION=/ {
            count++
            version = substr($0, length("VERSION=") + 1)
        }
        END {
            number = "(0|[1-9][0-9]*)"
            if (count != 1 || version !~ ("^" number "[.]" number "[.]" number "$")) exit 1
            print version
        }
    ' "$1"
}

compare_script_versions() {
    LC_ALL=C awk -v installed="$1" -v available="$2" '
        BEGIN {
            split(installed, current, ".")
            split(available, remote, ".")
            for (i = 1; i <= 3; i++) {
                # Compare digit strings without losing precision on long components.
                if (("v" current[i]) == ("v" remote[i])) continue
                if (length(current[i]) != length(remote[i]))
                    newer = length(remote[i]) > length(current[i])
                else
                    newer = ("v" remote[i]) > ("v" current[i])
                print newer ? "<" : ">"
                exit
            }
            print "="
        }
    '
}

install_script_update() (
    candidate=$1
    version=$2
    [ "$(head -n 1 "$candidate")" = '#!/bin/sh' ] && sh -n "$candidate" ||
        fail 'downloaded file is not a valid shell script'
    [ ! -d "$COMMAND" ] || fail "$COMMAND is a directory"

    # Stage beside the installed script so the final rename is atomic.
    staged=$(mktemp "${COMMAND%/*}/.xray-geo.XXXXXX") || fail 'could not stage the script update'
    trap 'rm -f "$staged"' EXIT
    trap 'exit 1' HUP INT TERM
    cp "$candidate" "$staged" && chmod 755 "$staged" && mv -f "$staged" "$COMMAND" ||
        fail 'could not replace the installed script'
    printf 'Updated xray-geo to %s\n' "$version"
)

script_update() {
    local url=https://raw.githubusercontent.com/ttys83/xray-geo/main/xray-geo.sh
    local candidate=$work/github-script installed available relation result answer

    installed=$(read_script_version "$COMMAND" 2>/dev/null) || installed=$VERSION
    if ! wget -q -T 5 -O "$candidate" "$url" 2>/dev/null ||
       ! available=$(read_script_version "$candidate"); then
        [ "$action" = check ] || fail 'could not get the script version from GitHub'
        printf 'xray-geo: installed %s; GitHub version unavailable\n' "$installed" >&2
        return 0
    fi

    relation=$(compare_script_versions "$installed" "$available")
    case "$relation" in
        '<') result='update available' ;;
        '=') result='up to date' ;;
        '>') result='installed version is newer' ;;
    esac
    printf 'xray-geo: installed %s; GitHub %s; %s\n' "$installed" "$available" "$result"
    [ "$relation" = '<' ] || return 0

    if [ "$action" = check ]; then
        if [ "$profile" = - ] || [ ! -t 0 ] || [ ! -t 2 ]; then
            printf '%s\n' 'Run xray-geo update to install the new version.'
            return 0
        fi
        printf 'Update xray-geo to %s? [y/N] ' "$available" >&2
        IFS= read -r answer || return 0
        case "$answer" in
            y|Y|yes|YES|Yes) ;;
            *) return 0 ;;
        esac
    fi
    install_script_update "$candidate" "$available"
}

geo_package_version() {
    local resolved=$1 package=$2 owner report version
    owner=$(apk info --who-owns "$resolved" 2>/dev/null || :)
    case "$owner" in
        *" is owned by $package-"*)
            version=${owner##* is owned by "$package"-}
            ;;
        *) version= ;;
    esac

    [ -n "$version" ] || return 1
    if ! report=$(apk audit --system "${resolved%/*}/" 2>/dev/null) ||
       printf '%s\n' "$report" | awk -v file="$resolved" '
           $NF == file || "/" $NF == file { changed = 1 }
           END { exit !changed }'; then
        return 1
    fi
    printf '%s\n' "$version"
}

geo_version() {
    local name=$1 file=$2 package=$3 resolved version digest

    if [ ! -s "$file" ]; then
        printf '%s: database missing or empty (%s)\n' "$name" "$file" >&2
        return 1
    fi

    resolved=$(readlink -f "$file")
    if ! version=$(geo_package_version "$resolved" "$package"); then
        digest=$(sha256sum "$file")
        printf '%s: unmanaged or modified database (%s); version unknown; SHA-256 %s\n' \
            "$name" "$resolved" "${digest%% *}"
        return
    fi

    apk_version_report "$name" "$package" "$version"
}

apk_version_report() {
    local name=$1 package=$2 version=$3 comparison relation available result
    if ! apk policy "$package" 2>/dev/null | awk '
        /^    [^[:space:]]/ && $1 != "lib/apk/db/installed" { found = 1 }
        END { exit !found }'; then
        printf '%s: installed %s; repository version unavailable\n' "$name" "$version"
        return 2
    fi

    comparison=$(apk version "$package" 2>/dev/null | awk -v name="$package-$version" '$1 == name { print $2, $3; exit }')
    relation=${comparison%% *}
    available=${comparison#* }
    case "$relation" in
        '<') result='update available' ;;
        '=') result='up to date' ;;
        '>') result='installed version is newer' ;;
        *) printf '%s: installed %s; repository version unavailable\n' "$name" "$version"; return 2 ;;
    esac
    printf '%s: installed %s; repository %s; %s\n' "$name" "$version" "$available" "$result"
}

geo_versions() {
    local geoip geosite geoip_status=0 geosite_status=0
    geoip=$(geo_version GeoIP "$ASSETS/geoip.dat" v2ray-geoip) || geoip_status=$?
    geosite=$(geo_version GeoSite "$ASSETS/geosite.dat" v2ray-geosite) || geosite_status=$?

    # Status 2 means the installed version is known but the repository version is missing.
    if [ "${1:-}" = refresh-if-missing ] && { [ "$geoip_status" = 2 ] || [ "$geosite_status" = 2 ]; }; then
        if ! apk --timeout 15 update >&2; then
            printf '%s\n' 'xray-geo: could not refresh all APK indexes; checking available versions' >&2
        fi
        geo_versions
        return $?
    fi

    if [ -n "$geoip" ]; then printf '%s\n' "$geoip"; fi
    if [ -n "$geosite" ]; then printf '%s\n' "$geosite"; fi
    [ "$geoip_status" != 1 ] && [ "$geosite_status" != 1 ]
}

repair_missing_geodata() {
    [ -s "$ASSETS/geoip.dat" ] || apk fix --reinstall v2ray-geoip
    [ -s "$ASSETS/geosite.dat" ] || apk fix --reinstall v2ray-geosite
    [ -s "$ASSETS/geoip.dat" ] && [ -s "$ASSETS/geosite.dat" ] || fail 'GeoSite or GeoIP database missing'
}

test_xray_config() {
    XRAY_LOCATION_ASSET="$ASSETS" xray run -test -config "$1" > "$work/xray-test.log" 2>&1
}

managed_xray_command() {
    printf '%s\n' /usr/bin/xray run -config "$CONFIG" -format json
}

managed_xray_pid() {
    local service args pid
    service=$(ubus call service list '{"name":"xray"}') || return 1
    [ "$(jsonfilter -s "$service" -e '@.xray.instances.xray.running')" = true ] || return 1
    args=$(jsonfilter -s "$service" -e '@.xray.instances.xray.command[*]') || return 1
    [ "$args" = "$(managed_xray_command)" ] || return 1
    pid=$(jsonfilter -s "$service" -e '@.xray.instances.xray.pid') || return 1
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$pid"
}

read_listener() {
    local protocol
    protocol=$(jsonfilter -i "$CONFIG" -e '@.inbounds[0].protocol') || return 1
    listener_address=$(jsonfilter -i "$CONFIG" -e '@.inbounds[0].listen') || return 1
    listener_port=$(jsonfilter -i "$CONFIG" -e '@.inbounds[0].port') || return 1
    case "$protocol" in
        dokodemo-door) listener_mode=transparent ;;
        socks) listener_mode=proxy ;;
        *) return 1 ;;
    esac
    case "$listener_port" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#listener_port}" -le 5 ] || return 1
    # /proc/net/tcp prints IPv4 addresses in native word order.
    listener_socket=$(awk -v address="$listener_address" -v port="$listener_port" \
        -v byte_order="$(dd if=/proc/$$/exe bs=1 skip=5 count=1 2>/dev/null)" 'BEGIN {
        if (split(address, octet, /\./) != 4 || port < 1 || port > 65535) exit 1
        for (i = 1; i <= 4; i++)
            if (octet[i] !~ /^[0-9]+$/ || octet[i] > 255) exit 1
        if (byte_order == "\001")
            printf "%02X%02X%02X%02X:%04X", octet[4], octet[3], octet[2], octet[1], port
        else
            printf "%02X%02X%02X%02X:%04X", octet[1], octet[2], octet[3], octet[4], port
    }')
}

xray_listening() {
    local pid sockets protocol=${1:-tcp} state=0A
    if [ "$protocol" = udp ]; then state=07; fi
    pid=$(managed_xray_pid) || return 1
    sockets=$(awk -v address="$listener_socket" -v state="$state" \
        '$2 == address && $4 == state { print $10 }' "/proc/net/$protocol") || return 1
    [ -n "$sockets" ] || return 1
    ls -l "/proc/$pid/fd" 2>/dev/null | awk -v sockets="$sockets" '
        BEGIN { split(sockets, inode, "\n"); for (i in inode) expected["socket:[" inode[i] "]"] = 1 }
        $NF in expected { found = 1; exit }
        END { exit !found }'
}

wait_for_xray() {
    local attempt=0 listener_address listener_port listener_mode listener_socket
    read_listener || return 1
    while [ "$attempt" -lt 15 ]; do
        if xray_listening tcp && { [ "$listener_mode" != transparent ] || xray_listening udp; }; then
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 1
    done
    return 1
}

route_device() {
    sed -n "s/^lan_device='\([a-zA-Z0-9_.-][a-zA-Z0-9_.-]*\)'$/\1/p" "$ROUTE"
}

# BEGIN ROUTING
route_priority=90
route_mark=0x40000000
route_table=190
route_protocol=242

route_rules() {
    local output
    output=$(ip -N -4 rule show pref "$route_priority") || return 1
    printf '%s\n' "$output" | awk 'NF {$1=$1; print}'
}

route_routes() {
    local output
    if output=$(LC_ALL=C ip -N -4 route show table "$route_table" 2>&1); then
        printf '%s\n' "$output" | awk 'NF {$1=$1; print}'
    elif [ "$output" = "$(printf 'Error: ipv4: FIB table does not exist.\nDump terminated')" ]; then
        return 0
    else
        printf '%s\n' "$output" >&2
        return 1
    fi
}

route_rule_key() {
    printf '%s: from all fwmark %s/%s iif %s' "$route_priority" "$route_mark" "$route_mark" "$lan_device"
}

route_rule_matches() {
    local line=$1 key suffix=" lookup $route_table"
    key=$(route_rule_key)
    if [ "$2" = owned ]; then suffix="$suffix proto $route_protocol"; fi
    [ "$line" = "$key$suffix" ] || [ "$line" = "$key [detached]$suffix" ]
}

route_entry_matches() {
    local suffix=" dev lo proto $route_protocol scope 254"
    [ "$2" != legacy ] || suffix=" dev lo scope 254"
    [ "$1" = "2 default$suffix" ] || [ "$1" = "2 0.0.0.0/0$suffix" ]
}

route_rule_change() {
    ip -4 rule "$1" pref "$route_priority" iif "$lan_device" \
        fwmark "$route_mark/$route_mark" table "$route_table" protocol "$2"
}

route_entry_change() {
    ip -4 route "$1" local default dev lo table "$route_table" proto "$2" scope host
}

route_ready() {
    local rules routes
    rules=$(route_rules) && routes=$(route_routes) || return 1
    case "$rules" in *' [detached]'*) return 1 ;; esac
    route_rule_matches "$rules" owned && route_entry_matches "$routes" owned
}

route_ensure() {
    local rules routes created_route=0
    rules=$(route_rules) && routes=$(route_routes) || return 1
    if { [ -n "$rules" ] && ! route_rule_matches "$rules" owned; } ||
       { [ -n "$routes" ] && ! route_entry_matches "$routes" owned; }; then
        printf '%s\n' 'xray-geo: policy priority 90 or routing table 190 already in use' >&2
        return 1
    fi
    if [ -z "$routes" ]; then
        route_entry_change add "$route_protocol" || return 1
        created_route=1
    fi
    if [ -z "$rules" ] && ! route_rule_change add "$route_protocol"; then
        if [ "$created_route" = 1 ]; then route_entry_change del "$route_protocol"; fi
        return 1
    fi
    route_ready
}

route_remove_owned() {
    local rules routes line
    rules=$(route_rules) && routes=$(route_routes) || return 1
    while IFS= read -r line; do
        if route_rule_matches "$line" owned; then
            route_rule_change del "$route_protocol" || return 1
        fi
    done <<EOF_RULES
$rules
EOF_RULES
    while IFS= read -r line; do
        if route_entry_matches "$line" owned; then
            route_entry_change del "$route_protocol" || return 1
        fi
    done <<EOF_ROUTES
$routes
EOF_ROUTES
}

route_legacy_preflight() {
    local rules routes
    rules=$(route_rules) && routes=$(route_routes) || return 1
    if { [ -z "$rules" ] && [ -z "$routes" ]; } ||
       { route_rule_matches "$rules" legacy &&
         { [ -z "$routes" ] || route_entry_matches "$routes" legacy; }; }; then
        return 0
    fi
    printf '%s\n' 'xray-geo: cannot attribute existing priority 90 or table 190 entries to the legacy installation' >&2
    return 1
}

route_remove_legacy() {
    local rules routes
    rules=$(route_rules) && routes=$(route_routes) || return 1
    # The untagged route can only be attributed to 1.4.0 with its matching rule.
    if route_rule_matches "$rules" legacy; then
        if route_entry_matches "$routes" legacy; then route_entry_change del 3 || return 1; fi
        route_rule_change del 0
    fi
}

route_restore_legacy() {
    local rules routes created_route=0
    route_legacy_preflight || return 1
    rules=$(route_rules) && routes=$(route_routes) || return 1
    if [ -z "$routes" ]; then
        route_entry_change add 3 || return 1
        created_route=1
    fi
    if [ -z "$rules" ] && ! route_rule_change add 0; then
        if [ "$created_route" = 1 ]; then route_entry_change del 3; fi
        return 1
    fi
}

route_guarded() {
    /usr/sbin/nft list chain inet fw4 "$TPROXY_CHAIN" >/dev/null 2>&1
}

route_close_gate() {
    local tables
    tables=$(/usr/sbin/nft list chains) || return 1
    if printf '%s\n' "$tables" |
       awk -v chain="$TPROXY_CHAIN" '
           $1 == "table" { fw4 = ($2 == "inet" && $3 == "fw4") }
           fw4 && $1 == "chain" && $2 == chain { found = 1 }
           END { exit !found }'; then
        /usr/sbin/nft flush chain inet fw4 "$TPROXY_CHAIN"
    fi
}

tproxy_rule() {
    printf 'meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:%s meta mark set meta mark | %s counter accept\n' \
        "$PORT" "$route_mark"
}

route_open_gate() {
    /usr/sbin/nft -f - <<EOF_NFT
flush chain inet fw4 $TPROXY_CHAIN
add rule inet fw4 $TPROXY_CHAIN $(tproxy_rule)
EOF_NFT
}
# END ROUTING

route_running() {
    local lan_device
    [ -x "$ROUTE" ] || return 1
    lan_device=$(route_device) && [ -n "$lan_device" ] || return 1
    route_ready
}

route_managed() {
    [ -f "$MODE" ] && [ "$(cat "$MODE")" = transparent ] &&
        [ -x "$ROUTE" ] && "$ROUTE" enabled &&
        [ -f "$CONFIG" ] && [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ]
}

route_reconcile() {
    local lan_device listener_address listener_port listener_mode listener_socket state
    lan_device=$(route_device) || return 1
    case "$lan_device" in
        ''|*[!a-zA-Z0-9_.-]*) return 1 ;;
    esac
    if [ "${#lan_device}" -gt 15 ] || [ ! -d "/sys/class/net/$lan_device" ]; then
        route_close_gate || return 1
        printf 'xray-geo: LAN device %s is unavailable (ip: %s)\n' \
            "$lan_device" "$(command -v ip || :)" >&2
        return 1
    fi
    if ! route_ready; then
        route_close_gate && route_ensure || return 1
    fi
    state=$(/usr/sbin/nft -j list chain inet fw4 "$TPROXY_CHAIN") || return 1
    if printf '%s\n' "$state" | jsonfilter -e '@.nftables[*].rule.expr[*].tproxy' >/dev/null; then
        return 0
    fi
    if ! read_listener || [ "$listener_mode" != transparent ] ||
       ! xray_listening tcp || ! xray_listening udp; then
        printf '%s\n' 'xray-geo: waiting for the transparent Xray listeners (TCP and UDP)' >&2
        return 1
    fi
    route_open_gate
}

route_watch() {
    local previous= message
    while :; do
        if message=$("$COMMAND" route-event 2>&1); then
            previous=
        elif [ -n "$message" ] && [ "$message" != "$previous" ]; then
            logger -t xray-geo-route -- "$message"
            previous=$message
        fi
        sleep 5
    done
}

socks_guard_loaded() {
    local rule
    rule=$(sed -n 's/^ *\(iifname != .* tcp dport [0-9][0-9]*\) counter drop$/\1/p' "$FIREWALL") || return 1
    [ -n "$rule" ] || return 1
    /usr/sbin/nft -n list chain inet fw4 xray_geo_socks_input | awk -v rule="$rule" '
        index($0, rule " counter ") && $NF == "drop" { found = 1 }
        END { exit !found }'
}

tproxy_state() {
    local table
    table=$(/usr/sbin/nft -j list table inet fw4) || return 1
    # fw4 can leave the prerouting chain in place after flushing its rules.
    if printf '%s\n' "$table" | jsonfilter \
        -e '@.nftables[@.rule.chain="xray_geo_tproxy"].rule.expr[*].tproxy' >/dev/null ||
       printf '%s\n' "$table" | jsonfilter \
        -e '@.nftables[@.rule.chain="xray_geo_prerouting"].rule.expr[*].tproxy' >/dev/null; then
        printf '%s\n' present
    else
        printf '%s\n' absent
    fi
}

status() {
    local selected listener_address listener_port listener_mode listener_socket tproxy
    selected=$(saved_mode) || exit 1
    if [ ! -x "$XRAY_INIT" ] || ! "$XRAY_INIT" running; then
        printf 'Xray disabled (saved mode: %s)\n' "$selected"
        if [ -f "$FIREWALL" ] || route_running; then fail 'managed firewall or routing remains active'; fi
        return
    fi
    managed_xray_pid >/dev/null || fail 'the running Xray service does not use the managed configuration'
    read_listener || fail 'could not read the managed Xray listener'
    printf 'Xray mode: %s\n' "$listener_mode"
    [ "$listener_mode" = "$selected" ] || fail "the active mode differs from the saved mode ($selected)"
    xray_listening || fail "Xray is not listening on $listener_address:$listener_port"
    tproxy=$(tproxy_state) || fail 'could not inspect LAN interception rules'
    if [ "$listener_mode" = proxy ]; then
        printf 'SOCKS5: %s:%s\n' "$listener_address" "$listener_port"
        socks_guard_loaded || fail 'SOCKS LAN access rule missing'
        if [ "$tproxy" = present ] || route_running; then
            fail 'managed LAN interception remains active'
        fi
    else
        [ "$tproxy" = present ] || fail 'LAN interception rule missing'
        /usr/sbin/nft list chain inet fw4 xray_geo_prerouting || fail 'could not list LAN interception chain'
        route_running || fail 'managed policy routing missing'
        ip -4 rule show pref 90
    fi
}

xray_package_version() {
    local binary owner
    binary=$(command -v xray) && binary=$(readlink -f "$binary") || return 1
    owner=$(apk info --who-owns "$binary" 2>/dev/null) || return 1
    case "$owner" in
        *' is owned by xray-core-'?*) printf '%s\n' "${owner##* is owned by xray-core-}" ;;
        *) return 1 ;;
    esac
}

xray_version() {
    local version
    if ! version=$(xray_package_version); then
        printf '%s\n' 'Xray: executable is not owned by the APK package xray-core'
        return 0
    fi
    apk_version_report Xray xray-core "$version"
}

xray_update() {
    local version managed=0 running=0 listener_address listener_port listener_mode listener_socket
    command -v apk >/dev/null || fail 'this script requires OpenWrt with apk'
    xray_package_version >/dev/null || fail 'the active Xray executable is not managed by the APK package xray-core'
    if [ -f "$CONFIG" ] && [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ]; then
        managed=1
    fi
    if [ -x "$XRAY_INIT" ] && "$XRAY_INIT" running; then
        [ "$managed" = 1 ] && managed_xray_pid >/dev/null ||
            fail 'running Xray is not managed by xray-geo'
        read_listener || fail 'could not read the managed Xray listener'
        if [ "$listener_mode" = proxy ]; then
            socks_guard_loaded || fail 'SOCKS LAN access rule missing'
        fi
        running=1
    fi

    apk --timeout 15 update || fail 'could not refresh all APK indexes'
    apk upgrade xray-core || fail 'could not upgrade xray-core'
    version=$(xray_package_version) || fail 'could not verify the upgraded xray-core package'
    if [ "$managed" = 1 ]; then
        test_xray_config "$CONFIG" ||
            fail 'xray-core updated; configuration validation failed and the service was not restarted'
    fi
    if [ "$running" = 1 ]; then
        "$XRAY_INIT" restart && wait_for_xray ||
            fail 'xray-core updated; Xray did not resume listening after restart'
        printf '%s\n' 'Xray restarted with the installed core'
    fi
    printf 'Xray: installed %s\n' "$version"
}

geo_update() {
    local package file resolved listener_address listener_port listener_mode listener_socket
    command -v apk >/dev/null || fail 'this script requires OpenWrt with apk'
    for package in v2ray-geoip v2ray-geosite; do
        file=$ASSETS/${package#v2ray-}.dat
        if [ -s "$file" ]; then
            resolved=$(readlink -f "$file")
            geo_package_version "$resolved" "$package" >/dev/null || fail "unmanaged or modified database ($file); move it aside before updating"
        fi
    done

    apk --timeout 15 update || fail 'could not refresh all APK indexes'
    install_missing_packages v2ray-geoip v2ray-geosite
    apk upgrade v2ray-geoip v2ray-geosite || fail 'could not upgrade geodata packages'
    repair_missing_geodata

    if [ -f "$CONFIG" ] && [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ]; then
        test_xray_config "$CONFIG" || fail 'geodata packages updated; Xray configuration validation failed and the service was not restarted'
        if [ -x "$XRAY_INIT" ] && "$XRAY_INIT" running; then
            managed_xray_pid >/dev/null || fail 'geodata packages updated; running Xray is not managed by xray-geo'
            read_listener || fail 'geodata packages updated; could not read the managed Xray listener'
            if [ "$listener_mode" = proxy ]; then
                socks_guard_loaded || fail 'geodata packages updated; SOCKS LAN access rule missing'
            fi
            "$XRAY_INIT" restart && wait_for_xray || fail 'geodata packages updated; Xray did not resume listening after restart'
            printf '%s\n' 'Xray restarted with the installed geodata'
        fi
    fi
    geo_versions
}

save() { if [ -f "$1" ]; then cp -p "$1" "$work/$2.old"; fi; }
restore() {
    if [ -f "$work/$2.old" ]; then
        cp -p "$work/$2.old" "$1.new" && mv -f "$1.new" "$1"
    else
        rm -f "$1"
    fi
}
install_file() {
    cp "$1" "$2.new" && chmod "$3" "$2.new" && mv -f "$2.new" "$2"
}

install_firewall() {
    install_file "$work/firewall.new" "$FIREWALL" 644 && fw4 reload || return 1
    if [ "$mode" = proxy ]; then
        socks_guard_loaded && [ "$(tproxy_state)" = absent ]
    else
        route_guarded && [ "$(tproxy_state)" = absent ]
    fi
}

render_firewall() {
    if [ "$mode" = proxy ]; then
        cat <<NFT
chain xray_geo_socks_input {
    type filter hook input priority filter - 1; policy accept;
    iifname != "$lan_device" ip daddr $address tcp dport $port counter drop
}
NFT
    else
        cat <<NFT
chain $TPROXY_CHAIN {
}

chain xray_geo_prerouting {
    type filter hook prerouting priority mangle + 5; policy accept;
    iifname != "$lan_device" return
    meta nfproto != ipv4 return
    fib daddr type local return
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } return
    udp dport 53 return
    tcp dport 53 return
    meta l4proto { tcp, udp } jump $TPROXY_CHAIN
    meta l4proto { tcp, udp } counter drop
}

chain xray_geo_forward_guard {
    type filter hook forward priority filter - 1; policy accept;
    iifname "$lan_device" meta nfproto ipv4 meta mark & $route_mark == $route_mark counter drop
}
NFT
    fi
}

render_route_service() {
    cat <<ROUTE_DEVICE
#!/bin/sh /etc/rc.common
lan_device='$lan_device'
ROUTE_DEVICE
    cat <<'ROUTE_SCRIPT'
START=99
STOP=89
USE_PROCD=1

extra_command unwatch 'Stop the policy routing monitor'

start_service() {
    procd_open_instance
    procd_set_param command /usr/bin/xray-geo route-watch
    procd_set_param respawn 3600 5 5
    procd_set_param term_timeout 2
    procd_close_instance
}

boot() { rc_procd start_service; }
service_started() { /usr/bin/xray-geo route-start; }
stop_service() { :; }
service_stopped() { /usr/bin/xray-geo route-stop; }
unwatch() { procd_kill xray-geo-route; }
ROUTE_SCRIPT
}

render_route_hotplug() {
    cat <<'HOTPLUG_SCRIPT'
#!/bin/sh
# Managed by xray-geo.
[ "${ACTION:-}" = ifup ] && [ "${INTERFACE:-}" = lan ] || return 0
[ -x /usr/bin/xray-geo ] || return 0
if ! message=$(/usr/bin/xray-geo route-event hotplug 2>&1); then
    logger -t xray-geo-route -- "$message"
fi
HOTPLUG_SCRIPT
}

prepare_runtime() {
    render_firewall > "$work/firewall.new" || return 1
    fw4 print > "$work/ruleset" || return 1
    {
        printf '\ntable inet fw4 {\n'
        cat "$work/firewall.new"
        printf '}\n'
        if [ "$mode" = transparent ]; then
            printf 'add rule inet fw4 %s %s\n' "$TPROXY_CHAIN" "$(tproxy_rule)"
        fi
    } >> "$work/ruleset"
    /usr/sbin/nft -c -f "$work/ruleset" || return 1
    if [ "$mode" = transparent ]; then
        if [ -e "$HOTPLUG" ] && ! grep -Fxq '# Managed by xray-geo.' "$HOTPLUG"; then
            printf 'xray-geo: %s is already in use\n' "$HOTPLUG" >&2
            return 1
        fi
        render_route_service > "$work/route.new" &&
            render_route_hotplug > "$work/hotplug.new"
    fi
}

install_route_runtime() {
    # rc.common enable does not remove links created with an older START/STOP.
    if [ -x "$ROUTE" ]; then
        "$ROUTE" disable || return 1
        if route_is_legacy; then route_remove_legacy || return 1; fi
    fi
    install_file "$work/route.new" "$ROUTE" 755 &&
        install_file "$work/hotplug.new" "$HOTPLUG" 644 &&
        "$ROUTE" enable && "$ROUTE" enabled &&
        rm -f "$ROUTE_PAUSED" && "$ROUTE" boot
}

save_runtime() {
    local lan_device rules routes
    route_was_running=0
    route_was_enabled=0
    if [ -x "$ROUTE" ]; then
        if "$ROUTE" enabled; then route_was_enabled=1; fi
        lan_device=$(route_device) && [ -n "$lan_device" ] || return 1
        if route_is_new; then
            if route_ready; then route_was_running=1; fi
        elif route_is_legacy; then
            rules=$(route_rules) && routes=$(route_routes) || return 1
            if route_rule_matches "$rules" legacy && route_entry_matches "$routes" legacy; then
                route_was_running=1
            fi
        else
            return 1
        fi
    fi
    save "$ROUTE" route && save "$HOTPLUG" hotplug &&
        save "$ROUTE_PAUSED" paused && save "$FIREWALL" firewall
}

restore_runtime() {
    local lan_device mode
    restore "$ROUTE" route && restore "$HOTPLUG" hotplug &&
        restore "$ROUTE_PAUSED" paused || return 1
    if [ "$route_was_running" = 1 ]; then
        lan_device=$(route_device) && [ -n "$lan_device" ] || return 1
        if route_is_new; then route_ensure || return 1; else route_restore_legacy || return 1; fi
    fi
    if [ "$route_was_running" = 0 ] && [ -f "$work/firewall.old" ] && route_is_legacy &&
       grep -Fq 'chain xray_geo_prerouting' "$work/firewall.old"; then
        # The old include could intercept without routing. Keep the DROP guard
        # while restoring a legacy installation that had no working route.
        mode=transparent
        lan_device=$(route_device) && [ -n "$lan_device" ] || return 1
        render_firewall > "$work/rollback-firewall" &&
            install_file "$work/rollback-firewall" "$FIREWALL" 644 || return 1
        rollback_guarded=1
    else
        restore "$FIREWALL" firewall || return 1
    fi
    fw4 reload || return 1
    if [ "$route_was_enabled" = 1 ]; then
        "$ROUTE" enable && "$ROUTE" enabled || return 1
        if route_is_new; then "$ROUTE" boot || return 1; fi
    fi
}

rollback_migration() {
    local rollback_guarded=0
    trap '' HUP INT TERM
    if [ "$runtime_changed" = 0 ]; then
        restore "$FIREWALL" firewall && fw4 reload ||
            fail 'migration failed; firewall rollback incomplete'
        fail 'migration failed; previous firewall configuration restored'
    fi
    if route_close_gate && remove_route && restore_runtime; then
        if route_is_new && [ "$route_was_running" = 1 ] && [ ! -e "$ROUTE_PAUSED" ]; then
            route_reconcile || fail 'migration failed; previous runtime restored without active interception'
        fi
        [ "$rollback_guarded" = 0 ] || fail 'migration failed; previous routing service restored with interception blocked'
        fail 'migration failed; previous routing and firewall configuration restored'
    fi
    fail 'migration failed; routing and firewall rollback incomplete'
}

migrate_runtime() {
    local mode=transparent lan_device listener_address listener_port listener_mode listener_socket
    local runtime_changed=0
    [ -x "$ROUTE" ] && [ -f "$FIREWALL" ] && route_managed ||
        fail 'migration requires an enabled transparent installation'
    lan_device=$(route_device) && [ -n "$lan_device" ] &&
        [ "${#lan_device}" -le 15 ] && [ -d "/sys/class/net/$lan_device" ] ||
        fail 'saved LAN device is unavailable'
    read_listener && [ "$listener_mode" = transparent ] &&
        [ "$listener_address" = 127.0.0.1 ] && [ "$listener_port" = "$PORT" ] ||
        fail 'saved Xray configuration does not match the managed transparent listener'
    xray_listening tcp && xray_listening udp ||
        fail 'managed Xray must be listening on TCP and UDP before migration'
    [ ! -e "$ROUTE_PAUSED" ] || fail 'resume policy routing before migrating'
    if route_is_new; then
        route_reconcile || fail 'transparent runtime is already upgraded but is not ready'
        return
    fi
    route_is_legacy || fail 'could not identify the legacy routing service'
    route_legacy_preflight || fail 'could not migrate legacy routing entries'
    prepare_runtime && save_runtime || fail 'could not prepare routing migration'
    trap rollback_migration HUP INT TERM
    install_firewall || rollback_migration
    runtime_changed=1
    install_route_runtime && route_reconcile || rollback_migration
    trap - HUP INT TERM
    printf '%s\n' 'Transparent routing and firewall upgraded'
}

[ "$#" -gt 0 ] || { usage; exit 1; }
action=$1
shift
case "$action" in
    -h|--help) usage; exit ;;
    --version)
        [ "$#" -eq 0 ] || fail '--version takes no arguments'
        printf 'xray-geo %s\n' "$VERSION"
        exit
        ;;
    check|apply|update|migrate|geo-version|geo-update|xray-update|status|show-config|disable|uninstall) ;;
    route-event|route-start|route-stop|route-watch) ;;
    *) usage; exit 1 ;;
esac
rules=$STATE/rules.txt
profile=
lan_device=
mode=
socks_port=
route_source=monitor
if [ "$action" = route-event ] && [ "${1:-}" = hotplug ]; then
    route_source=hotplug
    shift
fi
while [ "$#" -gt 0 ]; do
    [ "$action" = check ] || [ "$action" = apply ] || fail 'unexpected argument'
    [ "$#" -ge 2 ] || fail "missing value for $1"
    case "$1" in
        --rules) rules=$2 ;;
        --profile) profile=$2 ;;
        --lan-device) lan_device=$2 ;;
        --mode)
            case "$2" in transparent|proxy) mode=$2 ;; *) fail 'expected --mode transparent or proxy' ;; esac ;;
        --socks-port)
            case "$2" in ''|*[!0-9]*) fail '--socks-port must be an integer from 1 to 65535' ;; esac
            [ "${#2}" -le 5 ] || fail '--socks-port must be an integer from 1 to 65535'
            socks_port=$(awk -v port="$2" 'BEGIN { if (port < 1 || port > 65535) exit 1; print port + 0 }') ||
                fail '--socks-port must be an integer from 1 to 65535' ;;
        *) fail "unknown option: $1" ;;
    esac
    shift 2
done
[ "$(id -u)" = 0 ] || fail 'run as root'

if [ "$action" = geo-version ]; then
    command -v apk >/dev/null || fail 'this script requires OpenWrt with apk'
    if ! apk --timeout 15 update >&2; then
        printf '%s\n' 'xray-geo: could not refresh all APK indexes; checking cached versions' >&2
        geo_versions || :
        exit 1
    fi
    geo_versions
    exit
fi

if [ "$action" = route-watch ]; then
    route_watch
    exit
fi

lock=/var/lock/xray-geo.lock
mkdir -p /var/lock
if ! mkdir "$lock" 2>/dev/null; then
    [ "$action" != route-event ] || exit 0
    fail "another invocation holds $lock"
fi
work=
trap 'if [ -n "$work" ]; then rm -rf "$work"; fi; rmdir "$lock"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

case "$action" in
    route-event)
        if route_is_new && route_managed && [ ! -e "$ROUTE_PAUSED" ]; then
            if ! route_reconcile; then
                fail "$route_source recovery failed (LAN: $(route_device), ip: $(command -v ip || :))"
            fi
        fi
        exit 0
        ;;
    route-start)
        route_is_new && route_managed || fail 'transparent policy routing is disabled'
        rm -f "$ROUTE_PAUSED"
        route_reconcile
        exit
        ;;
    route-stop)
        route_is_new || fail 'managed routing service missing'
        lan_device=$(route_device) && [ -n "$lan_device" ] || fail 'saved LAN device missing'
        : > "$ROUTE_PAUSED"
        route_close_gate && route_remove_owned
        exit
        ;;
esac

if [ "$action" = status ]; then
    status
    exit
fi

if [ "$action" = show-config ]; then
    managed_xray_pid >/dev/null || fail 'managed Xray service is not running'
    [ -f "$CONFIG" ] && [ -r "$CONFIG" ] || fail "$CONFIG: cannot read the configuration file"
    ucode -S - "$CONFIG" 2>/dev/null <<'UCODE' || fail "$CONFIG: could not format the configuration as JSON"
import { readfile } from 'fs';

printf('%.2J\n', json(readfile(ARGV[0])));
UCODE
    exit
fi

work=$(mktemp -d /tmp/xray-geo.XXXXXX)

if [ "$action" = update ]; then
    script_update
    exit
fi

if [ "$action" = migrate ]; then
    migrate_runtime
    exit
fi

if [ "$action" = uninstall ]; then
    uninstall
    exit
fi

if [ "$action" = xray-update ]; then
    xray_update
    exit
fi

if [ "$action" = geo-update ]; then
    geo_update
    exit
fi

if [ "$action" = disable ]; then
    [ -f "$CONFIG" ] || fail 'no managed Xray configuration found'
    [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ] || fail 'Xray no longer uses the managed configuration'
    trap '' HUP INT TERM
    deactivate 1
    printf '%s\n' 'Managed Xray disabled'
    exit
fi

previous_mode=$(saved_mode) || exit 1
mode=${mode:-$previous_mode}
[ "$mode" = proxy ] || [ -z "$socks_port" ] || fail '--socks-port requires proxy mode'
case "$rules" in
    /*) ;;
    *) rules=$(pwd)/$rules ;;
esac
[ -f "$rules" ] && [ -r "$rules" ] || fail "$rules: cannot read rules file"
case "$profile" in
    -) cat > "$work/link" ;;
    '') [ -f "$CONFIG" ] || fail 'first run requires --profile FILE or --profile -' ;;
    *) [ -r "$profile" ] || fail 'cannot read profile file'; cat "$profile" > "$work/link" ;;
esac
command -v apk >/dev/null || fail 'this script requires OpenWrt with apk'
command -v fw4 >/dev/null || fail 'firewall4 is required'
command -v ucode >/dev/null || fail 'ucode is required'
if [ -z "$lan_device" ]; then
    lan_device=$(ubus call network.interface.lan status | jsonfilter -e '@.l3_device')
fi
case "$lan_device" in
    ''|*[!a-zA-Z0-9_.-]*) fail 'unable to identify the LAN device' ;;
esac
[ "${#lan_device}" -le 15 ] && [ -d "/sys/class/net/$lan_device" ] || fail 'LAN device does not exist'

address=127.0.0.1
port=$PORT
if [ "$mode" = proxy ]; then
    ip_addresses=$(ip -4 addr show dev "$lan_device" scope global) || fail "could not read IPv4 addresses for $lan_device"
    address=$(printf '%s\n' "$ip_addresses" | awk '$1 == "inet" { sub(/\/.*/, "", $2); print $2; exit }')
    [ -n "$address" ] || fail "no LAN IPv4 address on $lan_device"
    if [ -z "$socks_port" ] && [ "$previous_mode" = proxy ]; then
        read_listener && [ "$listener_mode" = proxy ] || fail 'could not read the saved SOCKS listener'
        socks_port=$listener_port
    fi
    port=${socks_port:-$SOCKS_PORT}
fi

set --
command -v xray >/dev/null || set -- "$@" xray-core
[ -s "$ASSETS/geoip.dat" ] || set -- "$@" v2ray-geoip
[ -s "$ASSETS/geosite.dat" ] || set -- "$@" v2ray-geosite
if [ "$mode" = transparent ]; then
    apk info -e ip-full >/dev/null 2>&1 || set -- "$@" ip-full
    apk info -e kmod-nft-tproxy >/dev/null 2>&1 || set -- "$@" kmod-nft-tproxy
fi
if [ "$#" -gt 0 ]; then
    apk update || fail 'could not refresh APK indexes for missing packages'
    install_missing_packages "$@"
fi
# apk add leaves installed packages alone even when a managed asset was deleted.
repair_missing_geodata
[ -x "$XRAY_INIT" ] && [ -f "$XRAY_UCI" ] || fail 'standard OpenWrt Xray service missing'

# Pass credentials via a private file, never via process arguments.
profile_source=${profile:-$CONFIG}
if [ "$profile_source" = - ]; then profile_source='standard input'; fi
ucode -S - "$work/link" "$rules" "$CONFIG" "$port" "$profile_source" "$mode" "$address" > "$work/config.json" <<'UCODE'
import { readfile } from 'fs';

let profile_source = ARGV[4];
function check(condition, message) {
    if (!condition) {
        warn((profile_source ? profile_source + ': ' : '') + message + '\n');
        exit(1);
    }
}

function decode(value) {
    check(!match(replace(value, /%[0-9a-fA-F]{2}/g, ''), /%/), 'invalid percent encoding in profile');
    value = replace(value, /\+/g, ' ');
    value = replace(value, /%([0-9a-fA-F]{2})/g, (all, hex) => chr(int(hex, 16)));
    check(!match(value, /[[:cntrl:]]/), 'control character in profile');
    return value;
}

function make_proxy(link) {
    let match_uri = match(trim(link), /^vless:\/\/([0-9A-Fa-f-]+)@(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9.-]+):([0-9]+)\?([^#[:space:]]+)(#[^\r\n]*)?$/);
    check(match_uri && match(match_uri[1], /^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$/), 'expected a VLESS link with a UUID');
    let port = int(match_uri[3], 10);
    check(port >= 1 && port <= 65535, 'invalid VLESS port');
    let params = {};
    for (let item in split(match_uri[4], '&')) {
        let fields = match(item, /^([a-zA-Z0-9_][a-zA-Z0-9_-]*)=(.*)$/);
        check(fields && !(fields[1] in params), 'invalid or repeated parameter in profile');
        params[fields[1]] = decode(fields[2]);
    }
    check(params.type == 'xhttp', 'only XHTTP profiles are supported');
    check(params.security == 'tls' || params.security == 'reality', 'expected TLS or REALITY');
    check(!params.flow, 'this XHTTP profile must use an empty flow');
    let host = replace(match_uri[2], /[\[\]]/g, '');
    let transport = { path: params.path || '/', mode: params.mode || 'auto' };
    check(match(transport.mode, /^(auto|packet-up|stream-up|stream-one)$/), 'invalid XHTTP mode');
    if (params.host)
        transport.host = params.host;
    if (params.extra) {
        try { transport.extra = json(params.extra); }
        catch (e) { check(false, 'invalid JSON in XHTTP extra'); }
        check(type(transport.extra) == 'object', 'XHTTP extra must be a JSON object');
    }
    let stream = { network: 'xhttp', security: params.security, xhttpSettings: transport };
    if (params.security == 'tls') {
        let tls = { serverName: params.sni || host };
        if (params.alpn)
            tls.alpn = split(params.alpn, ',');
        if (params.fp)
            tls.fingerprint = params.fp;
        if (params.ech)
            tls.echConfigList = params.ech;
        if (params.pcs)
            tls.pinnedPeerCertSha256 = params.pcs;
        if (params.vcn)
            tls.verifyPeerCertByName = params.vcn;
        check(!params.allowInsecure || match(params.allowInsecure, /^(0|false)$/), 'TLS certificate verification is required');
        stream.tlsSettings = tls;
    } else {
        check(params.pbk && params.sni, 'REALITY requires pbk and sni');
        stream.realitySettings = {
            password: params.pbk, serverName: params.sni, fingerprint: params.fp || 'chrome',
            shortId: params.sid || '', spiderX: params.spx || ''
        };
        if (params.pqv)
            stream.realitySettings.mldsa65Verify = params.pqv;
    }
    return {
        protocol: 'vless', streamSettings: stream,
        settings: { vnext: [{ address: host, port,
            users: [{ id: match_uri[1], encryption: params.encryption || 'none' }] }] }
    };
}

function valid_domain(host) {
    return length(host) <= 253 &&
        match(host, /^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$/);
}

function proxy_tag(index) {
    return index == 0 ? 'proxy' : 'proxy-' + (index + 1);
}

let profile_text = readfile(ARGV[0]);
let proxies = [];
if (profile_text != null) {
    let seen_profiles = {};
    let profile_line = 0;
    for (let line in split(profile_text, '\n')) {
        profile_line++;
        let link = trim(line);
        if (!link) continue;
        profile_source = ARGV[4] + ':' + profile_line;
        let proxy = make_proxy(link);
        let signature = sprintf('%J', proxy);
        if (seen_profiles[signature]) continue;
        seen_profiles[signature] = true;
        proxy.tag = proxy_tag(length(proxies));
        push(proxies, proxy);
    }
    profile_source = ARGV[4];
    check(length(proxies), 'expected at least one VLESS link');
} else {
    let saved_outbounds;
    try { saved_outbounds = json(readfile(ARGV[2])).outbounds; }
    catch (e) { check(false, 'unable to read the saved VLESS profile'); }
    check(type(saved_outbounds) == 'array' && length(saved_outbounds) > 1, 'managed VLESS profile missing');
    proxies = slice(saved_outbounds, 1);
    for (let i = 0; i < length(proxies); i++) {
        let proxy = proxies[i];
        check(proxy?.tag == proxy_tag(i) && proxy.protocol == 'vless', 'invalid saved VLESS outbound');
    }
}
profile_source = null;

let rules_file = ARGV[1];
let rules_text = readfile(rules_file);
check(rules_text != null, rules_file + ': cannot read rules file');
let domains = [], addresses = [];
let seen = {};
let line_number = 0;
for (let line in split(rules_text, '\n')) {
    line_number++;
    let rule = trim(replace(line, /#.*/, ''));
    if (!rule) continue;
    let destination = domains;
    if (match(rule, /^geoip:[a-zA-Z0-9_-]+$/)) {
        destination = addresses;
    } else if (!match(rule, /^geosite:[a-zA-Z0-9_-]+(@!?[a-zA-Z0-9_-]+)?$/)) {
        let host = lc(replace(replace(rule, /^domain:/, ''), /\.$/, ''));
        check(valid_domain(host), rules_file + ':' + line_number + ': invalid rule. ' +
              'Use a domain such as example.org or domain:example.org, or a tag such as geosite:youtube or geoip:de. ' +
              'Enter one rule per line, without a URL, port, or wildcard.');
        rule = 'domain:' + host;
    }
    if (seen[rule]) continue;
    seen[rule] = true;
    push(destination, rule);
}
let rules = [];
let routing = { domainStrategy: 'AsIs', rules };
let target = { outboundTag: 'proxy' };
if (length(proxies) > 1) {
    target = { balancerTag: 'proxy-balancer' };
    routing.balancers = [{
        tag: target.balancerTag,
        selector: ['proxy'],
        strategy: { type: 'roundRobin' }
    }];
}
if (length(domains)) push(rules, { type: 'field', domain: domains, ...target });
if (length(addresses)) push(rules, { type: 'field', ip: addresses, ...target });
let inbound = {
    tag: 'lan', listen: ARGV[6], port: int(ARGV[3]),
    sniffing: { enabled: true, destOverride: ['http', 'tls', 'quic'], routeOnly: true }
};
if (ARGV[5] == 'proxy') {
    inbound.protocol = 'socks';
    inbound.settings = { auth: 'noauth', udp: false };
} else {
    inbound.protocol = 'dokodemo-door';
    inbound.settings = { network: 'tcp,udp', followRedirect: true };
    inbound.streamSettings = { sockopt: { tproxy: 'tproxy' } };
}
print(sprintf('%J\n', {
    log: { loglevel: 'warning' },
    inbounds: [inbound],
    outbounds: [{ tag: 'direct', protocol: 'freedom' }, ...proxies],
    routing
}));
UCODE

if ! test_xray_config "$work/config.json"; then
    # Xray may quote credentials in other diagnostics. Extract only a geodata tag.
    bad_tag=$(sed -nE 's/.*illegal (domain|ip) rule: ((geosite|geoip):[a-zA-Z0-9_@!-]+) > common\/geodata:.*/\2/p' "$work/xray-test.log" | head -n 1)
    if [ -n "$bad_tag" ]; then
        line=$(awk -v tag="$bad_tag" '{ sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, ""); if ($0 == tag) { print NR; exit; } }' "$rules")
        fail "$rules${line:+:$line}: tag '$bad_tag' could not be loaded from the installed ${bad_tag%%:*} database"
    fi
    fail "Xray validation failed; check VLESS profile ($profile_source) and routing rules ($rules)"
fi
prepare_runtime || fail 'firewall or routing configuration validation failed'

if [ "$action" = check ]; then
    printf '%s\n' 'Xray profile, geo rules and firewall configuration validated'
    result=0
    if apk --timeout 15 update >&2; then
        geo_versions || result=$?
        xray_version || result=$?
    else
        printf '%s\n' 'xray-geo: could not refresh all APK indexes; checking cached versions' >&2
        geo_versions || :
        xray_version || :
        result=2
    fi
    script_update
    exit "$result"
fi

boot_state=disabled
if "$XRAY_INIT" enabled; then boot_state=enabled; fi
if [ -f "$CONFIG" ]; then
    [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ] || fail 'Xray no longer uses the managed configuration'
else
    [ "$(uci -q get xray.enabled.enabled || :)" = 0 ] && ! "$XRAY_INIT" running || fail 'an existing Xray service is configured; review it before applying'
    [ ! -e "$FIREWALL" ] && [ ! -e "$ROUTE" ] && [ ! -e "$HOTPLUG" ] ||
        fail 'managed firewall or routing path already exists'
    mkdir -p "$STATE"
    printf '%s\n' "$boot_state" > "$BOOT_BACKUP"
    cp -p "$XRAY_UCI" "$UCI_BACKUP.new"
    mv -f "$UCI_BACKUP.new" "$UCI_BACKUP"
fi

if [ "$mode" = transparent ] && [ -f "$FIREWALL" ] && [ -x "$ROUTE" ] &&
   [ "$(route_device)" != "$lan_device" ]; then
    fail 'disable LAN interception before changing the LAN device'
fi
if [ "$mode" = transparent ] && route_is_legacy; then
    route_legacy_preflight || fail 'could not migrate legacy routing entries'
fi

cat > "$work/uci.new" <<UCI
config xray 'enabled'
    option enabled '1'

config xray 'config'
    list conffiles '$CONFIG'
    option datadir '$ASSETS'
    option format 'json'
UCI

was_running=0
if "$XRAY_INIT" running; then
    managed_xray_pid >/dev/null || fail 'the running Xray service does not use the managed configuration'
    read_listener && [ "$listener_mode" = "$previous_mode" ] || fail 'running Xray configuration does not match the saved mode'
    was_running=1
fi
save_runtime || fail 'could not save the previous routing and firewall state'
save "$CONFIG" config
save "$XRAY_UCI" uci
save "$MODE" mode
printf '%s\n' "$mode" > "$work/mode.new"

rollback() {
    local failed=0 rollback_guarded=0
    trap '' HUP INT TERM
    route_close_gate || failed=1
    stop_xray_process || fail 'applying configuration failed; could not stop Xray for rollback'
    remove_route || failed=1
    restore "$XRAY_UCI" uci || failed=1
    restore "$CONFIG" config || failed=1
    restore "$MODE" mode || failed=1
    restore_runtime || failed=1
    if [ "$previous_mode" = proxy ] && { [ "$was_running" = 1 ] || [ -f "$work/firewall.old" ]; }; then
        socks_guard_loaded || failed=1
    fi
    if [ "$failed" = 1 ]; then
        "$XRAY_INIT" disable || :
        fail 'applying configuration failed; rollback incomplete and Xray left stopped'
    fi
    if [ "$boot_state" = enabled ]; then
        "$XRAY_INIT" enable || failed=1
    else
        "$XRAY_INIT" disable || failed=1
    fi
    if [ "$was_running" = 1 ]; then
        "$XRAY_INIT" start && wait_for_xray || failed=1
        if route_is_new && [ "$route_was_running" = 1 ] && [ ! -e "$ROUTE_PAUSED" ]; then
            route_reconcile || failed=1
        fi
    fi
    [ "$failed" = 0 ] || fail 'applying configuration failed; rollback incomplete'
    [ "$rollback_guarded" = 0 ] || fail 'applying configuration failed; previous routing service restored with interception blocked'
    fail 'applying configuration failed; previous files restored'
}

activate() {
    mkdir -p "$STATE" || return 1
    if [ "$previous_mode" = proxy ] || [ "$mode" = proxy ]; then
        stop_xray_process || return 1
    fi
    install_firewall || return 1
    if [ "$mode" = proxy ]; then
        remove_route && rm -f "$ROUTE" || return 1
    fi
    install_file "$work/config.json" "$CONFIG" 600 || return 1
    install_file "$work/uci.new" "$XRAY_UCI" 600 || return 1
    if "$XRAY_INIT" running; then
        "$XRAY_INIT" restart || return 1
    else
        "$XRAY_INIT" start || return 1
    fi
    wait_for_xray && "$XRAY_INIT" enable || return 1
    install_file "$work/mode.new" "$MODE" 600 || return 1
    if [ "$mode" = transparent ]; then
        install_route_runtime && route_reconcile || return 1
    fi
}

trap rollback HUP INT TERM
activate || rollback
trap - HUP INT TERM
if [ "$mode" = proxy ]; then
    printf 'Xray SOCKS5 enabled on %s:%s (%s)\n' "$address" "$port" "$lan_device"
else
    printf 'Xray LAN interception enabled on %s\n' "$lan_device"
fi
