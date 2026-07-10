#!/usr/bin/env bash
#
# tune-strix-halo-llm.sh
#
# Applies the normal Strix Halo kernel performance tuning to the new
# AMD AI Halo developer platform machines (Ryzen AI MAX, 128 GB unified
# memory), whose stock image ships without it. Parameters applied:
#
#   amd_iommu=off                  - removes IOMMU DMA-remapping overhead on
#                                    every iGPU access to system RAM
#   amdgpu.gttsize=117760          - 115 GB GTT window so large models fit in
#                                    GPU-accessible memory with headroom
#                                    (prevents llama.cpp silently shrinking
#                                    GPU offload under memory pressure)
#   amdgpu.no_system_mem_limit=1   - lifts the driver's system-memory cap
#   ttm.pages_limit=33554432       - TTM allocator sized for 128 GB
#   ttm.page_pool_size=33554432
#
# Supports systemd-boot and GRUB. Idempotent: params already present are
# not duplicated. A reboot is required for the changes to take effect.

set -euo pipefail

PARAMS="amd_iommu=off ttm.pages_limit=33554432 ttm.page_pool_size=33554432 amdgpu.gttsize=117760 amdgpu.no_system_mem_limit=1"
STAMP=$(date +%Y%m%d-%H%M%S)

if [ "$EUID" -ne 0 ]; then
    echo "Error: run as root (e.g. via sudo)." >&2
    exit 1
fi

# Sanity: this tuning assumes ~128 GB of RAM. Warn on smaller nodes,
# where a 115 GB GTT window would starve the OS.
TOTAL_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
if [ "$TOTAL_KB" -lt 120000000 ]; then
    echo "Warning: this node has $((TOTAL_KB / 1024 / 1024)) GB RAM; the GTT sizing" >&2
    echo "in this script assumes a 128 GB Strix Halo node. Adjust PARAMS first." >&2
    exit 1
fi

# Build the list of params not already on the running cmdline
missing=""
for p in $PARAMS; do
    if grep -qw -- "$p" /proc/cmdline; then
        echo "Already active: $p"
    else
        missing="$missing $p"
    fi
done
if [ -z "$missing" ]; then
    echo "All parameters already active. Nothing to do."
    exit 0
fi

apply_systemd_boot() {
    local esp entry
    esp=$(bootctl -p 2>/dev/null) || esp=""
    [ -n "$esp" ] || return 1
    [ -d "$esp/loader/entries" ] || return 1

    echo "Detected systemd-boot (ESP: $esp)"

    # /etc/kernel/cmdline is used by kernel-install for future kernels
    if [ -f /etc/kernel/cmdline ]; then
        cp /etc/kernel/cmdline "/etc/kernel/cmdline.bak-$STAMP"
        local current
        current=$(tr -s ' \n' ' ' < /etc/kernel/cmdline)
        for p in $PARAMS; do
            case " $current " in *" $p "*) ;; *) current="$current $p";; esac
        done
        echo "$current" | sed 's/^ *//; s/ *$//' > /etc/kernel/cmdline
        echo "Updated /etc/kernel/cmdline"
    fi

    # Patch the options line of every installed entry
    for entry in "$esp"/loader/entries/*.conf; do
        [ -f "$entry" ] || continue
        cp "$entry" "/root/$(basename "$entry").bak-$STAMP"
        local opts
        opts=$(sed -n 's/^options[[:space:]]*//p' "$entry")
        for p in $PARAMS; do
            case " $opts " in *" $p "*) ;; *) opts="$opts $p";; esac
        done
        sed -i "s|^options[[:space:]].*|options    $opts|" "$entry"
        echo "Updated $entry"
    done
    return 0
}

apply_grub() {
    [ -f /etc/default/grub ] || return 1
    echo "Detected GRUB"
    cp /etc/default/grub "/etc/default/grub.bak-$STAMP"

    local current
    current=$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/\1/p' /etc/default/grub)
    for p in $PARAMS; do
        case " $current " in *" $p "*) ;; *) current="$current $p";; esac
    done
    current=$(echo "$current" | sed 's/^ *//; s/ *$//')
    sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$current\"|" /etc/default/grub
    echo "Updated /etc/default/grub"

    if command -v update-grub > /dev/null; then
        update-grub
    elif command -v grub2-mkconfig > /dev/null; then
        grub2-mkconfig -o /boot/grub2/grub.cfg
    else
        grub-mkconfig -o /boot/grub/grub.cfg
    fi
    return 0
}

echo "=== Strix Halo LLM kernel tuning ==="
echo "Adding:$missing"
echo

if apply_systemd_boot; then
    :
elif apply_grub; then
    :
else
    echo "Error: could not detect systemd-boot or GRUB. Add these manually:" >&2
    echo "  $PARAMS" >&2
    exit 1
fi

echo
echo "Backups saved with suffix .bak-$STAMP (in /root for boot entries)."
echo "Done. Reboot to activate, then verify with:"
echo "  cat /proc/cmdline"
echo "  ls /sys/kernel/iommu_groups | wc -l   # should be 0"
echo "  sudo dmesg | grep 'GTT memory ready'  # should report 117760M"
