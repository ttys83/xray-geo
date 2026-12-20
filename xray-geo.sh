#!/bin/sh
# OpenWrt 25.12 / IPv4 transparent LAN proxy.
set -eu
umask 077

VERSION=1.3.0
STATE=/etc/xray-geo
CONFIG=$STATE/config.json
COMMAND=/usr/bin/xray-geo
PACKAGES=$STATE/installed-packages
UCI_BACKUP=$STATE/xray.uci-before
BOOT_BACKUP=$STATE/xray.boot-before
ASSETS=/usr/share/xray
FIREWALL=/etc/nftables.d/95-xray-geo.nft
ROUTE=/etc/init.d/xray-geo-route
XRAY_INIT=/etc/init.d/xray
XRAY_UCI=/etc/config/xray
PORT=12347

fail() { printf '%s\n' "xray-geo: $*" >&2; exit 1; }
usage() {
    printf 'Usage: %s check|apply [--rules FILE] [--profile FILE|-] [--lan-device DEVICE]\n' "${0##*/}"
    printf '       %s update|geo-version|geo-update|status|show-config|disable|uninstall\n' "${0##*/}"
    printf '       %s --version\n' "${0##*/}"
    cat <<'HELP'
Rules default to /etc/xray-geo/rules.txt. Use --profile on the first run.
Use one rule per line: example.org, domain:example.org, geosite:youtube or geoip:de.
A profile contains vless:// XHTTP links, one per line. '-' reads from standard input.
Two or more distinct profiles are used in round-robin order for matching traffic.
Without --profile, the existing managed profile is reused.
check installs missing dependencies and validates without activating the proxy.
It also checks GitHub and offers to install a newer version in an interactive terminal.
update installs a newer xray-geo script from GitHub.
geo-version refreshes APK indexes and compares installed and repository geodata versions.
geo-update upgrades GeoIP and GeoSite from APK and reloads a running managed Xray.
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

    # Ignore termination while moving the include and reloading the firewall.
    trap '' HUP INT TERM
    remove_firewall
    if [ -x "$ROUTE" ]; then
        "$ROUTE" stop
        "$ROUTE" disable
    fi
    if [ "$managed" = 1 ] && [ -x "$XRAY_INIT" ]; then
        if "$XRAY_INIT" running; then "$XRAY_INIT" stop; fi
        "$XRAY_INIT" disable
    fi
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
    rm -f "$ROUTE" "$CONFIG" "$STATE/rules.txt"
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
    local name=$1 file=$2 package=$3 resolved version comparison relation available result digest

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

wait_for_xray() {
    local attempt=0 port_hex
    port_hex=$(printf '%04X' "$PORT")
    while [ "$attempt" -lt 15 ]; do
        if awk -v port="$port_hex" '$2 == "0100007F:" port && $4 == "0A" { found = 1 } END { exit !found }' /proc/net/tcp; then
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 1
    done
    return 1
}

geo_update() {
    local package file resolved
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
            "$XRAY_INIT" restart && wait_for_xray || fail 'geodata packages updated; Xray did not resume listening after restart'
            printf '%s\n' 'Xray restarted with the installed geodata'
        fi
    fi
    geo_versions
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
    check|apply|update|geo-version|geo-update|status|show-config|disable|uninstall) ;;
    *) usage; exit 1 ;;
esac
rules=$STATE/rules.txt
profile=
lan_device=
while [ "$#" -gt 0 ]; do
    [ "$action" = check ] || [ "$action" = apply ] || fail 'unexpected argument'
    [ "$#" -ge 2 ] || fail "missing value for $1"
    case "$1" in
        --rules) rules=$2 ;;
        --profile) profile=$2 ;;
        --lan-device) lan_device=$2 ;;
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

if [ "$action" = status ]; then
    if [ -f "$FIREWALL" ]; then
        /usr/sbin/nft list chain inet fw4 xray_geo_prerouting
        ip -4 rule show pref 90
        "$XRAY_INIT" status
    else
        printf '%s\n' 'LAN interception disabled'
    fi
    exit
fi

lock=/var/lock/xray-geo.lock
mkdir -p /var/lock
mkdir "$lock" 2>/dev/null || fail "another invocation holds $lock"
work=
trap 'if [ -n "$work" ]; then rm -rf "$work"; fi; rmdir "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$action" = show-config ]; then
    service=$(ubus call service list '{"name":"xray"}') || fail 'could not query the Xray service'
    running=$(jsonfilter -s "$service" -e '@.xray.instances.xray.running') ||
        fail 'Xray service is not running'
    [ "$running" = true ] || fail 'Xray service is not running'

    args=$(jsonfilter -s "$service" -e '@.xray.instances.xray.command[*]') ||
        fail 'could not read the Xray service command'
    # Match the single-file invocation generated by the OpenWrt init script.
    expected=$(printf '%s\n' /usr/bin/xray run -config "$CONFIG" -format json)
    [ "$args" = "$expected" ] || fail 'the running Xray service does not use the managed configuration'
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

if [ "$action" = uninstall ]; then
    uninstall
    exit
fi

if [ "$action" = geo-update ]; then
    geo_update
    exit
fi

if [ "$action" = disable ]; then
    [ -f "$CONFIG" ] || fail 'no managed Xray configuration found'
    [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ] || fail 'Xray no longer uses the managed configuration'
    remove_firewall
    "$ROUTE" disable
    "$ROUTE" stop
    "$XRAY_INIT" disable
    "$XRAY_INIT" stop
    printf '%s\n' 'LAN interception disabled'
    exit
fi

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

set --
command -v xray >/dev/null || set -- "$@" xray-core
[ -s "$ASSETS/geoip.dat" ] || set -- "$@" v2ray-geoip
[ -s "$ASSETS/geosite.dat" ] || set -- "$@" v2ray-geosite
apk info -e ip-full >/dev/null 2>&1 || set -- "$@" ip-full
apk info -e kmod-nft-tproxy >/dev/null 2>&1 || set -- "$@" kmod-nft-tproxy
if [ "$#" -gt 0 ]; then
    apk update
    install_missing_packages "$@"
fi
# apk add leaves installed packages alone even when a managed asset was deleted.
repair_missing_geodata
[ -x "$XRAY_INIT" ] && [ -f "$XRAY_UCI" ] || fail 'standard OpenWrt Xray service missing'

# Pass credentials via a private file, never via process arguments.
profile_source=${profile:-$CONFIG}
if [ "$profile_source" = - ]; then profile_source='standard input'; fi
ucode -S - "$work/link" "$rules" "$CONFIG" "$PORT" "$profile_source" > "$work/config.json" <<'UCODE'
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
print(sprintf('%J\n', {
    log: { loglevel: 'warning' },
    inbounds: [{
        tag: 'lan', listen: '127.0.0.1', port: int(ARGV[3]), protocol: 'dokodemo-door',
        settings: { network: 'tcp,udp', followRedirect: true },
        sniffing: { enabled: true, destOverride: ['http', 'tls', 'quic'], routeOnly: true },
        streamSettings: { sockopt: { tproxy: 'tproxy' } }
    }],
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
if [ "$action" = check ]; then
    printf '%s\n' 'Xray profile and geo rules validated'
    result=0
    geo_versions refresh-if-missing || result=$?
    script_update
    exit "$result"
fi

boot_state=disabled
if "$XRAY_INIT" enabled; then boot_state=enabled; fi
if [ -f "$CONFIG" ]; then
    [ "$(uci -q get xray.config.conffiles || :)" = "$CONFIG" ] || fail 'Xray no longer uses the managed configuration'
else
    [ "$(uci -q get xray.enabled.enabled || :)" = 0 ] && ! "$XRAY_INIT" running || fail 'an existing Xray service is configured; review it before applying'
    [ ! -e "$FIREWALL" ] && [ ! -e "$ROUTE" ] || fail 'managed firewall or routing path already exists'
    mkdir -p "$STATE"
    printf '%s\n' "$boot_state" > "$BOOT_BACKUP"
    cp -p "$XRAY_UCI" "$UCI_BACKUP.new"
    mv -f "$UCI_BACKUP.new" "$UCI_BACKUP"
fi

cat > "$work/firewall.new" <<NFT
chain xray_geo_prerouting {
    type filter hook prerouting priority mangle + 5; policy accept;
    iifname != "$lan_device" return
    meta nfproto != ipv4 return
    fib daddr type local return
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } return
    udp dport 53 return
    tcp dport 53 return
    meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:$PORT meta mark set meta mark | 0x40000000 counter accept
    meta l4proto { tcp, udp } counter drop
}
NFT

cat > "$work/route.new" <<ROUTE_DEVICE
#!/bin/sh /etc/rc.common
lan_device='$lan_device'
ROUTE_DEVICE
cat >> "$work/route.new" <<'ROUTE_SCRIPT'
START=18
STOP=91

priority=90
mark=0x40000000
route_table=190

has_rule() {
    ip -4 rule show pref "$priority" |
        grep -F " iif $lan_device " |
        grep -F " fwmark $mark/$mark " |
        grep -Eq "lookup $route_table([[:space:]]|$)"
}

start() {
    if ! has_rule; then
        if [ -n "$(ip -4 rule show pref "$priority")" ] ||
           [ -n "$(ip -4 route show table "$route_table" 2>/dev/null)" ]; then
            echo 'xray-geo: policy priority or routing table already in use' >&2
            return 1
        fi
    fi
    ip -4 route replace local 0.0.0.0/0 dev lo table "$route_table" || return 1
    # Only incoming packets should use the local-delivery table.
    if ! has_rule && ! ip -4 rule add pref "$priority" iif "$lan_device" fwmark "$mark/$mark" table "$route_table"; then
        ip -4 route del local 0.0.0.0/0 dev lo table "$route_table"
        return 1
    fi
}

stop() {
    if has_rule; then
        if ip -4 route show table "$route_table" 2>/dev/null |
            grep -Eq '^local (default|0\.0\.0\.0/0) dev lo([[:space:]]|$)'; then
            ip -4 route del local 0.0.0.0/0 dev lo table "$route_table" || return 1
        fi
        ip -4 rule del pref "$priority" iif "$lan_device" fwmark "$mark/$mark" table "$route_table" || return 1
    fi
}
ROUTE_SCRIPT

cat > "$work/uci.new" <<UCI
config xray 'enabled'
    option enabled '1'

config xray 'config'
    list conffiles '$CONFIG'
    option datadir '$ASSETS'
    option format 'json'
UCI

save() { if [ -f "$1" ]; then cp -p "$1" "$work/$2.old"; fi; }
restore() {
    if [ -f "$work/$2.old" ]; then
        cp -p "$work/$2.old" "$1"
    else
        rm -f "$1"
    fi
}
install_file() {
    cp "$1" "$2.new" && chmod "$3" "$2.new" && mv -f "$2.new" "$2"
}

save "$CONFIG" config
save "$XRAY_UCI" uci
save "$ROUTE" route
save "$FIREWALL" firewall
was_active=0
[ ! -f "$FIREWALL" ] || was_active=1
rollback() {
    trap '' INT TERM
    restore "$FIREWALL" firewall
    fw4 reload || printf '%s\n' 'xray-geo: firewall rollback reload failed' >&2
    if [ "$was_active" = 0 ]; then
        "$XRAY_INIT" stop || :
        "$XRAY_INIT" disable || :
        if [ -x "$ROUTE" ]; then "$ROUTE" stop || :; "$ROUTE" disable || :; fi
    fi
    restore "$XRAY_UCI" uci
    if [ "$boot_state" = enabled ]; then "$XRAY_INIT" enable || :; fi
    restore "$CONFIG" config
    restore "$ROUTE" route
    if [ "$was_active" = 1 ]; then "$XRAY_INIT" restart || :; fi
    fail 'applying configuration failed; previous files restored'
}

activate() {
    mkdir -p "$STATE" || return 1
    install_file "$work/config.json" "$CONFIG" 600 || return 1
    install_file "$work/uci.new" "$XRAY_UCI" 600 || return 1
    install_file "$work/route.new" "$ROUTE" 755 || return 1
    install_file "$work/firewall.new" "$FIREWALL" 644 || return 1
    fw4 check || return 1
    "$ROUTE" start && "$ROUTE" enable || return 1
    if "$XRAY_INIT" running; then
        "$XRAY_INIT" restart || return 1
    else
        "$XRAY_INIT" start || return 1
    fi
    wait_for_xray && "$XRAY_INIT" enable && fw4 reload
}

trap rollback INT TERM
activate || rollback
printf '%s\n' "Xray LAN interception enabled on $lan_device"
