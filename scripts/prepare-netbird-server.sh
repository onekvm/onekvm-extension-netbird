#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: $0 <distro-downloads-directory>" >&2
    exit 2
fi

downloads_dir=$1
version=$(python3 "$(dirname "$0")/check-netbird-version.py" --print-version)
image=docker.io/netbirdio/netbird-server:$version
binary="$downloads_dir/netbird-server-$version-linux-amd64"
if [ -s "$binary" ] && [ -x "$binary" ]; then
    exit 0
fi

if [ -n "${ONEKVM_CONTAINER_ENGINE:-}" ]; then
    engine=$ONEKVM_CONTAINER_ENGINE
elif command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    engine=docker
else
    engine=podman
fi

mkdir -p "$downloads_dir"
staging_dir=$(mktemp -d "$downloads_dir/.netbird-server.XXXXXX")
container=
cleanup() {
    if [ -n "$container" ]; then
        "$engine" rm "$container" >/dev/null || true
    fi
    rm -rf -- "$staging_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

container=$("$engine" create --platform linux/amd64 "$image")
"$engine" cp "$container:/go/bin/netbird-server" "$staging_dir/netbird-server"
chmod 0755 "$staging_dir/netbird-server"
test -s "$staging_dir/netbird-server"
mv -f -- "$staging_dir/netbird-server" "$binary"
