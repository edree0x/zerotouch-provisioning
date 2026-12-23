#!/usr/bin/env bash
# Record what the machine actually is.
#
# Run it before and after provisioning and diff the two reports: that is how
# you find the machine that came back with a different disk, a missing GPU
# driver or half the memory it left with.
#
#   ./collect-hwinfo.sh                        # JSON on stdout
#   ./collect-hwinfo.sh --output hw.json       # JSON to a file
#   ./collect-hwinfo.sh --pretty               # indent it (needs python3)
#
# No root required; anything unreadable is reported as "unknown" rather than
# failing the whole run.
set -euo pipefail

OUTPUT=""
PRETTY=0

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --output) OUTPUT=${2:?--output needs a path}; shift 2 ;;
        --pretty) PRETTY=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# JSON-escape a string: backslashes, quotes, and newlines/tabs flattened.
json_escape() {
    local s=${1-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/ }
    s=${s//$'\t'/ }
    printf '%s' "$s"
}

read_first() { # read_first FILE [DEFAULT]
    if [ -r "$1" ]; then
        head -n 1 "$1" 2>/dev/null || printf '%s' "${2:-unknown}"
    else
        printf '%s' "${2:-unknown}"
    fi
}

# Pull one KEY="value" field out of an `lsblk -P` line without eval.
kv() {
    # A leading space makes the first field match like every other one.
    printf ' %s\n' "$2" | sed -n "s/.*[[:space:]]$1=\"\([^\"]*\)\".*/\1/p" | head -n 1
}

collected_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
hostname=$(hostnamectl --static 2>/dev/null || hostname)
kernel=$(uname -r)
arch=$(uname -m)

os_name=unknown; os_version=unknown; os_id=unknown
if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    os_name=$(json_escape "${NAME:-unknown}")
    os_version=$(json_escape "${VERSION_ID:-unknown}")
    os_id=$(json_escape "${ID:-unknown}")
fi

vendor=$(read_first /sys/class/dmi/id/sys_vendor)
product=$(read_first /sys/class/dmi/id/product_name)
serial=$(read_first /sys/class/dmi/id/product_serial)
bios=$(read_first /sys/class/dmi/id/bios_version)

cpu_model=$(awk -F': ' '/model name|Model/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
[ -n "$cpu_model" ] || cpu_model=unknown
cpu_threads=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 0)
cpu_cores=$(awk -F': ' '/cpu cores/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)
[ -n "$cpu_cores" ] || cpu_cores=$cpu_threads

mem_total_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)

gpus=""
if command -v lspci >/dev/null 2>&1; then
    while IFS= read -r gpu; do
        [ -n "$gpu" ] || continue
        entry=$(printf '"%s"' "$(json_escape "$gpu")")
        gpus=${gpus:+$gpus,}$entry
    done < <(lspci 2>/dev/null | grep -iE 'vga compatible|3d controller|display controller' \
        | sed 's/^[0-9a-f:.]* //' || true)
fi

disks=""
if command -v lsblk >/dev/null 2>&1; then
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        d_name=$(kv NAME "$line")
        d_size=$(kv SIZE "$line")
        d_model=$(kv MODEL "$line")
        d_serial=$(kv SERIAL "$line")
        d_rota=$(kv ROTA "$line")
        d_type=$(kv TYPE "$line")
        entry=$(printf '{"name":"%s","size_bytes":%s,"model":"%s","serial":"%s","rotational":%s,"type":"%s"}' \
            "$(json_escape "$d_name")" "${d_size:-0}" "$(json_escape "$d_model")" \
            "$(json_escape "$d_serial")" "${d_rota:-0}" "$(json_escape "$d_type")")
        disks=${disks:+$disks,}$entry
    done < <(lsblk -b -d -P -o NAME,SIZE,MODEL,SERIAL,ROTA,TYPE 2>/dev/null || true)
fi

filesystems=""
while IFS= read -r line; do
    [ -n "$line" ] || continue
    fs_src=$(awk '{print $1}' <<<"$line")
    fs_mount=$(awk '{print $7}' <<<"$line")
    fs_type=$(awk '{print $2}' <<<"$line")
    case "$fs_type" in
        tmpfs|devtmpfs|squashfs|overlay|iso9660|proc|sysfs) continue ;;
    esac
    fs_total=$(df -B1 --output=size "$fs_mount" 2>/dev/null | tail -n 1 | tr -d ' ' || echo 0)
    fs_used=$(df -B1 --output=used "$fs_mount" 2>/dev/null | tail -n 1 | tr -d ' ' || echo 0)
    entry=$(printf '{"source":"%s","mount":"%s","fstype":"%s","size_bytes":%s,"used_bytes":%s}' \
        "$(json_escape "$fs_src")" "$(json_escape "$fs_mount")" "$(json_escape "$fs_type")" \
        "${fs_total:-0}" "${fs_used:-0}")
    filesystems=${filesystems:+$filesystems,}$entry
done < <(df -T 2>/dev/null | tail -n +2 || true)

network=""
for iface_path in /sys/class/net/*; do
    iface=$(basename "$iface_path")
    [ "$iface" = "lo" ] && continue
    mac=$(read_first "$iface_path/address" "unknown")
    ipv4=$(ip -o -4 addr show dev "$iface" 2>/dev/null | awk '{print $4}' | head -n 1 || true)
    entry=$(printf '{"ifname":"%s","mac":"%s","ipv4":"%s"}' \
        "$(json_escape "$iface")" "$(json_escape "$mac")" "$(json_escape "$ipv4")")
    network=${network:+$network,}$entry
done

profile=""
if [ -r /etc/zerotouch/firstboot.env ]; then
    profile=$(sed -n 's/^PROFILE=//p' /etc/zerotouch/firstboot.env | head -n 1)
fi
provisioned=false
[ -f /var/lib/zerotouch/provisioned ] && provisioned=true

json=$(cat <<JSON
{"collected_at":"$collected_at","hostname":"$(json_escape "$hostname")","profile":"$(json_escape "$profile")","provisioned":$provisioned,"os":{"name":"$os_name","version":"$os_version","id":"$os_id","kernel":"$(json_escape "$kernel")","arch":"$(json_escape "$arch")"},"hardware":{"vendor":"$(json_escape "$vendor")","product":"$(json_escape "$product")","serial":"$(json_escape "$serial")","bios":"$(json_escape "$bios")"},"cpu":{"model":"$(json_escape "$cpu_model")","cores":${cpu_cores:-0},"threads":${cpu_threads:-0}},"memory":{"total_kb":${mem_total_kb:-0}},"gpus":[$gpus],"disks":[$disks],"filesystems":[$filesystems],"network":[$network]}
JSON
)

if [ "$PRETTY" = "1" ] && command -v python3 >/dev/null 2>&1; then
    json=$(printf '%s' "$json" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin), indent=2))')
fi

if [ -n "$OUTPUT" ]; then
    printf '%s\n' "$json" > "$OUTPUT"
    echo "wrote $OUTPUT" >&2
else
    printf '%s\n' "$json"
fi
