#!/bin/sh
# OpenWrt 25.12 / transparent and SOCKS LAN proxy.
set -eu
umask 077

VERSION=1.5.0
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
TPROXY_CHAIN=xray_geo_safe_tproxy
XRAY_INIT=/etc/init.d/xray
XRAY_UCI=/etc/config/xray
PORT=12347
SOCKS_PORT=1080

SAVED=$STATE/saved.json
ENGINE=$STATE/manager.sh
MANAGER=/etc/init.d/xray-geo
KEEP=/lib/upgrade/keep.d/xray-geo
RC=/etc/rc.d
START_LINK=$RC/S95xray-geo
STOP_LINK=$RC/K10xray-geo
RUN=/var/run/xray-geo
SYSNET=/sys/class/net
DEFAULT_UCI=/etc/xray
fail() { printf '%s\n' "xray-geo: $*" >&2; exit 1; }
log() { logger -t xray-geo -- "$*" 2>/dev/null || :; }
note() { printf 'xray-geo: %s\n' "$*" >&2; case "${action:-}" in tick|hotplug|route-event) :;; *) log "$*";; esac; }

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
    apk --timeout 15 add "$@" || { note 'could not install missing packages'; return 1; }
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
        printf '%s\n' 'Run xray-geo update to install the new version.'
        return 0
    fi
    update_engine "$candidate" "$available"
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
    printf 'meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:%s meta mark set meta mark | %s counter accept comment "xray-geo:v2"\n' \
        "$PORT" "$route_mark"
}

route_open_gate() {
    /usr/sbin/nft -f - <<EOF_NFT
flush chain inet fw4 $TPROXY_CHAIN
add rule inet fw4 $TPROXY_CHAIN $(tproxy_rule)
EOF_NFT
}
# END ROUTING
guard_hook_current() {
    /usr/sbin/nft -j list chain inet fw4 "$1" 2>/dev/null | ucode -S -e '
import { readfile } from "fs";
let t=json(readfile("/dev/stdin")).nftables, count=0, hook=0;
for(let obj in t) {
 let c=obj.chain, r=obj.rule;
 if(c && c.name==ARGV[0] && c.type=="filter" && c.hook==ARGV[1] &&
    c.prio==-1 && c.policy=="accept" && c.comment=="xray-geo:v2") hook++;
 if(r && r.chain==ARGV[0]) {
   if(r.comment!="xray-geo:v2") exit(1);
   count++;
 }
}
exit(count==1 && hook==1 ? 0 : 1);' "$1" "$2" 2>/dev/null
}
socks_guard_loaded() {
    local args
    args=$(awk '$1=="iifname" && $2=="!=" && $4=="ip" && $5=="daddr" && $7=="tcp" && $8=="dport" {gsub(/"/,"",$3);print $3,$6,$9}' "$FIREWALL") || return 1
    set -- $args
    [ "$#" = 3 ] && live_checks ready proxy "$1" "$2" "$3" fail-closed
}

tproxy_state() {
    local table
    table=$(/usr/sbin/nft -j list table inet fw4) || return 1
    # fw4 can leave the prerouting chain in place after flushing its rules.
    if printf '%s\n' "$table" | jsonfilter \
        -e '@.nftables[@.rule.chain="xray_geo_safe_tproxy"].rule.expr[*].tproxy' >/dev/null ||
       printf '%s\n' "$table" | jsonfilter \
        -e '@.nftables[@.rule.chain="xray_geo_tproxy"].rule.expr[*].tproxy' >/dev/null ||
       printf '%s\n' "$table" | jsonfilter \
        -e '@.nftables[@.rule.chain="xray_geo_prerouting"].rule.expr[*].tproxy' >/dev/null; then
        printf '%s\n' present
    else
        printf '%s\n' absent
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


generate_config() {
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

}

# Saved/portable format uses only data, not a tar filesystem or shell variables.
# Names from an archive are never used as filesystem paths.
valid_dev() {
    case "$1" in ''|*[!A-Za-z0-9_.-]*|.|..) return 1;; esac
    [ "${#1}" -le 15 ]
}
regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
present() { [ -e "$1" ] || [ -L "$1" ]; }
file_mode() {
    # Stock OpenWrt does not necessarily ship the stat applet.
    ucode -S -e 'import { stat } from "fs"; let s=stat(ARGV[0]); if(!s || s.type!="file") exit(1); print(sprintf("%o\n",s.mode));' "$1" 2>/dev/null
}
atomic_file() (
    src=$1 dest=$2 perm=$3
    if present "$dest"; then regular "$dest" || return 1; fi
    if cmp -s "$src" "$dest" && [ "$(file_mode "$dest")" = "$perm" ]; then return 0; fi
    stage=$(mktemp "${dest%/*}/.xray-geo.XXXXXX") || return 1
    trap 'rm -f "$stage"' EXIT
    cat "$src" >"$stage" && chmod "$perm" "$stage" && mv -f "$stage" "$dest"
)
digest() { sha256sum | cut -d ' ' -f1; }
bounded() { regular "$1" && [ "$(wc -c <"$1")" -le 2097152 ]; }
bundle_tool() {
    # check, fields, extract, build, toggle or rules; never echo parse errors or secrets.
    ucode -S - "$@" 2>/dev/null <<'BUNDLE'
import { readfile, writefile } from 'fs';
function ok(v) { if (!v) exit(1); }
function text(v) { return type(v) == 'string' && length(v) <= 1048576 && index(v, '\0') < 0; }
function shape(o, allowed) {
    ok(type(o) == 'object');
    for (let k in keys(o)) ok(index(allowed, k) >= 0);
}
function ipv4(s) {
    if (type(s) != 'string' || !match(s, /^([0-9]{1,3}\.){3}[0-9]{1,3}$/)) return false;
    for (let p in split(s, '.')) if (int(p) > 255 || sprintf('%d', int(p)) != p) return false;
    return true;
}
function legacy(s,d) {
    ok(text(s));
    let c=json(s);
    shape(c,['log','inbounds','outbounds','routing']);
    ok(length(c.inbounds)==1 && length(c.outbounds)>1 && type(c.routing.rules)=='array');
    shape(c.log,['loglevel']); ok(c.log.loglevel=='warning');
    let i=c.inbounds[0]; shape(i,['tag','listen','port','protocol','settings','streamSettings','sniffing']);
    ok(i.tag=='lan' && i.listen==d.address && i.port==d.port);
    if (d.mode=='transparent') {
        ok(i.protocol=='dokodemo-door' && i.settings.followRedirect===true &&
           i.settings.network=='tcp,udp' && i.streamSettings.sockopt.tproxy=='tproxy');
        shape(i.settings,['network','followRedirect']); shape(i.streamSettings,['sockopt']);
        shape(i.streamSettings.sockopt,['tproxy']);
    } else {
        ok(i.protocol=='socks' && i.settings.auth=='noauth' && i.settings.udp===false);
        shape(i.settings,['auth','udp']); ok(!i.streamSettings);
    }
    shape(i.sniffing,['enabled','destOverride','routeOnly']);
    let out=c.outbounds[0]; shape(out,['tag','protocol']); ok(out.tag=='direct' && out.protocol=='freedom');
    for (let n=1;n<length(c.outbounds);n++) {
        out=c.outbounds[n]; shape(out,['tag','protocol','settings','streamSettings']);
        ok(out.tag==(n==1?'proxy':'proxy-'+n) && out.protocol=='vless');
        shape(out.settings,['vnext']); ok(length(out.settings.vnext)==1);
        let v=out.settings.vnext[0]; shape(v,['address','port','users']); ok(length(v.users)==1);
        shape(v.users[0],['id','encryption']); ok(type(v.users[0].id)=='string' && type(v.address)=='string');
        let st=out.streamSettings; shape(st,['network','security','xhttpSettings','tlsSettings','realitySettings']);
        ok(st.network=='xhttp' && (st.security=='tls'||st.security=='reality'));
        shape(st.xhttpSettings,['path','mode','host','extra']);
        if (st.tlsSettings) shape(st.tlsSettings,['serverName','alpn','fingerprint','echConfigList','pinnedPeerCertSha256','verifyPeerCertByName']);
        if (st.realitySettings) shape(st.realitySettings,['serverName','fingerprint','password','publicKey','shortId','spiderX','mldsa65Verify']);
    }
    shape(c.routing,['domainStrategy','rules','balancers']);
    ok(c.routing.domainStrategy=='AsIs');
    for(let r in c.routing.rules) {
        shape(r,['type','domain','ip','outboundTag','balancerTag']);
        ok(r.type=='field' && (r.outboundTag=='proxy'||r.balancerTag=='proxy-balancer'));
    }
    return c;
}
let op=ARGV[0], path=ARGV[1], fields=['format','version','mode','enabled','device','policy','address','port','profile','rules','legacy'];
let d;
if(op=='build') {
    d={format:'xray-geo/config',version:2,enabled:ARGV[2]=='enabled',mode:ARGV[3],device:ARGV[4],
       policy:ARGV[5],address:ARGV[6],port:int(ARGV[7]),rules:readfile(ARGV[8]),profile:readfile(ARGV[9]),legacy:null};
    if(d.profile==null) d.legacy=readfile(ARGV[10]);
} else {
    let source=readfile(path); ok(text(source) || (type(source)=='string' && length(source)<=2097152));
    // The envelope is flat. Detect duplicate fields before the JSON parser can collapse them.
    let rest=trim(source), seen={}; ok(substr(rest,0,1)=='{'); rest=ltrim(substr(rest,1));
    while(substr(rest,0,1)!='}') {
        let m=match(rest,/^"([a-z]+)"[[:space:]]*:[[:space:]]*("(\\.|[^"\\])*"|true|false|null|[0-9]+)[[:space:]]*/);
        ok(m && !seen[m[1]]); seen[m[1]]=true;
        rest=ltrim(substr(rest,length(m[0]))); if (substr(rest,0,1)=='}') break;
        ok(substr(rest,0,1)==','); rest=ltrim(substr(rest,1)); ok(substr(rest,0,1)!='}');
    }
    ok(trim(rest)=='}');
    d=json(source); shape(d,fields);
    // v1 interchange: only canonical legacy JSON; fail-closed was the sole historical policy.
    if(d.version==1) { ok(d.profile==null && d.legacy!=null && (!('policy' in d)||d.policy=='fail-closed'));
        d.version=2; d.policy='fail-closed'; d.profile=null; }
    if(op=='toggle') d.enabled=ARGV[2]=='enabled';
}
for(let key in fields) ok(key in d);
ok(d.format=='xray-geo/config' && d.version===2 && type(d.enabled)=='bool');
ok(d.mode=='proxy'||d.mode=='transparent'); ok(d.policy=='fail-closed'||d.policy=='fail-open');
ok(type(d.device)=='string' && match(d.device,/^[A-Za-z0-9_.-]{1,15}$/) && d.device!='.' && d.device!='..');
ok(ipv4(d.address) && type(d.port)=='int' && d.port>=1 && d.port<=65535);
if(d.mode=='transparent') ok(d.address=='127.0.0.1' && d.port==12347);
else ok(d.address!='0.0.0.0' && d.address!='255.255.255.255');
ok(text(d.rules) && (d.profile==null)!=(d.legacy==null));
if(d.profile!=null) ok(text(d.profile) && match(d.profile,/(^|\n)[[:space:]]*vless:\/\//));
else legacy(d.legacy,d);
if(op=='fields') printf('%s|%s|%s|%s|%s|%d\n',d.enabled?'enabled':'disabled',d.mode,d.device,d.policy,d.address,d.port);
else if(op=='extract') {
    let dir=ARGV[2]; ok(writefile(dir+'/rules',d.rules)==length(d.rules));
    if(d.profile!=null) ok(writefile(dir+'/link',d.profile)==length(d.profile));
    else ok(writefile(dir+'/legacy',d.legacy)==length(d.legacy));
}
else if(op=='build'||op=='toggle'||op=='normalize') print(sprintf('%J\n',d));
else if(op!='check') exit(1);
BUNDLE
}
load_bundle() {
    local summary
    bounded "$1" && summary=$(bundle_tool fields "$1") || return 1
    IFS='|' read -r desired mode lan_device failure_policy address port <<FIELDS
$summary
FIELDS
}
make_bundle() {
    bundle_tool build - "$desired" "$mode" "$lan_device" "$failure_policy" "$address" "$port" \
        "$rules" "$work/link" "$work/config.json" >"$work/new.bundle" &&
        bounded "$work/new.bundle" && bundle_tool check "$work/new.bundle"
}
portable_backup() {
    local input=$SAVED dest=$1
    [ ! -e "$dest" ] && [ ! -L "$dest" ] || fail 'backup destination exists; choose a new file'
    [ -s "$input" ] || { legacy_bundle || fail 'no attributable configuration to back up'; input=$work/new.bundle; }
    bounded "$input" && bundle_tool check "$input" || fail 'invalid saved configuration; backup refused'
    # Hard link with noclobber semantics: a symlink introduced concurrently is never followed.
    local temp
    case "$dest" in /*) ;; *) dest=$PWD/$dest;; esac
    temp=$(mktemp "${dest%/*}/.xray-geo-backup.XXXXXX") || return 1
    if cat "$input" >"$temp" && chmod 600 "$temp" && ln "$temp" "$dest"; then
        rm -f "$temp"; printf 'Portable configuration saved (0600; contains secrets).\n'
    else rm -f "$temp"; fail 'backup was not saved'; fi
}
render_uci() {
    cat <<UCI
config xray 'enabled'
    option enabled '$1'

config xray 'config'
    list conffiles '$CONFIG'
    option datadir '$ASSETS'
    option format 'json'
UCI
}
classify_uci() {
    local current stock own flag
    if ! present "$XRAY_UCI"; then printf 'absent\n'; return; fi
    if ! regular "$XRAY_UCI" || ! command -v uci >/dev/null ||
       [ -n "$(uci -q changes xray 2>/dev/null || :)" ]; then printf 'foreign\n'; return; fi
    current=$(uci -q show xray 2>/dev/null | LC_ALL=C sort) || { printf 'foreign\n'; return; }
    stock=$(printf '%s\n' "xray.enabled=xray" "xray.enabled.enabled='0'" "xray.config=xray" \
        "xray.config.confdir='$DEFAULT_UCI'" "xray.config.conffiles='$DEFAULT_UCI/config.json'" \
        "xray.config.datadir='$ASSETS'" "xray.config.format='json'" | LC_ALL=C sort)
    if [ "$current" = "$stock" ]; then
        for flag in "$DEFAULT_UCI"/*.json; do
            if present "$flag"; then printf 'foreign\n'; return; fi
        done
        printf 'stock\n'; return
    fi
    for flag in 0 1; do
        own=$(printf '%s\n' "xray.enabled=xray" "xray.enabled.enabled='$flag'" "xray.config=xray" \
            "xray.config.conffiles='$CONFIG'" "xray.config.datadir='$ASSETS'" "xray.config.format='json'" | LC_ALL=C sort)
        if [ "$current" = "$own" ]; then printf 'managed\n'; return; fi
    done
    printf 'foreign\n'
}


render_keep() {
    printf '%s\n' '# Managed by xray-geo v2.' "$STATE/" "$COMMAND" "$MANAGER" "$ROUTE" \
        "$HOTPLUG" "$FIREWALL" "$XRAY_UCI" "$KEEP" "$START_LINK" "$STOP_LINK"
}
render_manager() {
    cat <<'SCRIPT'
#!/bin/sh /etc/rc.common
# Managed by xray-geo v2.
START=95
STOP=10
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command /etc/xray-geo/manager.sh supervise
    procd_set_param respawn 3600 5 5
    procd_set_param term_timeout 2
    procd_close_instance
}
SCRIPT
}
render_route_service() {
    cat <<ROUTE_SCRIPT
#!/bin/sh /etc/rc.common
# Managed by xray-geo v2; compatibility control only (no second monitor).
lan_device='$lan_device'
start() { /etc/xray-geo/manager.sh route-start; }
stop() { /etc/xray-geo/manager.sh route-stop; }
ROUTE_SCRIPT
}
render_route_hotplug() {
    cat <<'HOTPLUG'
#!/bin/sh
# Managed by xray-geo v2.
case "${ACTION:-}" in ifup|ifupdate|ifdown) ;; *) return 0;; esac
# A custom device may belong to a logical interface not called "lan".
# The reconciler checks the actual saved device, intent and current sockets.
[ -x /etc/xray-geo/manager.sh ] || return 0
/etc/xray-geo/manager.sh hotplug >/dev/null 2>&1 &
HOTPLUG
}
route_device() { sed -n "s/^lan_device='\([a-zA-Z0-9_.-][a-zA-Z0-9_.-]*\)'$/\1/p" "$ROUTE"; }
norm_fw() {
    sed -E 's/iifname (!= )?"[A-Za-z0-9_.-]{1,15}"/iifname \1"DEVICE"/g;
            s/ip daddr [0-9.]+ tcp dport [0-9]+/ip daddr ADDRESS tcp dport PORT/g'
}
known_firewall() (
    regular "$FIREWALL" || return 1
    sum=$(norm_fw <"$FIREWALL" | digest)
    case "$sum" in 266e27670144ae27e9f9ab4daf7bd6518694e86670b2e113caca171b7d36920d|8e121edbb2d5d48773e6a6a707367ecc93a1b0d00ca832cf114ddc3c81ed18a2|e0a6d46f64981f3fd6937c42cc37b8c5b92a3f187c100e4f92919fadd22c6b25) return 0;; esac
    lan_device=DEVICE; address=192.0.2.1; port=1080
    for mode in transparent proxy; do
        for failure_policy in fail-open fail-closed; do
            [ "$sum" != "$(render_firewall | norm_fw | digest)" ] || return 0
            # Exact previous templates (both prior v2 hook variants), for
            # migration and rollback only. Never redeclare an existing hook.
            [ "$sum" != "$(render_firewall | sed 's/xray_geo_safe_/xray_geo_/g' | norm_fw | digest)" ] || return 0
            [ "$sum" != "$(render_firewall | sed -e 's/xray_geo_safe_/xray_geo_/g' -e 's/hook postrouting priority filter - 1/hook forward priority filter - 1/' -e 's/hook prerouting priority filter - 1/hook input priority filter - 1/' | norm_fw | digest)" ] || return 0
        done
    done
    return 1
)
route_kind() {
    local sum dev
    if ! present "$ROUTE"; then printf 'absent\n'; return; fi
    if regular "$ROUTE"; then
        dev=$(route_device); if valid_dev "$dev"; then
            sum=$(sed -E "s/^lan_device='[A-Za-z0-9_.-]+'$/lan_device='DEVICE'/" "$ROUTE" | digest)
            case "$sum" in
                3374d2aa0cf5babb82c4d29163bbcce0c47cd8f538279a4099866e3d400b624f|a23e7e38573a0b8bd24b0cb37e2beb1c7e12440ca9d039dfc41aef7a54e529c3|c13041a3745c072dd104a54f5fd90d4f4e82a286ba9682dc521569421796571c)
                    if grep -Fqx 'START=18' "$ROUTE"; then printf 'legacy\n'; else printf 'v14\n'; fi
                    return;;
            esac
            if (lan_device=$dev; render_route_service) | cmp -s - "$ROUTE"; then printf 'v2\n'; return; fi
        fi
    fi
    printf 'foreign\n'
}
known_hot() {
    regular "$HOTPLUG" || return 1
    case "$(digest <"$HOTPLUG")" in 74792742763807b6408b0cc913c9f50676638a71a2271c2e8c481c17ae593a1f) return 0;; esac
    render_route_hotplug | cmp -s - "$HOTPLUG"
}
known_cli() {
    regular "$1" || return 1
    if [ -f "$0" ] && cmp -s "$0" "$1"; then return 0; fi
    local sum
    sum=$(digest <"$1")
    case "$sum" in 049ee8f4d0260e34615064bb674fef0106d1fbe1af28cc9029b3ce6dc2e99215|079086129b2841d5b31a5945760bcee41736f2bf6fbc0bad73192401af065de2|0ba80fcb664d0260d721cc67bd95867c2da74ab4eb7d2d05d0b59a12c6589d71|0efce13eb2b5e930406053c514dd9eeb048924249d433fea99e73aa48026622f|2b110d7bbf0ba9cb045ccecd7c62f8d32ca36385f619c345f2ca1f851631cb97|2d0edf06e52435bfe21b86d43192e220df55499a38f9a813bc763be19a0b6e57|5b92077c2a6869995267d66e3739f95e5a76734987730f49ab96416d06344cd0|5c26dae6017e1bf9f88429f7734216a52223453376257c0ec2f003243a6c03df|6ef7effa46b744d44ab71a3a77cb53adc613a4dc48dea139d4d3fc4914c91f57|b1c92dd5609e7c17d293be63e4e539f34658e8171dbdd75f818a607522827604|b82a5817a50c3aba459ec6b8406b965ae9c8f97056b4af3afc16c2dc2a72e30d|c5c6d0ca48f2006f76c8219cac371fc82f8c10a2f9a08e46270d25c3fa81a78f|d624e9d1e2e33edc25d4a0cc215406d6d02363d2b264a361ff69a6e125e36c34|ddc1c55935fda4f6c4ffb6a9b4e5a3d6ec7de59349045e1978c6f2581c39f38f|df2811ef064dd985f6574d69000346429509e5e27ee166c20737dad0c9a75d43|e6dd9f8eae0f344d9acbe461ba745c917a838cbd318abb7af7de00d7950a2a20|79ddaa7e4b30d3fcb8207f9a87a4693f314d5a139fa5db643891bea9142fed0f|fe54529cf13cca06c3c70fbd5f633cd87de13e0d950434a96542807794d658c6) return 0;; esac
    if regular "$STATE/.update/candidate.sha256" && [ "$sum" = "$(cat "$STATE/.update/candidate.sha256")" ]; then return 0; fi
    regular "$STATE/engine.sha256" && [ "$sum" = "$(cat "$STATE/engine.sha256")" ]
}
badpath() { printf 'configuration conflict: %s (%s); move aside the foreign item after review; run doctor\n' "$1" "$2" >&2; return 1; }
path_checks() {
    local f
    if present "$STATE"; then [ -d "$STATE" ] && [ ! -L "$STATE" ] || { badpath "$STATE" 'not a private directory'; return 1; }; fi
    for f in "$SAVED" "$CONFIG" "$STATE/rules.txt" "$MODE" "$UCI_BACKUP" "$BOOT_BACKUP" "$PACKAGES" "$STATE/engine.sha256"; do
        ! present "$f" || regular "$f" || { badpath "$f" 'not a regular file'; return 1; }
    done
    ! present "$FIREWALL" || known_firewall || { badpath "$FIREWALL" 'not an exact xray-geo template'; return 1; }
    [ "$(route_kind)" != foreign ] || { badpath "$ROUTE" 'unknown script'; return 1; }
    ! present "$HOTPLUG" || known_hot || { badpath "$HOTPLUG" 'unknown hotplug handler'; return 1; }
    ! present "$MANAGER" || { regular "$MANAGER" && render_manager | cmp -s - "$MANAGER"; } || { badpath "$MANAGER" 'unknown init script'; return 1; }
    ! present "$KEEP" || { regular "$KEEP" && render_keep | cmp -s - "$KEEP"; } || { badpath "$KEEP" 'not this keep list'; return 1; }
    ! present "$ENGINE" || known_cli "$ENGINE" || { badpath "$ENGINE" 'unverified executable'; return 1; }
    if present "$COMMAND"; then
        known_cli "$COMMAND" || { [ -L "$COMMAND" ] && [ "$(readlink "$COMMAND")" = "$ENGINE" ]; } ||
            { badpath "$COMMAND" 'not the registered program'; return 1; }
    fi
    for f in "$RC"/[SK][0-9][0-9]xray-geo "$RC"/[SK][0-9][0-9]xray-geo-route; do
        present "$f" || continue
        [ -L "$f" ] && [ "$(readlink "$f")" = "../init.d/${f##*/???}" ] ||
            { badpath "$f" 'foreign rc.d entry'; return 1; }
    done
}
# Inspect only our namespace. Never print table JSON (other apps' rules can contain private addresses).
legacy_fw_evidence() {
    local f=$1
    regular "$f" && (FIREWALL=$f; known_firewall) &&
       grep -Eq '^chain xray_geo_(tproxy|prerouting|forward_guard|socks_input) \{$' "$f" &&
       { [ "$(classify_uci)" = managed ] ||
         (load_bundle "$SAVED" 2>/dev/null && grep -Fq "iifname != \"$lan_device\"" "$f") ||
         { [ -n "${restore_evidence:-}" ] && (load_bundle "$restore_evidence" && grep -Fq "iifname != \"$lan_device\"" "$f"); }; }
}
live_checks() {
    local table legacy=0 rc
    if [ ! -x /usr/sbin/nft ]; then
        case "${1:-check}" in check|oldgate|oldstatic) return 0;; *) return 1;; esac
    fi
    table=$(/usr/sbin/nft -j list table inet fw4 2>/dev/null) || {
        table=$(/usr/sbin/nft list tables 2>/dev/null) || return 1
        ! printf '%s\n' "$table" | grep -Fxq 'table inet fw4' || return 1
        case "${1:-check}" in check|oldgate|oldstatic|inactive) return 0;; *) return 1;; esac
    }
    # A failed previous migration may have committed the new disk include
    # while the old live rules remain. The validated private journal retains
    # the exact old include (transaction_paths entry 11).
    if legacy_fw_evidence "$FIREWALL" || legacy_fw_evidence "$RUN/legacy-firewall.nft" ||
       { [ -d "$STATE/.update" ] && [ ! -L "$STATE/.update" ] &&
         regular "$STATE/.update/format" && [ "$(cat "$STATE/.update/format")" = xray-geo-update-v2 ] &&
         regular "$STATE/.update/candidate.sha256" &&
         grep -Eq '^[0-9a-f]{64}$' "$STATE/.update/candidate.sha256" &&
         legacy_fw_evidence "$STATE/.update/11.file"; }; then legacy=1; fi
    printf '%s\n' "$table" | ucode -S -e '
import { readfile } from "fs";
let table=json(readfile("/dev/stdin")).nftables, old=ARGV[0]=="1", kinds={}, body={};
let oldNames=["xray_geo_tproxy","xray_geo_prerouting","xray_geo_forward_guard","xray_geo_socks_input"];
let active=["xray_geo_safe_tproxy","xray_geo_safe_prerouting","xray_geo_safe_forward_guard","xray_geo_safe_socks_input"];
let names=[...oldNames,...active];
let chains={}, injected={}, guardrows={}, allrows={}, operation=ARGV[1]||"check";
function same(a,b) {
 if(type(a)!=type(b)) return false;
 if(type(a)=="object") {
   if(length(keys(a))!=length(keys(b))) return false;
   for(let k in keys(a)) if(index(keys(b),k)<0 || !same(a[k],b[k])) return false;
   return true;
 }
 if(type(a)=="array") {
   if(length(a)!=length(b)) return false;
   for(let i=0;i<length(a);i++) if(!same(a[i],b[i])) return false;
   return true;
 }
 return a==b;
}
function meta(key) { return {meta:{key:key}}; }
function comparison(left,op,right) { return {match:{left:left,op:op,right:right}}; }
function counter(e) {
 let c=e.counter;
 return type(c)=="object" && length(keys(e))==1 && length(keys(c))==2 &&
   index(keys(c),"packets")>=0 && index(keys(c),"bytes")>=0 && c.packets>=0 && c.bytes>=0;
}
function netbirdAccept(r,c) {
 if(!c || c.type!="filter" || c.prio!=-1 || c.policy!="accept" || r.comment) return "";
 if(c.name=="xray_geo_forward_guard" && c.hook!="forward") return "";
 if(c.name=="xray_geo_socks_input" && c.hook!="input") return "";
 if(c.name!="xray_geo_forward_guard" && c.name!="xray_geo_socks_input") return "";
 let e=r.expr;
 if(length(e)==3 && same(e[0],comparison(meta("iifname"),"==","wt0")) &&
    counter(e[1]) && same(e[2],{accept:null})) return "iif";
 if(c.name=="xray_geo_forward_guard" && length(e)==4 &&
    same(e[0],comparison(meta("oifname"),"==","wt0")) &&
    (same(e[1],comparison({ct:{key:"state"}},"in",["established","related"])) ||
     same(e[1],comparison({ct:{key:"state"}},"in",["related","established"]))) &&
    counter(e[2]) && same(e[3],{accept:null})) return "oif";
 return "";
}
function nfProtoMatches(e,key,op,value,number) {
 return same(e,comparison(meta(key),op,value)) || same(e,comparison(meta(key),op,number));
}
function ownGuard(r,c) {
 if(!r || !c || type(r.expr)!="array" || length(r.expr)!=5) return false;
 let e=r.expr, d=e[0].match ? e[0].match.right : null;
 if(type(d)!="string" || !match(d,/^[A-Za-z0-9_.-]{1,15}$/)) return false;
 if(!counter(e[3]) || !same(e[4],{drop:null})) return false;
 if(c.name=="xray_geo_forward_guard" || c.name=="xray_geo_safe_forward_guard")
     return same(e[0],comparison(meta("iifname"),"==",d)) &&
       nfProtoMatches(e[1],"nfproto","==","ipv4",2) &&
       same(e[2],comparison({"&":[meta("mark"),1073741824]},"==",1073741824));
 let addr=e[1].match ? e[1].match.right : null, port=e[2].match ? e[2].match.right : null;
 return type(addr)=="string" && type(port)=="int" && port>0 && port<=65535 &&
   same(e[0],comparison(meta("iifname"),"!=",d)) &&
   same(e[1],comparison({payload:{protocol:"ip",field:"daddr"}},"==",addr)) &&
   same(e[2],comparison({payload:{protocol:"tcp",field:"dport"}},"==",port));
}
function l4pair(e) {
 return same(e,comparison(meta("l4proto"),"==",{set:["tcp","udp"]})) ||
   same(e,comparison(meta("l4proto"),"==",{set:["udp","tcp"]})) ||
   same(e,comparison(meta("l4proto"),"==",{set:[6,17]})) ||
   same(e,comparison(meta("l4proto"),"==",{set:[17,6]}));
}
function prefixset(e) {
 let r=e.match, prefixes=[["0.0.0.0",8],["10.0.0.0",8],["100.64.0.0",10],["127.0.0.0",8],
   ["169.254.0.0",16],["172.16.0.0",12],["192.168.0.0",16],["224.0.0.0",3]];
 if(!r || r.op!="==" || !same(r.left,{payload:{protocol:"ip",field:"daddr"}}) ||
    !r.right || type(r.right.set)!="array" || length(r.right.set)!=length(prefixes)) return false;
 for(let p in prefixes) {
   let count=0;
   for(let x in r.right.set) if(same(x,{prefix:{addr:p[0],len:p[1]}})) count++;
   if(count!=1) return false;
 }
 return true;
}
function readyChain(n,h,p) {
 let c=chains[n];
 return c && c.comment=="xray-geo:v2" && c.type=="filter" && c.hook==h && c.prio==p && c.policy=="accept";
}
function readyRule(r) { return r && r.comment=="xray-geo:v2" && type(r.expr)=="array"; }
function reference(v,n) {
 if(type(v)=="object") {
   for(let k in keys(v)) {
     if((k=="jump" || k=="goto") && v[k] && v[k].target==n) return true;
     if(reference(v[k],n)) return true;
   }
 } else if(type(v)=="array") for(let x in v) if(reference(x,n)) return true;
 return false;
}
function gateRule(r) {
 if(!r || type(r.expr)!="array" || length(r.expr)!=5) return false;
 let e=r.expr;
 return l4pair(e[0]) &&
   same(e[1],{tproxy:{family:"ip",addr:"127.0.0.1",port:12347}}) &&
   same(e[2],{mangle:{key:meta("mark"),value:{"|":[meta("mark"),1073741824]}}}) &&
   counter(e[3]) && same(e[4],{accept:null});
}
function isOwnComment(o) { return !o.comment || o.comment=="xray-geo:v2"; }
function oldChainShape(c) {
 if(!c || !isOwnComment(c)) return false;
 if(c.name=="xray_geo_tproxy") return !c.hook && !c.type;
 if(c.type!="filter" || c.policy!="accept") return false;
 if(c.name=="xray_geo_prerouting") return c.hook=="prerouting" && c.prio==-145;
 if(c.prio!=-1) return false;
 return c.name=="xray_geo_forward_guard" ? (c.hook=="forward" || c.hook=="postrouting") :
        c.name=="xray_geo_socks_input" && (c.hook=="input" || c.hook=="prerouting");
}
function preProgram(pre,d,target,policy,allowStatic) {
 if(length(pre)!=8 || type(d)!="string") return false;
 let e0=pre[0].expr,e1=pre[1].expr,e2=pre[2].expr,e3=pre[3].expr,e4=pre[4].expr,e5=pre[5].expr,e6=pre[6].expr,e7=pre[7].expr;
 let v=policy=="fail-open"?{return:null}:{drop:null};
 return same(e0,[comparison(meta("iifname"),"!=",d),{return:null}]) &&
   length(e1)==2 && nfProtoMatches(e1[0],"nfproto","!=","ipv4",2) && same(e1[1],{return:null}) &&
   same(e2,[comparison({fib:{result:"type",flags:["daddr"]}},"==","local"),{return:null}]) &&
   length(e3)==2 && prefixset(e3[0]) && same(e3[1],{return:null}) &&
   same(e4,[comparison({payload:{protocol:"udp",field:"dport"}},"==",53),{return:null}]) &&
   same(e5,[comparison({payload:{protocol:"tcp",field:"dport"}},"==",53),{return:null}]) &&
   ((length(e6)==2 && l4pair(e6[0]) && same(e6[1],{jump:{target:target}})) || (allowStatic && gateRule(pre[6]))) &&
   length(e7)==3 && l4pair(e7[0]) && counter(e7[1]) && same(e7[2],v);
}
function legacyChain(n) {
 let c=chains[n], rows=allrows[n]||[], ours=guardrows[n]||[];
 if(!c) return length(rows)==0;
 if(!oldChainShape(c)) return false;
 // Empty old chain objects survive "flush table". They are inert and
 // deliberately not deleted. The same applies to exact NetBird accepts
 // inserted into those old external hooks after the reload.
 if(length(ours)==0) return true;
 // Active old unmarked rules require the exact historical include
 // (current, interrupted-update journal, or verified volatile copy).
 let proven=old || c.comment=="xray-geo:v2";
 if(!proven) {
   proven=true; for(let r in ours) if(r.comment!="xray-geo:v2") proven=false;
 }
 if(!proven) return false;
 for(let r in ours) if(!isOwnComment(r)) return false;
 if(n=="xray_geo_tproxy") return length(ours)==1 && gateRule(ours[0]);
 if(n=="xray_geo_prerouting") {
   let d=ours[0].expr[0].match?.right;
   return preProgram(ours,d,"xray_geo_tproxy","fail-closed",old) ||
          preProgram(ours,d,"xray_geo_tproxy","fail-open",false);
 }
 return length(ours)==1 && ownGuard(ours[0],c);
}
function ready(mode,d,a,port,policy) {
 for(let n in oldNames) if(length(guardrows[n]||[])) return false;
 if(mode=="proxy") {
   let n="xray_geo_safe_socks_input", rows=allrows[n];
   for(let other in active) if(other!=n && length(allrows[other]||[])) return false;
   if(!readyChain(n,"prerouting",-1) || length(rows)!=1 || !readyRule(rows[0]) || !ownGuard(rows[0],chains[n])) return false;
   let e=rows[0].expr;
   return e[0].match.right==d && e[1].match.right==a && e[2].match.right==int(port);
 }
 let n="xray_geo_safe_forward_guard", p="xray_geo_safe_prerouting", rows=allrows[n], pre=allrows[p], gate=chains["xray_geo_safe_tproxy"];
 if(length(allrows["xray_geo_safe_socks_input"]||[])) return false;
 let gateRows=allrows["xray_geo_safe_tproxy"]||[];
 if(length(gateRows)>1 || (length(gateRows)==1 && !gateRule(gateRows[0]))) return false;
 if(mode!="transparent" || !readyChain(n,"postrouting",-1) || length(rows)!=1 ||
    !readyRule(rows[0]) || !ownGuard(rows[0],chains[n]) || rows[0].expr[0].match.right!=d ||
    !readyChain(p,"prerouting",-145) || length(pre)!=8 || !gate || gate.comment!="xray-geo:v2" || gate.hook || gate.type) return false;
 for(let i=0;i<8;i++) if(!readyRule(pre[i])) return false;
 return preProgram(pre,d,"xray_geo_safe_tproxy",policy,false);
}
// Collect declarations first, independent of nft JSON ordering.
for(let obj in table) {
 let c=obj.chain;
 if(c && index(names,c.name)>=0) {
   if(chains[c.name]) exit(1);
   chains[c.name]=c;
   if(index(active,c.name)>=0 && c.comment!="xray-geo:v2") exit(1);
 }
}
for(let obj in table) {
 let r=obj.rule;
 if(!r) continue;
 if(index(names,r.chain)<0) {
   for(let n in names) if(reference(r,n)) exit(1);
   continue;
 }
 if(!chains[r.chain]) exit(1);
 if(!allrows[r.chain]) allrows[r.chain]=[];
 push(allrows[r.chain],r);
 if(!guardrows[r.chain]) guardrows[r.chain]=[];
 if(index(oldNames,r.chain)>=0) {
   let kind=netbirdAccept(r,chains[r.chain]);
   if(kind!="") {
     if(!injected[r.chain]) injected[r.chain]={};
     if(injected[r.chain][kind]) exit(1);
     injected[r.chain][kind]=true;
     continue;
   }
 } else if(r.comment!="xray-geo:v2") exit(1);
 push(guardrows[r.chain],r);
}
for(let n in oldNames) if(!legacyChain(n)) exit(1);
if(operation=="ready") exit(ready(ARGV[2],ARGV[3],ARGV[4],ARGV[5],ARGV[6])?0:3);
if(operation=="inactive") {
 for(let n in names) if(length(guardrows[n]||[])) exit(3);
 exit(0);
}
if(operation=="activegate") {
 let rows=allrows["xray_geo_safe_tproxy"]||[];
 exit(length(rows)==1 && gateRule(rows[0])?0:3);
}
if(operation=="oldstatic") {
 let pre=guardrows["xray_geo_prerouting"]||[];
 if(length(pre)==8 && gateRule(pre[6])) print(pre[0].expr[0].match.right+"\n");
 exit(0);
}
if(operation=="oldgate") {
 let rows=guardrows["xray_geo_tproxy"]||[];
 if(!length(rows)) exit(0);
 if(length(rows)!=1 || type(rows[0].handle)!="int" || rows[0].handle<=0) exit(1);
 print(sprintf("%d\n",rows[0].handle)); exit(0);
}
' "$legacy" "$@" 2>/dev/null || { rc=$?; [ "$rc" != 3 ] || return 1; badpath 'inet fw4 / xray_geo_*' 'unowned live chain or rule'; return 1; }
}
service_ownership() {
    local service
    command -v ubus >/dev/null || { [ ! -e "$XRAY_INIT" ]; return; }
    service=$(ubus call service list '{"name":"xray"}' 2>/dev/null) || return 1
    printf '%s\n' "$service" | ucode -S -e '
import { readfile } from "fs"; let x=json(readfile("/dev/stdin")).xray;
if(x==null) exit(0); let i=x.instances; if(i==null) exit(0);
for(let name in keys(i)) {
  if(name!="xray") exit(1);
  let argv=i[name].command, expected=[ARGV[0],"run","-config",ARGV[1],"-format","json"];
  if(type(argv)!="array" || length(argv)!=length(expected)) exit(1);
  for(let n=0;n<length(expected);n++) if(argv[n]!=expected[n]) exit(1);
}
' /usr/bin/xray "$CONFIG" 2>/dev/null
}
preflight() {
    path_checks || return 1
    uci_kind=$(classify_uci)
    [ "$uci_kind" != foreign ] || { badpath "$XRAY_UCI" 'unexpected sections, conffiles, confdir, options, enabled stock instance or pending UCI edits'; return 1; }
    service_ownership || { badpath "$XRAY_INIT" 'unknown procd instance/command or unavailable service inventory'; return 1; }
    live_checks
}
safe_link() {
    local dest=$1 target=$2 tmp
    [ ! -L "$dest" ] || [ "$(readlink "$dest")" != "$target" ] || return 0
    tmp=$(mktemp -d "${dest%/*}/.xray-geo.XXXXXX") || return 1
    if ln -s "$target" "$tmp/entry" && mv -f "$tmp/entry" "$dest"; then rmdir "$tmp"; else rm -f "$tmp/entry"; rmdir "$tmp"; return 1; fi
}
rc_links() {
    local f
    for f in "$RC"/[SK][0-9][0-9]xray-geo "$RC"/[SK][0-9][0-9]xray-geo-route; do
        [ -L "$f" ] || continue
        [ "$(readlink "$f")" = "../init.d/${f##*/???}" ] || return 1
        if [ "$desired" = enabled ] && { [ "$f" = "$START_LINK" ] || [ "$f" = "$STOP_LINK" ]; }; then continue; fi
        rm -f "$f" || return 1
    done
    if [ "$desired" = enabled ]; then
        safe_link "$START_LINK" '../init.d/xray-geo' && safe_link "$STOP_LINK" '../init.d/xray-geo'
    fi
}
ensure_scaffold() {
    local src=${1:-$0}
    mkdir -p "$STATE" "${KEEP%/*}" "${HOTPLUG%/*}" "${MANAGER%/*}" "${COMMAND%/*}" "$RC" "${FIREWALL%/*}" "$RUN" || return 1
    chmod 700 "$STATE" "$RUN" || return 1
    if [ ! -f "$ENGINE" ] || ! cmp -s "$src" "$ENGINE"; then atomic_file "$src" "$ENGINE" 755 || return 1; fi
    digest <"$ENGINE" >"$work/engine.sum" && atomic_file "$work/engine.sum" "$STATE/engine.sha256" 600 &&
        safe_link "$COMMAND" "$ENGINE" || return 1
    render_manager >"$work/manager" && atomic_file "$work/manager" "$MANAGER" 755 &&
        render_keep >"$work/keep" && atomic_file "$work/keep" "$KEEP" 644 &&
        render_route_hotplug >"$work/hotplug" && atomic_file "$work/hotplug" "$HOTPLUG" 644 &&
        rc_links
}


render_firewall() {
    # NetBird prepends ACCEPTs to external INPUT/FORWARD hooks. Enforce the
    # SOCKS guard after DNAT in PREROUTING and the marked-forward guard before
    # SNAT in POSTROUTING; neither is an external INPUT/FORWARD hook.
    local verdict=drop
    [ "${failure_policy:-fail-closed}" != fail-open ] || verdict=return
    printf '# Managed by xray-geo v2.\n'
    if [ "$mode" = proxy ]; then
        cat <<NFT
chain xray_geo_safe_socks_input {
    type filter hook prerouting priority filter - 1; policy accept;
    comment "xray-geo:v2";
    iifname != "$lan_device" ip daddr $address tcp dport $port counter drop comment "xray-geo:v2"
}
NFT
    else
        cat <<NFT
chain $TPROXY_CHAIN {
    comment "xray-geo:v2";
}

chain xray_geo_safe_prerouting {
    type filter hook prerouting priority mangle + 5; policy accept;
    comment "xray-geo:v2";
    iifname != "$lan_device" return comment "xray-geo:v2"
    meta nfproto != ipv4 return comment "xray-geo:v2"
    fib daddr type local return comment "xray-geo:v2"
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } return comment "xray-geo:v2"
    udp dport 53 return comment "xray-geo:v2"
    tcp dport 53 return comment "xray-geo:v2"
    meta l4proto { tcp, udp } jump $TPROXY_CHAIN comment "xray-geo:v2"
    meta l4proto { tcp, udp } counter $verdict comment "xray-geo:v2"
}

chain xray_geo_safe_forward_guard {
    type filter hook postrouting priority filter - 1; policy accept;
    comment "xray-geo:v2";
    iifname "$lan_device" meta nfproto ipv4 meta mark & $route_mark == $route_mark counter drop comment "xray-geo:v2"
}
NFT
    fi
}
guard_present() {
    live_checks ready "$mode" "$lan_device" "${address:-}" "${port:-}" "${failure_policy:-fail-closed}"
}
close_legacy_gate() {
    local h
    h=$(live_checks oldgate) || return 1
    [ -n "$h" ] || return 0
    case "$h" in *[!0-9]*) return 1;; esac
    /usr/sbin/nft delete rule inet fw4 xray_geo_tproxy handle "$h" || return 1
}
stage_legacy_static_if_needed() (
    # Old static TPROXY cannot be removed as an isolated rule without
    # risking a bypass. Load the safe fail-closed guard while Xray still
    # runs; if fw4 fails, keep the old working process and report failure.
    lan_device=$(live_checks oldstatic) || return 1
    [ -n "$lan_device" ] || return 0
    valid_dev "$lan_device" || return 1
    mode=transparent; failure_policy=fail-closed; address=127.0.0.1; port=$PORT
    ensure_guard
)
remember_legacy_firewall() {
    if legacy_fw_evidence "$FIREWALL"; then
        mkdir -p "$RUN" && chmod 700 "$RUN" &&
            atomic_file "$FIREWALL" "$RUN/legacy-firewall.nft" 600 || return 1
    fi
}
ensure_guard() {
    local changed=0
    render_firewall >"$work/guard" || return 1
    if ! cmp -s "$work/guard" "$FIREWALL"; then
        if [ -x /usr/sbin/nft ]; then
            { printf 'table inet xray_geo_check_%s {\n' "$$"; cat "$work/guard"; printf '}\n'; } >"$work/nft.check"
            /usr/sbin/nft -c -f "$work/nft.check" >/dev/null 2>&1 || { note 'nft syntax/capability check failed; guard not replaced'; return 1; }
        fi
        remember_legacy_firewall || return 1
        atomic_file "$work/guard" "$FIREWALL" 644 || return 1
        changed=1
    fi
    if [ "$changed" = 0 ] && guard_present; then return 0; fi
    command -v fw4 >/dev/null && [ -x /usr/sbin/nft ] ||
        { note "cannot enforce $failure_policy: firewall4/nft unavailable; safe include staged"; return 1; }
    note 'restoring firewall configuration'
    fw4 check >/dev/null 2>&1 && fw4 reload >/dev/null 2>&1 && guard_present ||
        { note 'firewall4 did not load the saved guard; enforcement unverified'; return 1; }
}
remove_guard() {
    if [ -f "$FIREWALL" ]; then
        known_firewall && remember_legacy_firewall || return 1
        cp -p "$FIREWALL" "$work/prior.nft" && rm "$FIREWALL" || return 1
        if ! fw4 check >/dev/null 2>&1 || ! fw4 reload >/dev/null 2>&1; then
            atomic_file "$work/prior.nft" "$FIREWALL" 644
            return 1
        fi
    elif [ -x /usr/sbin/nft ] && /usr/sbin/nft list chains 2>/dev/null | awk '$1=="table" {inside=($2=="inet" && $3=="fw4")} inside && $1=="chain" && $2~/^xray_geo_(safe_)?(tproxy|prerouting|forward_guard|socks_input)$/ {found=1} END{exit !found}'; then
        # The include may already have disappeared. Existing named chains passed live_checks.
        fw4 check >/dev/null 2>&1 && fw4 reload >/dev/null 2>&1 || return 1
    fi
    live_checks inactive || return 1
    rm -f "$RUN/legacy-firewall.nft"
}
base_missing() {
    local cmd
    for cmd in apk uci ubus jsonfilter ucode; do command -v "$cmd" >/dev/null || printf '%s\n' "$cmd"; done
    if command -v ucode >/dev/null && ! ucode -S -e 'import { readfile } from "fs";' >/dev/null 2>&1; then printf 'ucode-mod-fs\n'; fi
}
bootstrap_base() {
    local missing="$1" pkg
    command -v apk >/dev/null || { note 'APK unavailable; restore OpenWrt package management before repair'; return 1; }
    apk --timeout 15 update >/dev/null || return 1
    for pkg in $missing; do
        if apk info -e "$pkg" >/dev/null 2>&1; then apk --timeout 15 fix "$pkg" || return 1
        else apk --timeout 15 add "$pkg" || return 1; fi
    done
    [ -z "$(base_missing)" ]
}
deps_missing() {
    local pkg
    command -v apk >/dev/null || { printf 'apk\n'; return; }
    command -v uci >/dev/null || printf 'uci\n'
    command -v ubus >/dev/null || printf 'ubus\n'
    command -v jsonfilter >/dev/null || printf 'jsonfilter\n'
    command -v ucode >/dev/null || printf 'ucode\n'
    apk info -e ucode-mod-fs >/dev/null 2>&1 || printf 'ucode-mod-fs\n'
    command -v fw4 >/dev/null || printf 'firewall4\n'
    [ -x /usr/sbin/nft ] && apk info -e nftables-json >/dev/null 2>&1 || printf 'nftables-json\n'
    command -v xray >/dev/null && [ -x "$XRAY_INIT" ] || printf 'xray-core\n'
    [ -s "$ASSETS/geoip.dat" ] || printf 'v2ray-geoip\n'
    [ -s "$ASSETS/geosite.dat" ] || printf 'v2ray-geosite\n'
    if [ "$mode" = transparent ]; then
        for pkg in ip-full kmod-nft-tproxy; do apk info -e "$pkg" >/dev/null 2>&1 || printf '%s\n' "$pkg"; done
    fi
}
get_deps() {
    local missing pkg
    missing=$(deps_missing)
    [ -n "$missing" ] || return 0
    for pkg in $missing; do note "dependency $pkg missing"; done
    [ "$1" = install ] || return 1
    command -v apk >/dev/null && apk --timeout 15 update >/dev/null ||
        { note 'APK indexes unavailable; fix connectivity, then run repair'; return 1; }
    # Only explicit repair/apply can install packages. Never apk upgrade the system.
    set --
    for pkg in $missing; do
        if apk info -e "$pkg" >/dev/null 2>&1; then
            apk --timeout 15 fix "$pkg" >/dev/null || return 1
        else set -- "$@" "$pkg"; fi
    done
    [ "$#" = 0 ] || install_missing_packages "$@"
    [ -z "$(deps_missing)" ]
}
healthy_listeners() {
    local listener_address listener_port listener_mode listener_socket
    read_listener && [ "$listener_mode" = "$mode" ] && [ "$listener_address" = "$address" ] &&
        [ "$listener_port" = "$port" ] && xray_listening tcp &&
        { [ "$mode" != transparent ] || xray_listening udp; }
}
gate_present() {
    live_checks activegate
}
generation_signature() {
    # "Listening on the right port" does not prove which same-mode configuration
    # the process loaded. A RAM-only acknowledgement is bound to this PID and
    # both the committed inputs and the installed Xray configuration.
    local pid sums
    regular "$SAVED" && regular "$CONFIG" || return 1
    pid=$(managed_xray_pid) && sums=$(sha256sum "$SAVED" "$CONFIG" 2>/dev/null) || return 1
    printf '%s\n%s\n' "$pid" "$sums"
}
generation_current() {
    local sig
    regular "$RUN/active.generation" && sig=$(generation_signature) &&
        [ "$sig" = "$(cat "$RUN/active.generation")" ]
}
acknowledge_generation() {
    generation_signature >"$work/current.generation" &&
        atomic_file "$work/current.generation" "$RUN/active.generation" 600
}
disabled_runtime_dirty() {
    local f lines line
    if present "$MANAGER" && ! { regular "$MANAGER" && render_manager | cmp -s - "$MANAGER"; }; then return 0; fi
    if present "$FIREWALL" || present "$ROUTE" || present "$START_LINK" ||
       present "$STOP_LINK" || present "$RUN/active.generation" ||
       { [ -x "$MANAGER" ] && "$MANAGER" running >/dev/null 2>&1; } ||
       managed_xray_pid >/dev/null 2>&1; then return 0; fi
    if [ "$(classify_uci)" = managed ]; then
        [ "$(uci -q get xray.enabled.enabled)" = 0 ] || return 0
        for f in "$RC"/[SK][0-9][0-9]xray; do
            if [ -L "$f" ] && [ "$(readlink "$f")" = '../init.d/xray' ]; then return 0; fi
        done
    fi
    if command -v ip >/dev/null && apk info -e ip-full >/dev/null 2>&1; then
        lines=$(route_rules) || return 0
        while IFS= read -r line; do if route_rule_matches "$line" owned; then return 0; fi; done <<RULES
$lines
RULES
        lines=$(route_routes) || return 0
        while IFS= read -r line; do if route_entry_matches "$line" owned; then return 0; fi; done <<ROUTES
$lines
ROUTES
    fi
    if [ -x /usr/sbin/nft ] && /usr/sbin/nft -j list table inet fw4 2>/dev/null |
        jsonfilter -e '@.nftables[@.rule.comment="xray-geo:v2"].rule.chain' 2>/dev/null |
        grep -Eq '^xray_geo_(safe_)?(tproxy|prerouting|forward_guard|socks_input)$'; then return 0; fi
    return 1
}
close_verifiable_unsafe_gate() {
    # A conflict in someone else's UCI must not keep an old interception running
    # after our listener/route dies. Touch only a proven v2 gate; never a foreign chain.
    if [ "$mode" = transparent ] && [ -f "$FIREWALL" ] && [ -x /usr/sbin/nft ] &&
       grep -Fxq '# Managed by xray-geo v2.' "$FIREWALL" && known_firewall &&
       { ! healthy_listeners || ! route_ready || ! generation_current; } && gate_present; then
        route_close_gate
    fi
}
route_reconcile() {
    local state
    if ! [ -d "$SYSNET/$lan_device" ]; then
        route_close_gate || return 1
        note "LAN device $lan_device is unavailable; waiting for hotplug"; return 1
    fi
    if ! route_ready; then
        route_close_gate || return 1
        note 'restoring policy routing'
        route_ensure || return 1
    fi
    if ! healthy_listeners; then
        route_close_gate || return 1
        note 'waiting for the transparent Xray listeners (TCP and UDP)'; return 1
    fi
    if gate_present; then return 0; fi
    # Recheck routing after the socket checks; a foreign route is never replaced.
    route_ready && route_open_gate
}
verify_routes() {
    local rules routes
    rules=$(route_rules) && routes=$(route_routes) || return 1
    { [ -z "$rules" ] || route_rule_matches "$rules" owned; } &&
        { [ -z "$routes" ] || route_entry_matches "$routes" owned; } ||
        { badpath 'ip -4 rule pref 90 / table 190' 'foreign or overlapping routing entries'; return 1; }
}
stop_legacy() {
    local kind=$1 old dev
    if [ "$kind" = v14 ]; then
        # No rc.common disable: it blindly removes *all* links sharing a basename.
        if "$ROUTE" running >/dev/null 2>&1; then "$ROUTE" unwatch || return 1; fi
    elif [ "$kind" = legacy ] && command -v ip >/dev/null; then
        old=$lan_device; dev=$(route_device) || return 1
        lan_device=$dev
        route_legacy_preflight && route_remove_legacy || { lan_device=$old; return 1; }
        lan_device=$old
    fi
}
set_uci() {
    local flag=$1
    case "$(classify_uci)" in stock|absent|managed) ;; *) return 1;; esac
    render_uci "$flag" >"$work/xray.uci" && atomic_file "$work/xray.uci" "$XRAY_UCI" 600
}
disable_native_boot() {
    # Never call the package's rc.common disable with unchecked links.
    local f
    for f in "$RC"/[SK][0-9][0-9]xray; do
        present "$f" || continue
        [ -L "$f" ] && [ "$(readlink "$f")" = '../init.d/xray' ] || { badpath "$f" 'not the packaged Xray boot link'; return 1; }
    done
    for f in "$RC"/[SK][0-9][0-9]xray; do [ ! -L "$f" ] || rm "$f" || return 1; done
}
deactivate_v2() {
    local kind old rest
    kind=$(route_kind)
    if [ -x /usr/sbin/nft ]; then close_legacy_gate && route_close_gate || return 1; fi
    if [ "$(classify_uci)" = managed ]; then
        if [ -x "$XRAY_INIT" ]; then stop_xray_process || return 1; fi
        disable_native_boot && set_uci 0 || return 1
    fi
    remove_guard || return 1
    stop_legacy "$kind" || return 1
    if command -v ip >/dev/null; then
        if [ "$kind" != absent ]; then old=$lan_device; lan_device=$(route_device); else old=$lan_device; fi
        # Without ip-full the tagged path cannot have been installed on this boot. If the
        # kernel nevertheless has relevant state, keep it and report rather than guess.
        if apk info -e ip-full >/dev/null 2>&1; then route_remove_owned || return 1
        elif ip -4 rule show 2>/dev/null | grep -q '^90:'; then note 'ip-full required to inspect priority 90'; return 1; fi
        lan_device=$old
    fi
    rm -f "$ROUTE" "$ROUTE_PAUSED"
    rc_links
}
materialize() {
    local rules profile_source
    rm -f "$work/link" "$work/legacy"
    bundle_tool extract "$SAVED" "$work" || return 1
    if [ -f "$work/legacy" ]; then cp "$work/legacy" "$work/config.json" || return 1
    else rules=$work/rules; profile_source='saved profile'; generate_config >/dev/null || return 1; fi
    # Never overwrite pending user edits to rules.txt simply because of a reboot.
    [ -f "$STATE/rules.txt" ] || atomic_file "$work/rules" "$STATE/rules.txt" 600 || return 1
    printf '%s\n' "$mode" >"$work/mode" && atomic_file "$work/mode" "$MODE" 600
}
start_monitor() {
    [ "$desired" = enabled ] || return 0
    regular "$MANAGER" && render_manager | cmp -s - "$MANAGER" || { badpath "$MANAGER" 'unknown supervisor'; return 1; }
    # procd creates exactly one named instance; only request start when it is absent.
    "$MANAGER" running >/dev/null 2>&1 || "$MANAGER" start >/dev/null 2>&1
}
reconcile() {
    local pkgmode=$1 kind changed=0 old mayinstall=$1
    load_bundle "$SAVED" || { note 'invalid saved configuration: restore a known backup'; return 1; }
    close_verifiable_unsafe_gate || return 1
    preflight || return 1
    # Before any listener or route changes, close the proven historical
    # dynamic TPROXY. If fw4 staging fails the old fallback remains closed.
    if [ -x /usr/sbin/nft ]; then close_legacy_gate || return 1; fi
    kind=$(route_kind)
    # Save the old device before replacing a route shim or switching modes.
    if [ "$kind" != absent ]; then old=$(route_device); else old=$lan_device; fi
    local source=$ENGINE
    [ -f "$source" ] || source=$0
    ensure_scaffold "${engine_source:-$source}" || return 1
    if [ "$mode" = transparent ] && [ -f "$FIREWALL" ] && [ -x /usr/sbin/nft ] &&
       [ "$uci_kind" = managed ] && route_guarded && { ! healthy_listeners || ! route_ready; }; then
        route_close_gate || return 1
    fi
    if [ "$desired" = disabled ]; then
        if [ "$pkgmode" = install ]; then
            local dep
            for dep in $(deps_missing); do note "dependency $dep missing (disabled; no activation required)"; done
        fi
        deactivate_v2 && rm -f "$RUN/active.generation" || return 1
        materialize && atomic_file "$work/config.json" "$CONFIG" 600 || return 1
        return 0
    fi
    if [ -x "$XRAY_INIT" ] && "$XRAY_INIT" running >/dev/null 2>&1; then
        if ! read_listener || [ "$listener_mode" != "$mode" ] ||
           { [ "$mode" = proxy ] && { [ "$listener_port" != "$port" ] || [ "$listener_address" != "$address" ]; }; }; then
            stage_legacy_static_if_needed && stop_xray_process || return 1
        fi
    fi
    # Stage a fallback *without* a tproxy instruction before dependencies/routing.
    # After an fw4 reload this chain is deliberately empty until verified.
    if ! ensure_guard; then
        if command -v fw4 >/dev/null && [ -x /usr/sbin/nft ]; then return 1; fi
        get_deps "$pkgmode" && preflight && ensure_guard || return 1
        mayinstall=check
    fi
    if ! get_deps "$mayinstall"; then route_close_gate || :; return 1; fi
    capture_stock || return 1
    stop_legacy "$kind" || return 1
    if [ "$kind" != absent ] && { [ "$mode" = proxy ] || [ "$old" != "$lan_device" ]; }; then
        (lan_device=$old; route_remove_owned) || return 1
    fi
    if [ "$mode" = transparent ]; then
        verify_routes || { route_close_gate || :; return 1; }
        render_route_service >"$work/route" && atomic_file "$work/route" "$ROUTE" 755 || return 1
    else rm -f "$ROUTE" "$ROUTE_PAUSED"; fi
    materialize || return 1
    if ! cmp -s "$work/config.json" "$CONFIG" || ! generation_current; then changed=1; fi
    if [ "$changed" = 1 ] || ! healthy_listeners; then
        test_xray_config "$work/config.json" || { note 'Xray rejected saved config; check geodata/profile (diagnostic redacted)'; return 1; }
    fi
    atomic_file "$work/config.json" "$CONFIG" 600 && set_uci 1 && disable_native_boot || return 1
    [ -d "$SYSNET/$lan_device" ] || { note "LAN device $lan_device is unavailable"; route_close_gate || :; return 1; }
    if [ "$mode" = transparent ] && [ ! -f "$ROUTE_PAUSED" ]; then
        route_ready || { route_close_gate && route_ensure; } || return 1
    fi
    if [ "$changed" = 1 ] || ! healthy_listeners; then
        if [ "$mode" = transparent ]; then route_close_gate || return 1; fi
        if "$XRAY_INIT" running >/dev/null 2>&1; then
            managed_xray_pid >/dev/null && "$XRAY_INIT" restart || return 1
        else "$XRAY_INIT" start || return 1; fi
        wait_for_xray || { note 'Xray did not open the required managed sockets'; return 1; }
    fi
    if [ "$mode" = transparent ] && [ ! -e "$ROUTE_PAUSED" ]; then route_reconcile || return 1; fi
    healthy_listeners && guard_present && acknowledge_generation || return 1
    return 0
}


legacy_bundle() {
    local listener_address listener_port listener_mode listener_socket dev= evidence=0
    regular "$CONFIG" && bounded "$CONFIG" && read_listener || return 1
    [ "$(classify_uci)" != managed ] || evidence=1
    if [ -f "$FIREWALL" ] && known_firewall; then evidence=1; fi
    case "$(route_kind)" in legacy|v14) evidence=1;; esac
    [ "$evidence" = 1 ] || { note 'legacy config.json alone does not establish ownership; restore an external backup'; return 1; }
    mode=$listener_mode; address=$listener_address; port=$listener_port; failure_policy=fail-closed
    if [ -f "$MODE" ] && [ "$(cat "$MODE")" != "$mode" ]; then note 'legacy mode disagrees with saved Xray inbound'; return 1; fi
    if [ -f "$ROUTE" ]; then dev=$(route_device); fi
    if [ -f "$FIREWALL" ]; then
        local nftdev
        nftdev=$(sed -n 's/^ *iifname != "\([^"]*\)".*/\1/p' "$FIREWALL")
        [ -z "$dev" ] || [ "$dev" = "$nftdev" ] || { note 'legacy LAN names disagree; review firewall and init script'; return 1; }
        dev=$nftdev
    fi
    lan_device=${requested_device:-$dev}
    valid_dev "$lan_device" || { note 'legacy LAN device unknown; use repair --lan-device DEVICE with the original name'; return 1; }
    desired=${requested_state:-}
    if [ -z "$desired" ]; then
        if [ -f "$FIREWALL" ] && { managed_xray_pid >/dev/null 2>&1 || [ -L "$RC/S99xray" ] || [ -L "$RC/S99xray-geo-route" ] || [ -L "$RC/S18xray-geo-route" ]; }; then
            desired=enabled
        else
            note 'legacy enabled/disabled intent is ambiguous; use repair --state disabled or --state enabled'
            return 1
        fi
    fi
    # Old installers never saved original links or external rule filenames. Preserve
    # canonical config bytes and the effective rules; never substitute an empty rules.txt.
    cp "$CONFIG" "$work/config.json" || return 1
    ucode -S -e '
import { readfile } from "fs"; let c=json(readfile(ARGV[0]));
for(let r in c.routing.rules) for(let value in (r.domain || r.ip || [])) printf("%s\n",value);
' "$CONFIG" >"$work/legacy.rules" 2>/dev/null || return 1
    rules=$work/legacy.rules
    rm -f "$work/link"
    make_bundle
}
capture_stock() {
    # Never export/import these machine-local backups in portable backup/restore.
    if [ "$(classify_uci)" = stock ] && [ ! -f "$UCI_BACKUP" ]; then
        local prior=disabled
        if [ -x "$XRAY_INIT" ] && "$XRAY_INIT" enabled; then prior=enabled; fi
        printf '%s\n' "$prior" >"$work/prior.boot"
        atomic_file "$work/prior.boot" "$BOOT_BACKUP" 600 && atomic_file "$XRAY_UCI" "$UCI_BACKUP" 600
    fi
}
guard_orphan() {
    # Need a byte-exact historical template AND a matching UCI target. A filename
    # or generic chain name never authorizes modifying a third party's firewall.
    [ "$(classify_uci)" = managed ] && regular "$FIREWALL" && known_firewall &&
        grep -Fq 'tproxy ip to 127.0.0.1:12347' "$FIREWALL" || return 0
    lan_device=$(sed -n 's/^ *iifname != "\([^"]*\)".*/\1/p' "$FIREWALL")
    valid_dev "$lan_device" || return 1
    mode=transparent; failure_policy=fail-closed; address=127.0.0.1; port=$PORT
    ensure_guard && route_close_gate
}
verify_keep() {
    local list f
    command -v sysupgrade >/dev/null || { note 'sysupgrade command missing; cannot verify keep list'; return 1; }
    # Only the mutating repair/install paths call the OS listing: sysupgrade -l uses a /tmp file.
    list=$(sysupgrade -l 2>/dev/null) || return 1
    for f in "$COMMAND" "$ENGINE" "$STATE/engine.sha256" "$SAVED" "$CONFIG" "$STATE/rules.txt" \
        $MODE "$MANAGER" "$ROUTE" "$HOTPLUG" "$FIREWALL" "$XRAY_UCI" "$KEEP" "$START_LINK" "$STOP_LINK"; do
        present "$f" || continue
        printf '%s\n' "$list" | grep -Fxq "$f" || { note "sysupgrade -l missing $f"; return 1; }
    done
}
plan() {
    local kind missing
    printf 'Read-only recovery plan (no package, service or firewall changes):\n'
    preflight || return 1
    if ! load_bundle "$SAVED"; then
        if ! [ -s "$CONFIG" ]; then printf '  No saved configuration: restore a portable backup or supply a profile and rules to apply.\n'; return 1; fi
        printf '  Legacy data: validate config.json, preserve exact server/routing settings; missing intent or LAN requires explicit input.\n'
        if read_listener; then mode=$listener_mode; else return 1; fi
    else
        printf '  Preserve mode=%s intent=%s LAN=%s policy=%s.\n' "$mode" "$desired" "$lan_device" "$failure_policy"
    fi
    for kind in "$ENGINE" "$COMMAND" "$MANAGER" "$HOTPLUG" "$KEEP"; do
        present "$kind" || printf '  Restore missing %s\n' "$kind"
    done
    missing=$(deps_missing)
    for kind in $missing; do printf '  Missing dependency: %s\n' "$kind"; done
    if [ "${desired:-unknown}" = disabled ]; then printf '  Keep native Xray, interception, routing and manager autostart disabled.\n'; else
        printf '  Verify UCI, boot links, policy/fallback, route 90/table 190 (transparent only), managed sockets, and keep list.\n'
    fi
}
diagnose() {
    local detail=$1 state= reason= result=0 k missing release=unknown version=unavailable
    if [ -r /etc/openwrt_release ]; then release=$(sed -n "s/^DISTRIB_RELEASE='\([A-Za-z0-9._-]*\)'$/\1/p" /etc/openwrt_release); fi
    if command -v xray >/dev/null; then version=$(xray version 2>/dev/null | awk 'NR==1 && $1=="Xray" && $2~/^[a-zA-Z0-9_.-]+$/ {print $2}'); fi
    if [ "$detail" = doctor ]; then printf 'OpenWrt: %s\nxray-geo: %s\nXray: %s\n' "$release" "$VERSION" "$version"; fi
    if ! preflight; then printf 'status: configuration conflict\n'; return 2; fi
    if ! load_bundle "$SAVED"; then
        printf 'status: recovery required\n'
        if present "$SAVED"; then printf 'saved.json: invalid/unsupported; restore a portable backup\n'
        elif [ -s "$CONFIG" ]; then printf 'legacy managed candidate: config.json present; run repair --dry-run\n'
        elif [ -e "$FIREWALL" ] || [ "$uci_kind" = managed ]; then printf 'partial installation: runtime remains but saved connection data missing; restore from backup\n'
        else printf 'no saved configuration; run apply or restore\n'; fi
        return 1
    fi
    printf 'intent: %s; mode: %s; LAN: %s; failure policy: %s\n' "$desired" "$mode" "$lan_device" "$failure_policy"
    if [ "$detail" = doctor ] && [ -f "$CONFIG" ]; then
        if ! read_listener || [ "$listener_mode" != "$mode" ] || [ "$listener_address" != "$address" ] || [ "$listener_port" != "$port" ]; then
            printf 'generated configuration: inconsistent with saved settings\n'; reason=recovery
        elif command -v xray >/dev/null && [ -s "$ASSETS/geoip.dat" ] && [ -s "$ASSETS/geosite.dat" ]; then
            if ! XRAY_LOCATION_ASSET="$ASSETS" xray run -test -config "$CONFIG" >/dev/null 2>&1; then
                printf 'generated configuration: Xray validation failed (details redacted)\n'; reason=recovery
            else printf 'generated configuration: validated\n'; fi
        fi
    fi
    missing=$(deps_missing)
    for k in $missing; do printf 'dependency missing: %s\n' "$k"; done
    for k in "$ENGINE" "$COMMAND" "$MANAGER" "$HOTPLUG" "$KEEP" "$CONFIG" "$STATE/rules.txt"; do
        if ! present "$k"; then printf 'missing file: %s\n' "$k"; reason=recovery; fi
    done
    if [ "$detail" = doctor ]; then
        printf 'UCI: %s\n' "$uci_kind"
        if render_keep | cmp -s - "$KEEP"; then printf 'keep.d: registered (check actual archive with sysupgrade -l)\n'; else printf 'keep.d: missing or changed\n'; reason=recovery; fi
        if [ -x "$MANAGER" ] && "$MANAGER" running >/dev/null 2>&1; then printf 'manager: running\n'; else printf 'manager: stopped\n'; fi
        if [ -L "$START_LINK" ] && [ -L "$STOP_LINK" ]; then printf 'manager autostart: enabled\n'; else printf 'manager autostart: disabled\n'; fi
        if [ -f "$HOTPLUG" ] && known_hot; then printf 'hotplug: present\n'; else printf 'hotplug: missing\n'; fi
    fi
    if [ "$desired" = enabled ]; then
        if [ ! -L "$START_LINK" ] || [ ! -L "$STOP_LINK" ] || [ "$uci_kind" != managed ] ||
           [ ! -x "$MANAGER" ] || ! "$MANAGER" running >/dev/null 2>&1; then reason=recovery; fi
        if [ "$mode" = transparent ]; then
            if ! [ -f "$ROUTE" ]; then reason=recovery; fi
            if command -v ip >/dev/null && apk info -e ip-full >/dev/null 2>&1 && ! verify_routes; then printf 'status: configuration conflict\n'; return 2; fi
            if route_ready >/dev/null 2>&1; then printf 'policy routing: ready\n'; else printf 'policy routing: not ready\n'; reason=${reason:-degraded}; fi
        fi
        if ! generation_current; then printf 'active configuration: current generation not acknowledged by managed PID\n'; reason=${reason:-degraded}; fi
        if healthy_listeners >/dev/null 2>&1; then printf 'managed sockets: ready (%s)\n' "$mode"; else printf 'managed sockets: not ready\n'; reason=${reason:-degraded}; fi
        if ! guard_present >/dev/null 2>&1 || { [ "$mode" = transparent ] && ! gate_present; }; then
            printf 'firewall: interception/guard not ready\n'; reason=${reason:-degraded}
        else printf 'firewall: ready\n'; fi
        state=running
    else
        state=disabled
        if present "$FIREWALL" || [ -L "$START_LINK" ] || managed_xray_pid >/dev/null 2>&1 ||
           { command -v ip >/dev/null && route_ready >/dev/null 2>&1; }; then reason=degraded; fi
    fi
    if [ -n "$missing" ] && [ "$desired" = enabled ]; then state='dependency missing'; result=1
    elif [ "$reason" = recovery ]; then state='recovery required'; result=1
    elif [ "$reason" = degraded ]; then state=degraded; result=1; fi
    printf 'status: %s\n' "$state"; return "$result"
}
record_bundle() {
    atomic_file "$1" "$SAVED" 600
}
commit_legacy() {
    if [ -f "$STATE/rules.txt" ] && ! cmp -s "$work/legacy.rules" "$STATE/rules.txt"; then
            if ! present "$STATE/rules.before-migration.txt"; then atomic_file "$STATE/rules.txt" "$STATE/rules.before-migration.txt" 600 || return 1; fi
        fi
        atomic_file "$work/legacy.rules" "$STATE/rules.txt" 600 && record_bundle "$work/new.bundle" || return 1
}
repair_cmd() {
    local pkgmode=$1
    preflight || return 1
    mkdir -p "$STATE" || return 1
    if ! present "$SAVED"; then
        if ! legacy_bundle; then guard_orphan || :; note 'no safely recoverable state; use restore, or apply with original sources'; return 1; fi
        note 'incomplete managed installation detected; preserving legacy configuration'
        commit_legacy || return 1
    else
        load_bundle "$SAVED" || { note 'saved.json is invalid; restore a verified backup'; return 1; }
        if [ -n "${requested_state:-}" ] && [ "$desired" != "$requested_state" ]; then
            bundle_tool toggle "$SAVED" "$requested_state" >"$work/new.bundle" && record_bundle "$work/new.bundle" || return 1
        fi
    fi
    load_bundle "$SAVED" && capture_stock || return 1
    local outcome=0
    reconcile "$pkgmode" || outcome=1
    if [ "$desired" = enabled ] && [ -x "$MANAGER" ]; then start_monitor || outcome=1; fi
    if [ "$outcome" = 0 ] && [ "$pkgmode" = install ]; then verify_keep || outcome=1; fi
    if [ "$outcome" = 0 ]; then note 'recovery completed successfully'; fi
    return "$outcome"
}
build_apply() {
    local base= oldmode= priorport= prioraddr= oldrule= supplied=0
    preflight || return 1
    rules=${requested_rules:-$STATE/rules.txt}
    if present "$SAVED"; then
        load_bundle "$SAVED" || { note 'invalid saved configuration; use restore'; return 1; }; base=$SAVED
    elif [ -s "$CONFIG" ]; then
        local save_device=${requested_device:-} save_state=${requested_state:-}
        requested_state=enabled
        legacy_bundle || return 1
        cp "$work/new.bundle" "$work/base"; base=$work/base
        requested_device=$save_device; requested_state=$save_state
    elif [ "$uci_kind" = managed ] || present "$FIREWALL" || present "$ROUTE"; then
        if [ -z "${profile:-}" ] || [ -z "${requested_rules:-}" ] || [ "$uci_kind" != managed ] ||
           ! { [ -f "$FIREWALL" ] && known_firewall || [ "$(route_kind)" = v14 ] || [ "$(route_kind)" = legacy ]; }; then
            note 'orphaned runtime: cannot infer original credentials/rules; use restore or explicitly provide both verified sources'
            return 1
        fi
        if [ -z "${requested_device:-}" ] && [ -f "$FIREWALL" ]; then
            requested_device=$(sed -n 's/^ *iifname != "\([^"]*\)".*/\1/p' "$FIREWALL")
        fi
    fi
    if [ -n "$base" ]; then
        load_bundle "$base" && bundle_tool extract "$base" "$work" || return 1
        oldmode=$mode; priorport=$port; prioraddr=$address; oldrule=$work/rules
        if [ -f "$work/legacy" ]; then cp "$work/legacy" "$work/source-config"; fi
    fi
    mode=${requested_mode:-${mode:-transparent}}; failure_policy=${requested_policy:-${failure_policy:-fail-closed}}
    lan_device=${requested_device:-${lan_device:-}}
    if [ -z "$lan_device" ]; then lan_device=$(ubus call network.interface.lan status | jsonfilter -e '@.l3_device') || return 1; fi
    valid_dev "$lan_device" || { note 'cannot determine a valid LAN device; set --lan-device'; return 1; }
    desired=enabled; address=127.0.0.1; port=$PORT
    if [ "$mode" = proxy ]; then
        address=$(ip -4 addr show dev "$lan_device" scope global | awk '$1=="inet" {sub(/\/.*/, "", $2);print $2;exit}')
        [ -n "$address" ] || { note 'no IPv4 address on the saved LAN device'; return 1; }
        if [ "$oldmode" = proxy ]; then port=$priorport; else port=$SOCKS_PORT; fi
        port=${requested_port:-$port}
    elif [ -n "${requested_port:-}" ]; then note '--socks-port requires --mode proxy'; return 1; fi
    rules=${requested_rules:-$STATE/rules.txt}
    if [ -z "${requested_rules:-}" ] && { [ "$base" = "$work/base" ] || [ ! -f "$rules" ]; }; then rules=${oldrule:-$rules}; fi
    regular "$rules" && bounded "$rules" || { note 'rules file missing, too large or not regular; use --rules FILE'; return 1; }
    if [ -n "${profile:-}" ]; then
        if [ "$profile" = - ]; then
            dd bs=4096 count=257 of="$work/link" 2>/dev/null && [ "$(wc -c <"$work/link")" -le 1048576 ] ||
                { note 'stdin profile is too large'; return 1; }
        else bounded "$profile" && cat "$profile" >"$work/link" || { note 'profile unreadable or larger than 2 MiB'; return 1; }; fi
    fi
    if [ ! -f "$work/link" ] && [ ! -f "$work/legacy" ]; then note 'first apply needs --profile FILE or --profile -'; return 1; fi
    local CONFIG=$work/source-config profile_source='selected profile'
    generate_config || return 1
    make_bundle
}
apply_cmd() {
    build_apply || return 1
    if [ "$action" = check ]; then
        get_deps install && test_xray_config "$work/config.json" || { note 'Xray validation failed (diagnostic redacted)'; return 1; }
        printf 'Xray profile and routing configuration validated. No activation.\n'
        if apk --timeout 15 update >/dev/null; then geo_versions && xray_version || return 1; fi
        script_update
        return
    fi
    mkdir -p "$STATE" && capture_stock || return 1
    if command -v xray >/dev/null && [ -s "$ASSETS/geoip.dat" ] && [ -s "$ASSETS/geosite.dat" ]; then
        test_xray_config "$work/config.json" || { note 'Xray rejected candidate configuration; previous state retained'; return 1; }
    fi
    # Commit the whole desired generation in one rename, before changing runtime.
    if [ -n "${requested_rules:-}" ]; then atomic_file "$requested_rules" "$STATE/rules.txt" 600 || return 1; fi
    record_bundle "$work/new.bundle" || return 1
    rm -f "$ROUTE_PAUSED"
    repair_cmd install
}
restore_portable() {
    local src=$1 restore_evidence=$work/import
    bounded "$src" && bundle_tool normalize "$src" >"$work/import" && load_bundle "$work/import" ||
        { note 'not a supported xray-geo JSON backup (size, version, fields or content invalid)'; return 1; }
    preflight || return 1
    if [ -e "$CONFIG" ] && [ ! -f "$SAVED" ] && [ "$uci_kind" != managed ]; then
        note 'existing config.json without ownership: move it aside after review'; return 1
    fi
    bundle_tool extract "$work/import" "$work" || return 1
    if [ -f "$work/link" ]; then
        rules=$work/rules; profile_source='backup'; generate_config || { note 'invalid archived profile or rules'; return 1; }
    else cp "$work/legacy" "$work/config.json" || return 1; fi
    if command -v xray >/dev/null && [ -s "$ASSETS/geoip.dat" ] && [ -s "$ASSETS/geosite.dat" ]; then
        test_xray_config "$work/config.json" || { note 'archived Xray configuration failed validation'; return 1; }
    fi
    mkdir -p "$STATE" && capture_stock || return 1
    if [ -f "$SAVED" ]; then atomic_file "$SAVED" "$STATE/before-restore.json" 600 || return 1; fi
    atomic_file "$work/rules" "$STATE/rules.txt" 600 && record_bundle "$work/import" && repair_cmd install
}


transaction_paths() {
    printf '%s\n' "$ENGINE" "$STATE/engine.sha256" "$COMMAND" "$SAVED" "$CONFIG" "$STATE/rules.txt" \
        "$MODE" "$XRAY_UCI" "$UCI_BACKUP" "$BOOT_BACKUP" "$FIREWALL" "$ROUTE" "$HOTPLUG" "$MANAGER" "$KEEP" \
        "$START_LINK" "$STOP_LINK" "$RC/S99xray" "$RC/S18xray-geo-route" "$RC/K91xray-geo-route" \
        "$RC/S99xray-geo-route" "$RC/K89xray-geo-route" "$STATE/rules.before-migration.txt"
}
begin_update() {
    local src=$1 dest f n=0
    [ ! -e "$STATE/.update" ] || return 1
    dest=$(mktemp -d "$STATE/.update.XXXXXX") || return 1
    transaction_paths >"$work/paths"
    while IFS= read -r f; do
        n=$((n+1))
        if [ -L "$f" ]; then readlink "$f" >"$dest/$n.link" || return 1
        elif regular "$f"; then cp -p "$f" "$dest/$n.file" || return 1
        elif present "$f"; then return 1; fi
    done <"$work/paths"
    if managed_xray_pid >/dev/null 2>&1; then : >"$dest/was-running"; fi
    digest <"$src" >"$dest/candidate.sha256" && printf 'xray-geo-update-v2\n' >"$dest/format" &&
        mv "$dest" "$STATE/.update" || return 1
}
rollback_update() {
    local tx=$STATE/.update f n=0 link perm mode=transparent desired=disabled lan_device=lo eager=0
    [ -d "$tx" ] && [ ! -L "$tx" ] && regular "$tx/format" && [ "$(cat "$tx/format")" = xray-geo-update-v2 ] || return 1
    path_checks || return 1
    [ "$(classify_uci)" != foreign ] || { badpath "$XRAY_UCI" 'changed during update; automatic rollback refused'; return 1; }
    note 'rolling back interrupted/failed manager update'
    live_checks || return 1
    if regular "$tx/11.file"; then
        (FIREWALL=$tx/11.file; known_firewall) || return 1
    fi
    if [ -x /usr/sbin/nft ]; then
        stage_legacy_static_if_needed && close_legacy_gate && route_close_gate || return 1
    fi
    if [ -x "$MANAGER" ] && "$MANAGER" running >/dev/null 2>&1; then "$MANAGER" stop || return 1; fi
    if managed_xray_pid >/dev/null 2>&1; then stop_xray_process || return 1; fi
    if [ -s "$SAVED" ] && load_bundle "$SAVED" && [ "$mode" = transparent ] &&
       command -v ip >/dev/null && apk info -e ip-full >/dev/null 2>&1; then route_remove_owned || return 1; fi
    transaction_paths >"$work/paths"
    while IFS= read -r f; do
        n=$((n+1))
        if regular "$tx/$n.link"; then
            link=$(cat "$tx/$n.link")
            case "$f:$link" in
                "$COMMAND:$ENGINE"|"$RC/"*":../init.d/xray"|"$RC/"*":../init.d/xray-geo"|"$RC/"*":../init.d/xray-geo-route") ;;
                *) return 1;;
            esac
            safe_link "$f" "$link" || return 1
        elif regular "$tx/$n.file"; then
            perm=$(file_mode "$tx/$n.file") || return 1
            if [ -L "$f" ]; then rm "$f" || return 1; fi
            atomic_file "$tx/$n.file" "$f" "$perm" || return 1
        else rm -f "$f" || return 1; fi
    done <"$work/paths"
    # A v1.0–1.4.0 include embeds live TPROXY. Never reload it while the
    # process is stopped or policy routing is incomplete, including on rollback.
    if [ -f "$FIREWALL" ] && known_firewall && grep -Fq 'tproxy ip to 127.0.0.1:12347' "$FIREWALL"; then
        lan_device=$(sed -n 's/^ *iifname != "\([^"]*\)".*/\1/p' "$FIREWALL")
        valid_dev "$lan_device" || return 1
        eager=1; mode=transparent; failure_policy=fail-closed
        cp "$FIREWALL" "$work/eager.nft" && render_firewall >"$work/rollback.guard" &&
            atomic_file "$work/rollback.guard" "$FIREWALL" 644 || return 1
    fi
    if command -v fw4 >/dev/null; then fw4 check >/dev/null 2>&1 && fw4 reload >/dev/null 2>&1 || return 1; fi
    if [ -f "$tx/was-running" ] && [ "$(classify_uci)" = managed ] && [ -x "$XRAY_INIT" ]; then
        if [ "$(route_kind)" = legacy ]; then "$ROUTE" start || return 1; fi
        "$XRAY_INIT" start && wait_for_xray || return 1
    fi
    if [ "$eager" = 1 ]; then
        if [ -f "$tx/was-running" ] && route_rule_matches "$(route_rules)" legacy &&
           route_entry_matches "$(route_routes)" legacy && wait_for_xray; then
            atomic_file "$work/eager.nft" "$FIREWALL" 644 && fw4 check >/dev/null 2>&1 && fw4 reload >/dev/null 2>&1 || return 1
        else note 'previous legacy routing/listeners unavailable; fail-closed guard retained instead of restoring unsafe static TPROXY'; fi
    fi
    if [ -L "$START_LINK" ] && [ -x "$MANAGER" ]; then "$MANAGER" start || return 1
    elif [ "$(route_kind)" = v14 ] && [ -L "$RC/S99xray-geo-route" ]; then "$ROUTE" boot || return 1; fi
    rm -rf "$tx"
}
install_local() {
    local src installed relation engine_source outcome=0 legacy_pending=0
    src=$(readlink -f "$0") && regular "$src" && sh -n "$src" || return 1
    preflight || return 1
    installed=
    if [ -f "$COMMAND" ]; then installed=$(read_script_version "$COMMAND") || return 1; fi
    if [ -n "$installed" ]; then
        relation=$(compare_script_versions "$installed" "$VERSION")
        [ "$relation" != '>' ] || { note 'refusing automatic manager downgrade'; return 1; }
    fi
    mkdir -p "$STATE" || return 1
    desired=disabled; engine_source=$src
    if [ -s "$SAVED" ]; then load_bundle "$SAVED" || { note 'invalid saved configuration'; return 1; }
    elif [ -s "$CONFIG" ]; then
        legacy_bundle || { note 'original files unchanged; supply --state and/or --lan-device if their legacy values cannot be established'; return 1; }
        legacy_pending=1
    fi
    begin_update "$src" || return 1
    if [ "$legacy_pending" = 1 ] && ! commit_legacy; then outcome=1
    elif ! ensure_scaffold "$src"; then outcome=1
    elif [ -s "$SAVED" ] || [ -s "$CONFIG" ]; then
        repair_cmd install || outcome=1
    else
        if [ ! -f "$STATE/rules.txt" ]; then : >"$work/empty"; atomic_file "$work/empty" "$STATE/rules.txt" 600 || outcome=1; fi
        guard_orphan && verify_keep || outcome=1
    fi
    if [ "$outcome" = 0 ]; then rm -rf "$STATE/.update"; printf 'Installed xray-geo %s. Run xray-geo doctor.\n' "$VERSION"; return 0; fi
    rollback_update || { note 'update rollback incomplete; untouched journal retained; run doctor'; return 1; }
    note 'new manager did not pass verification; previous installation restored'; return 1
}
update_engine() {
    local candidate=$1 version=$2
    [ "$(head -n 1 "$candidate")" = '#!/bin/sh' ] && sh -n "$candidate" &&
        [ "$(sh "$candidate" --version)" = "xray-geo $version" ] || fail 'candidate failed syntax/version verification'
    # The candidate owns the single kernel lock for its whole migration and rollback.
    sh "$candidate" install
}
uninstall_v2() {
    local kind proof=0
    preflight || return 1
    if present "$SAVED"; then load_bundle "$SAVED" || { note 'invalid saved configuration, refusing destructive cleanup'; return 1; }; proof=1
    elif [ -s "$CONFIG" ]; then requested_state=disabled; legacy_bundle || return 1; record_bundle "$work/new.bundle" || return 1; proof=1
    else
        kind=$(route_kind)
        if [ "$uci_kind" = managed ] && { [ -f "$FIREWALL" ] || [ "$kind" = v14 ] || [ "$kind" = legacy ]; }; then
            proof=1
            if [ -f "$ROUTE" ]; then lan_device=$(route_device); else lan_device=$(sed -n 's/^ *iifname != "\([^"]*\)".*/\1/p' "$FIREWALL"); fi
            valid_dev "$lan_device" || return 1
        elif [ -f "$FIREWALL" ] || [ "$kind" != absent ] || [ "$uci_kind" = managed ]; then
            note 'orphaned runtime cannot be attributed; refusing to remove it'; return 1
        fi
    fi
    if [ -f "$SAVED" ]; then bundle_tool toggle "$SAVED" disabled >"$work/disabled" && record_bundle "$work/disabled" || return 1; fi
    desired=disabled; mode=${mode:-transparent}; lan_device=${lan_device:-lo}
    if [ -x "$MANAGER" ] && "$MANAGER" running >/dev/null 2>&1; then "$MANAGER" stop || return 1; fi
    if [ "$proof" = 1 ]; then
        deactivate_v2 || return 1
        if [ "$(classify_uci)" = managed ]; then
            if [ -f "$UCI_BACKUP" ]; then atomic_file "$UCI_BACKUP" "$XRAY_UCI" 600 || return 1
            else
                # Prior values unknown on early 1.x: leave a disabled package configuration.
                if regular "/rom$XRAY_UCI"; then atomic_file "/rom$XRAY_UCI" "$XRAY_UCI" 600 || return 1
                else
                    printf "config xray 'enabled'\n\toption enabled '0'\n\nconfig xray 'config'\n\toption confdir '%s'\n\tlist conffiles '%s/config.json'\n\toption datadir '%s'\n\toption dialer ''\n\toption format 'json'\n" "$DEFAULT_UCI" "$DEFAULT_UCI" "$ASSETS" >"$work/stock"
                    atomic_file "$work/stock" "$XRAY_UCI" 600 || return 1
                fi
            fi
            if [ -f "$BOOT_BACKUP" ] && [ "$(cat "$BOOT_BACKUP")" = enabled ] && [ -x "$XRAY_INIT" ]; then "$XRAY_INIT" enable || return 1; fi
        fi
    fi
    rc_links && rm -f "$RUN/active.generation" "$KEEP" "$MANAGER" "$HOTPLUG" "$ROUTE" "$ROUTE_PAUSED" "$COMMAND" "$ENGINE" \
        "$STATE/engine.sha256" "$UCI_BACKUP" "$BOOT_BACKUP" "$PACKAGES" || return 1
    if [ "${purge:-0}" = 1 ]; then rm -f "$SAVED" "$CONFIG" "$MODE" "$STATE/rules.txt" "$STATE/before-restore.json" "$STATE/rules.before-migration.txt"; rmdir "$STATE" 2>/dev/null || :; fi
    printf 'Manager removed; system packages kept. User configuration: %s.\n' "$(if [ "${purge:-0}" = 1 ]; then echo purged; else echo retained; fi)"
}
usage() {
    cat <<'HELP'
xray-geo  |  OpenWrt / IPv4 LAN
  apply [--profile FILE|-] [--rules FILE] [--mode transparent|proxy]
        [--lan-device DEVICE] [--socks-port PORT] [--failure-policy fail-closed|fail-open]
  check [same options]         validate; may install missing packages
  status | doctor              read-only state / detailed diagnostics, no secrets
  repair [--dry-run] [--state enabled|disabled] [--lan-device DEVICE]
                               repair own state; no implicit enable (migrate is an alias)
  backup FILE | restore FILE   private portable JSON archive (contains credentials)
  disable                      keep user data and stop automatic activation
  uninstall [--purge]          retain profiles by default; never remove system packages
  update                       update manager from main with validation and rollback
  install [--state enabled|disabled] [--lan-device DEVICE]   install this local script
  geo-version | geo-update     inspect or explicitly upgrade APK geodata
  xray-update                  explicitly upgrade the APK-managed core
  show-config                  print full active JSON INCLUDING credentials
  --version | --help
First apply needs a VLESS XHTTP profile; one link per line. Rules default to
/etc/xray-geo/rules.txt. Default transparent failure policy: fail-closed.
HELP
}
[ "$#" -gt 0 ] || { usage; exit 1; }
action=$1; shift
case "$action" in
    --version) [ "$#" = 0 ] || fail 'unexpected argument'; printf 'xray-geo %s\n' "$VERSION"; exit;;
    -h|--help) usage; exit;;
    migrate) action=repair;;
    apply|check|install|repair|backup|restore|disable|uninstall|update|geo-version|geo-update|xray-update|show-config|status|doctor|supervise|tick|hotplug|route-event|route-start|route-stop|route-watch) ;;
    *) usage; exit 1;;
esac
requested_state= requested_device= requested_mode= requested_policy= requested_port= requested_rules= profile=
dry=0; purge=0; archive=; desired=; mode=; lan_device=; failure_policy=fail-closed; address=; port=
if [ "$action" = backup ] || [ "$action" = restore ]; then [ "$#" = 1 ] || fail 'specify one archive filename'; archive=$1; shift; fi
while [ "$#" -gt 0 ]; do
    case "$action:$1" in
        repair:--dry-run) dry=1; shift; continue;;
        uninstall:--purge) purge=1; shift; continue;;
        route-event:hotplug) shift; continue;;
    esac
    [ "$#" -ge 2 ] || fail 'missing option value'
    case "$action:$1" in
        apply:--profile|check:--profile) profile=$2;;
        apply:--rules|check:--rules) requested_rules=$2;;
        apply:--mode|check:--mode) case "$2" in proxy|transparent) requested_mode=$2;; *) fail 'invalid mode';; esac;;
        apply:--failure-policy|check:--failure-policy) case "$2" in fail-open|fail-closed) requested_policy=$2;; *) fail 'invalid failure policy';; esac;;
        apply:--socks-port|check:--socks-port) case "$2" in ''|*[!0-9]*) fail 'invalid port';; esac
            [ "${#2}" -le 5 ] && [ "$2" -ge 1 ] && [ "$2" -le 65535 ] || fail 'invalid port'; requested_port=$2;;
        apply:--lan-device|check:--lan-device|install:--lan-device|repair:--lan-device|uninstall:--lan-device|disable:--lan-device)
            valid_dev "$2" || fail 'invalid device'; requested_device=$2;;
        install:--state|repair:--state) case "$2" in enabled|disabled) requested_state=$2;; *) fail 'expected enabled or disabled';; esac;;
        *) fail 'unexpected option (see --help)';;
    esac
    shift 2
done
[ "$(id -u)" = 0 ] || fail 'run as root'
if [ "$action" = backup ] && [ -f "$SAVED" ]; then
    core_missing=
    if ! command -v ucode >/dev/null || ! ucode -S -e 'import { readfile } from "fs";' >/dev/null 2>&1; then core_missing='ucode/ucode-mod-fs'; fi
else core_missing=$(base_missing); fi
if [ -n "$core_missing" ]; then
    for pkg in $core_missing; do printf 'dependency missing: %s\n' "$pkg" >&2; done
    case "$action" in
        repair) [ "$dry" = 0 ] || { printf 'Read-only plan: run repair to restore the missing base tools.\n'; exit 1; };;
        install|apply|restore|check) ;;
        supervise|route-watch) ;; # Keep the no-network monitor alive; tick reports the missing base tools.
        *) printf 'status: dependency missing; run xray-geo repair\n'; exit 1;;
    esac
fi
case "$action" in
    doctor|status) diagnose "$action"; exit;;
    repair) if [ "$dry" = 1 ]; then plan; exit; fi;;
    show-config)
        managed_xray_pid >/dev/null && regular "$CONFIG" || fail 'managed Xray is not running'
        ucode -S -e 'import { readfile } from "fs"; printf("%.2J\n",json(readfile(ARGV[0])));' "$CONFIG"; exit;;
    supervise|route-watch)
        previous=initial
        while :; do
            if message=$("$ENGINE" tick 2>&1); then message=ready; fi
            if [ "$message" != "$previous" ]; then
                case "$message" in ready) log 'runtime ready';; *) log 'runtime degraded; run xray-geo doctor';; esac
                previous=$message
            fi
            sleep 5
        done;;
esac
work=$(mktemp -d /tmp/xray-geo.XXXXXX) || fail 'cannot create private working directory'
compat_guard=0
cleanup() {
    if [ "$compat_guard" = 1 ]; then rm -f /var/lock/xray-geo.lock/.v2-owner; rmdir /var/lock/xray-geo.lock 2>/dev/null || :; fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
if [ "$action" = update ]; then script_update; exit; fi
command -v flock >/dev/null || fail 'BusyBox flock (or package flock) required for safe recovery'
mkdir -p /var/lock
# Kernel releases this advisory lock even on SIGKILL. Never unlink the inode.
exec 9>/var/lock/xray-geo-v2.lock
if ! flock -n 9; then
    case "$action" in tick|hotplug|route-event) exit 0;; esac
    fail 'another xray-geo invocation is active; retry shortly'
fi
if [ -d /var/lock/xray-geo.lock ]; then
    if [ -f /var/lock/xray-geo.lock/.v2-owner ] && [ "$(cat /var/lock/xray-geo.lock/.v2-owner)" = xray-geo-v2-bridge ]; then
        rm /var/lock/xray-geo.lock/.v2-owner && rmdir /var/lock/xray-geo.lock || fail 'stale migration lock has unexpected contents'
    else fail 'legacy mkdir lock exists: confirm no pre-1.5 command is running before removing the empty /var/lock/xray-geo.lock'; fi
fi
if [ -n "$core_missing" ]; then bootstrap_base "$core_missing" || fail 'could not restore required OpenWrt tools; no activation'; fi
case "$(route_kind)" in
    v14|legacy)
        mkdir /var/lock/xray-geo.lock 2>/dev/null || fail 'legacy routing command active; retry shortly'
        compat_guard=1; printf 'xray-geo-v2-bridge\n' >/var/lock/xray-geo.lock/.v2-owner;;
esac
if [ -d "$STATE/.update" ]; then
    rollback_update || fail 'unfinished update could not be rolled back safely'
    case "$action" in tick|hotplug|route-event) exit 0;; esac
fi
case "$action" in
    install) install_local;;
    check|apply) apply_cmd;;
    backup) portable_backup "$archive";;
    restore) restore_portable "$archive";;
    repair) note 'checking saved installation'; repair_cmd install;;
    disable)
        requested_state=disabled; repair_cmd check || fail 'disable incomplete; run doctor'
        if [ -x "$MANAGER" ] && "$MANAGER" running >/dev/null 2>&1; then "$MANAGER" stop; fi
        printf 'Managed Xray disabled; profiles retained.\n';;
    uninstall) uninstall_v2;;
    geo-version) apk --timeout 15 update >/dev/null && geo_versions;;
    xray-update|geo-update)
        preflight || exit 1
        if [ -f "$SAVED" ]; then load_bundle "$SAVED" || exit 1; fi
        if [ "$mode" = transparent ] && [ "$desired" = enabled ]; then route_close_gate || exit 1; fi
        if [ "$action" = xray-update ]; then xray_update; else geo_update; fi
        if [ -f "$SAVED" ]; then repair_cmd check; fi;;
    route-stop)
        load_bundle "$SAVED" && [ "$desired:$mode" = enabled:transparent ] && preflight || exit 1
        : >"$ROUTE_PAUSED"; route_close_gate && route_remove_owned;;
    route-start)
        load_bundle "$SAVED" && [ "$desired:$mode" = enabled:transparent ] && preflight || exit 1
        rm -f "$ROUTE_PAUSED"; reconcile check;;
    tick|hotplug|route-event)
        [ -f "$SAVED" ] || exit 0
        load_bundle "$SAVED" || fail 'invalid or unsupported saved configuration'
        if [ "$desired" = disabled ]; then
            if [ "$action" = hotplug ] || disabled_runtime_dirty; then
                reconcile check || exit 1
                # Stop the old monitor only after owned sockets, routes, guard and
                # rc.d links have been removed; a SIGKILL never leaves a stale lock.
                if [ -x "$MANAGER" ] && "$MANAGER" running >/dev/null 2>&1; then "$MANAGER" stop || exit 1; fi
            fi
            exit 0
        fi
        # The fast path never mutates network state. Every repair below independently
        # rechecks ownership, policy and PID-owned sockets while holding the same lock.
        if [ -x "$COMMAND" ] && [ -x "$MANAGER" ] && [ -f "$HOTPLUG" ] && [ -f "$KEEP" ] &&
           [ -L "$START_LINK" ] && [ -L "$STOP_LINK" ] && [ -f "$FIREWALL" ] &&
           [ "$(classify_uci)" = managed ] && guard_present && healthy_listeners && generation_current &&
           { [ "$mode" = proxy ] || { [ -f "$ROUTE" ] && route_ready && gate_present; }; }; then
            [ "$action" != hotplug ] || start_monitor; exit 0
        fi
        result=0
        reconcile check || result=1
        if [ "$action" = hotplug ]; then start_monitor || result=1; fi
        exit "$result";;
esac
