#!/bin/bash
set -euo pipefail

# Prepare the downloads directory with scripts/prepare-netbird-server.sh.
# Run with the prebuilt x86 image on the host or with the local image in kas.
ONEKVM_DISTRO_DIR=${ONEKVM_DISTRO_DIR:-/repo}
# shellcheck source=/dev/null
source "$ONEKVM_DISTRO_DIR/scripts/x86/qemu-lib.sh"

MACHINE=${MACHINE:-onekvm-qemux86-64}
BUILD_DIR=${KAS_BUILD_DIR:-/work/build-qemux86-64}
deploy_dir=${DEPLOY_DIR_IMAGE:-$BUILD_DIR/tmp/deploy/images/$MACHINE}
results_root=${ONEKVM_TEST_RESULTS_DIR:-/work/test-results}
version=$(python3 "$(dirname "$0")/../scripts/check-netbird-version.py" --print-version)
server_bin=${NETBIRD_SERVER_BIN:-${ONEKVM_DOWNLOADS_DIR:-/work/downloads}/netbird-server-$version-linux-amd64}
image_prefix="$deploy_dir/onekvm-image-$MACHINE.rootfs"
ipk_dir="$BUILD_DIR/tmp/deploy/ipk"
prebuilt_ipk_dir=${ONEKVM_PREBUILT_IPK_DIR:-}
# The x86 image trusts this feed origin for signed distribution packages.
feed_port=8080
server_port=18181
server_url="http://127.0.0.1:$server_port"
management_url="http://10.0.2.2:$server_port"
peer_hostname=onekvm-netbird-ci
# The extension host runs controller-managed instances under its helper unit.
runtime_unit=onekvm-extension-netbird@helper.service

mkdir -p "$results_root"
results_dir=$(mktemp -d "$results_root/oe-x86-netbird-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
test_disk="$results_dir/netbird.rootfs.wic.qcow2"
fixture_dir=$(mktemp -d)
feed_dir="$fixture_dir/feed"
feed_pid=
server_pid=
boot_number=0
stage=prerequisites

cleanup() {
    local exit_code=$?
    if (( exit_code != 0 )); then
        printf 'result=FAIL\nstage=%s\n' "$stage" >"$results_dir/summary.txt"
        if [[ -n "$qemu_pid" ]]; then
            guest "systemctl --failed; systemctl status '$runtime_unit' --no-pager; journalctl -b -u '$runtime_unit' -u onekvm-extension-host.service --no-pager -n 250" \
                >"$results_dir/guest-failure.log" 2>&1 || true
            if [[ "$stage" == boot-and-install ]]; then
                guest 'opkg -V4 --noaction install onekvm-extension-netbird' \
                    >"$results_dir/opkg-failure.log" 2>&1 || true
            fi
        fi
        echo "FAIL: $stage" >&2
    fi
    cleanup_test || true
    for pid in "$server_pid" "$feed_pid"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf -- "$fixture_dir" "$test_disk"
    echo "results=$results_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
    echo "$*" >&2
    exit 1
}

wait_until() {
    local seconds=$1 description=$2
    shift 2
    local deadline=$((SECONDS + seconds))
    until "$@"; do
        (( SECONDS < deadline )) || fail "Timed out waiting for $description"
        sleep 1
    done
}

find_ipk() {
    local pattern=$1 directory ipk
    shift
    for directory in "$@"; do
        [[ -d "$directory" ]] || continue
        ipk=$(find "$directory" -mindepth 2 -maxdepth 2 -type f -name "$pattern" | sort -V | tail -n 1)
        if [[ -n "$ipk" ]]; then
            printf '%s\n' "$ipk"
            return
        fi
    done
}

prepare_feed() {
    local metadata extension runtime package_version module_artifact module ipk
    metadata=$(find_ipk 'onekvm-feed-metadata_*_all.ipk' "$prebuilt_ipk_dir" "$ipk_dir")
    extension=$(find_ipk "onekvm-extension-netbird_${version}-*_x86_64*.ipk" "$ipk_dir")
    [[ -n "$metadata" && -n "$extension" ]] || fail 'Missing feed metadata or x86 NetBird extension IPK'
    package_version=${extension##*/onekvm-extension-netbird_}
    runtime="$(dirname "$extension")/netbird_$package_version"
    [[ -s "$runtime" ]] || fail "Missing matching NetBird client IPK: $runtime"
    mkdir -p "$feed_dir"
    # opkg 0.9 truncates long cache basenames, including the .ipk suffix.
    # Use the package names for this feed, which has one version per package.
    cp "$metadata" "$feed_dir/onekvm-feed-metadata.ipk"
    cp "$extension" "$feed_dir/onekvm-extension-netbird.ipk"
    cp "$runtime" "$feed_dir/netbird.ipk"
    # The x86 image includes the dedicated-account provider, netfilter and base
    # modules. WireGuard and its dependencies come from the same kernel.
    module_artifact=$(awk '$1 == "onekvm-kernel-module-netfilter" { print $3 "_" $2 ".ipk" }' "$image_prefix.manifest")
    [[ -n "$module_artifact" ]] || fail 'Cannot determine the image kernel module package version'
    for module in wireguard ip-tunnels storage-core; do
        ipk=$(find_ipk "onekvm-kernel-module-${module}_$module_artifact" "$prebuilt_ipk_dir" "$ipk_dir")
        [[ -n "$ipk" ]] || fail "Missing $module IPK for the image kernel"
        cp "$ipk" "$feed_dir/onekvm-kernel-module-$module.ipk"
    done
    make_opkg_index "$feed_dir"
    sign_test_feed "$feed_dir"
}

start_server() {
    local auth_secret
    auth_secret=$(openssl rand -hex 32)
    cat >"$fixture_dir/config.yaml" <<EOF
server:
  listenAddress: "0.0.0.0:$server_port"
  exposedAddress: "$management_url"
  metricsPort: 18182
  healthcheckAddress: "127.0.0.1:18183"
  stunPorts: [18184]
  logFile: console
  authSecret: "$auth_secret"
  dataDir: "$fixture_dir"
  disableAnonymousMetrics: true
  auth:
    issuer: "$server_url/oauth2"
    dashboardRedirectURIs: ["$server_url/nb-auth"]
    cliRedirectURIs: ["http://localhost:53000/"]
  store:
    engine: sqlite
EOF
    NB_DISABLE_GEOLOCATION=true NB_SETUP_PAT_ENABLED=true "$server_bin" --config "$fixture_dir/config.yaml" \
        >"$results_dir/netbird-server.log" 2>&1 &
    server_pid=$!
    wait_until 30 'NetBird server' curl -fs --max-time 2 -o /dev/null "$server_url/api/instance"
    python3 - "$server_url" "$fixture_dir" "$management_url" "$peer_hostname" <<'PY'
import json
import secrets
import sys
from pathlib import Path
from urllib.request import Request, urlopen

server_url, directory, management_url, hostname = sys.argv[1:]
directory = Path(directory)


def post(path, body, token=None):
    headers = {"Content-Type": "application/json"}
    if token is not None:
        headers["Authorization"] = "Token " + token
    request = Request(server_url + path, json.dumps(body).encode(), headers)
    with urlopen(request, timeout=10) as response:
        return json.load(response)


owner = post("/api/setup", {
    "name": "OneKVM test owner", "email": "netbird-ci@example.test",
    "password": "Fixture-" + secrets.token_hex(16), "create_pat": True,
})
token = owner["personal_access_token"]
key = post("/api/setup-keys", {
    "name": "OneKVM x86 test", "type": "reusable", "expires_in": 3600,
    "auto_groups": [], "usage_limit": 0,
}, token)
(directory / "api-header").write_text("Authorization: Token " + token + "\n")
(directory / "enrollment.json").write_text(json.dumps({"settings": {
    "management_url": management_url, "hostname": hostname,
    "setup_key": key["key"], "wireguard_port": 51820,
}}))
PY
}

start_vm() {
    boot_number=$((boot_number + 1))
    start_qemu "$test_disk" "$qemuboot" "$results_dir/qemu-$boot_number.log"
    wait_for_healthy_slot '' 900
    guest "set -eu
        grep -q ' /mnt/.rofs squashfs ro[, ]' /proc/mounts
        curl -kfsS --max-time 5 -o /dev/null https://127.0.0.1/api/auth/status
        curl -fsS --max-time 5 -o /dev/null '$management_url/api/instance'"
}

check_identity() {
    guest "sh -s -- '$runtime_unit'" <<'SH'
set -eu
unit=$1
account=$(systemctl show -p User --value "$unit")
test -n "$account"
uid=$(id -u "$account")
test "$uid" -ne 0
awk -F: -v name="$account" '$1 == name && $5 == "OneKVM extension netbird" { found=1 } END { exit !found }' /etc/passwd
group=$(systemctl show -p ControlGroup --value "$unit")
test -n "$group"
processes=$(find "/sys/fs/cgroup$group" -name cgroup.procs -exec cat {} +)
controller=
daemon=
for pid in $processes; do
    case $(readlink "/proc/$pid/exe") in
        */onekvm-netbird-controller) controller=$pid ;;
        /usr/bin/netbird) daemon=$pid ;;
        *) continue ;;
    esac
    test "$(awk '$1 == "Uid:" { print $3 }' "/proc/$pid/status")" -eq "$uid"
done
test -n "$controller"
test -n "$daemon"
printf 'account=%s uid=%s controller_pid=%s daemon_pid=%s\n' "$account" "$uid" "$controller" "$daemon"
SH
}

check_status() {
    local expected=$1 output=$2
    guest 'onekvm-extension invoke netbird status' </dev/null >"$output" || return 1
    python3 - "$expected" "$management_url" "$output" <<'PY'
import ipaddress
import json
import sys

expected, management_url, path = sys.argv[1:]
with open(path) as status_file:
    status = json.load(status_file)
if not status["online"] or status["daemonStatus"] != expected:
    sys.exit(1)
if expected == "Connected":
    if not status["managementConnected"] or status["managementURL"] != management_url:
        sys.exit(1)
    ip = ipaddress.ip_interface(status["netbirdIp"]).ip
    if ip not in ipaddress.ip_network("100.64.0.0/10"):
        sys.exit(1)
    print(ip)
elif status["managementConnected"]:
    sys.exit(1)
PY
}

check_peer() {
    local label=$1 expected_ip=$2
    curl -fsS --max-time 5 -H "@$fixture_dir/api-header" "$server_url/api/peers" \
        >"$results_dir/peers-$label.json" || return 1
    python3 - "$results_dir/peers-$label.json" "$expected_ip" "$peer_hostname" "$version" <<'PY'
import json
import sys

path, expected_ip, hostname, expected_version = sys.argv[1:]
with open(path) as peers_file:
    peers = json.load(peers_file)
if len(peers) != 1:
    sys.exit(1)
peer, = peers
if not peer["connected"] or peer["ip"] != expected_ip or peer["name"] != hostname or not peer["id"]:
    sys.exit(1)
if peer.get("version") != expected_version:
    sys.exit(f"Expected NetBird peer {expected_version}, got {peer.get('version')}")
print(peer["id"])
PY
}

verify_connection() {
    local label=$1 ip
    wait_until 90 'NetBird connection' check_status Connected "$results_dir/status-$label.json" \
        >"$results_dir/ip-$label.txt"
    ip=$(cat "$results_dir/ip-$label.txt")
    guest "ip -4 -o addr show dev wt0 | awk '{print \$4}' | cut -d / -f 1 | grep -Fx -- '$ip'"
    wait_until 30 'online peer in the NetBird API' check_peer "$label" "$ip" \
        >"$results_dir/peer-id-$label.txt"
}

[[ -x "$server_bin" ]] || fail "Missing NetBird server binary: $server_bin (run scripts/prepare-netbird-server.sh on the host)"
for artifact in "$image_prefix.wic.qcow2" "$image_prefix.qemuboot.conf" "$image_prefix.manifest"; do
    [[ -s "$artifact" ]] || fail "Missing QEMU image artifact: $artifact"
done
qemuboot=$(readlink -f "$image_prefix.qemuboot.conf")

stage=prepare-signed-feed
prepare_feed
python3 -m http.server "$feed_port" --bind 0.0.0.0 --directory "$feed_dir" \
    >"$results_dir/feed.log" 2>&1 &
feed_pid=$!
wait_until 10 'signed feed' curl -fs --max-time 2 -o /dev/null "http://127.0.0.1:$feed_port/Packages.asc"

stage=bootstrap-netbird-server
start_server

stage=boot-and-install
echo '[1/4] Boot OneKVM and install NetBird from the signed feed'
prepare_test_image "$(readlink -f "$image_prefix.wic.qcow2")" "$test_disk"
start_vm
install_test_feed_trust
guest "set -eu
    grep -qx 'option check_signature 1' /etc/opkg/opkg.conf
    printf '%s\n' 'src/gz onekvm-metadata http://10.0.2.2:$feed_port' \
        'src/gz onekvm-extensions http://10.0.2.2:$feed_port' >/etc/opkg/onekvm-feed.conf
    rm -f /data/pkg-state/opkg/lists/* /run/onekvm/opkg-update.json
    onekvm-extension install onekvm-extension-netbird
    onekvm-extension validate netbird
    onekvm-extension enable netbird"
wait_until 30 'NetBird service' guest "systemctl is-active --quiet '$runtime_unit'"
extension_version=$(guest 'opkg status onekvm-extension-netbird' | sed -n 's/^Version: //p')
runtime_version=$(guest 'opkg status netbird' | sed -n 's/^Version: //p')
[[ $extension_version == "1:$version-"* && $runtime_version == "$extension_version" ]] ||
    fail "Expected matching 1:$version packages, got extension=$extension_version runtime=$runtime_version"
client_version=$(guest 'netbird version')
[[ $client_version == "$version" ]] || fail "Expected NetBird $version, got $client_version"
guest 'onekvm-extension health netbird'
wait_until 20 'dedicated NetBird controller and daemon' check_identity >"$results_dir/runtime-identity.txt"

stage=enroll
echo '[2/4] Enroll NetBird and confirm the guest address with the server API'
guest 'onekvm-extension configure netbird' <"$fixture_dir/enrollment.json"
guest 'onekvm-extension invoke netbird connect_key' </dev/null >"$results_dir/connect-key.json"
python3 -c 'import json, sys; assert json.load(sys.stdin)["started"] is True' <"$results_dir/connect-key.json"
verify_connection before-reboot
guest 'set -eu
    cd /data/onekvm/app-data/netbird
    test -s active_profile.json
    test -s default.json
    stat -c "%n %s bytes mode=%a uid=%u" active_profile.json default.json' >"$results_dir/persisted-state.txt"

stage=reboot-and-reconnect
echo '[3/4] Reboot and confirm the same peer reconnects without a setup key'
printf '%s\n' '{"settings":{"setup_key":""}}' | guest 'onekvm-extension configure netbird'
guest 'onekvm-extension detail netbird' | python3 -c \
    'import json, sys; assert "/setup_key" not in json.load(sys.stdin).get("secrets_configured", [])'
guest 'cat /proc/sys/kernel/random/boot_id' >"$results_dir/boot-id-before-reboot.txt"
stop_qemu
start_vm
guest 'cat /proc/sys/kernel/random/boot_id' >"$results_dir/boot-id-after-reboot.txt"
if cmp -s "$results_dir/boot-id-before-reboot.txt" "$results_dir/boot-id-after-reboot.txt"; then
    fail 'The QEMU guest boot ID did not change'
fi
wait_until 30 'NetBird service after reboot' guest "systemctl is-active --quiet '$runtime_unit'"
verify_connection after-reboot
cmp "$results_dir/ip-before-reboot.txt" "$results_dir/ip-after-reboot.txt"
cmp "$results_dir/peer-id-before-reboot.txt" "$results_dir/peer-id-after-reboot.txt"

stage=disconnect-logout-and-purge
echo '[4/4] Disconnect, log out, disable, remove and purge NetBird'
guest 'onekvm-extension invoke netbird disconnect' </dev/null >"$results_dir/disconnect.json"
wait_until 30 'NetBird disconnect' check_status Idle "$results_dir/status-disconnected.json"
guest '! ip link show dev wt0 >/dev/null 2>&1'
guest 'onekvm-extension invoke netbird logout' </dev/null >"$results_dir/logout.json"
wait_until 30 'NetBird logout' check_status NeedsLogin "$results_dir/status-logged-out.json"
guest "set -eu
    onekvm-extension disable netbird
    if systemctl is-active --quiet '$runtime_unit'; then exit 1; fi
    onekvm-extension remove onekvm-extension-netbird
    onekvm-extension purge netbird
    test ! -e /etc/onekvm/extensions/netbird.json
    test ! -e /data/onekvm/app-data/netbird"
stop_qemu

cat >"$results_dir/summary.txt" <<EOF
result=PASS
package_version=$extension_version
netbird_version=$client_version
boot_and_signed_feed=PASS
dedicated_runtime_identity=PASS
setup_key_enrollment=PASS
peer_id_before_reboot=$(cat "$results_dir/peer-id-before-reboot.txt")
peer_ip_before_reboot=$(cat "$results_dir/ip-before-reboot.txt")
persisted_identity_reconnect=PASS
peer_id_after_reboot=$(cat "$results_dir/peer-id-after-reboot.txt")
peer_ip_after_reboot=$(cat "$results_dir/ip-after-reboot.txt")
disconnect_logout_and_purge=PASS
EOF
cat "$results_dir/summary.txt"
