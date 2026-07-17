#!/usr/bin/env bash
#
# tune-amd-ai-halo-llm.sh
#
# Applies the normal Strix Halo kernel performance tuning to the new
# AMD AI Halo developer platform machines (Ryzen AI MAX, 128 GB unified
# memory), whose stock image ships without it. Parameters applied:
#
#   amd_iommu=off                  - removes IOMMU DMA-remapping overhead on
#                                    every iGPU access to system RAM.
#                                    CAVEAT: also disables the NPU (XDNA) and
#                                    DMA attack protection; drop it from
#                                    PARAMS if you need either.
#   amdgpu.gttsize=126976          - 124 GB GTT window so large models fit in
#                                    GPU-accessible memory with headroom
#                                    (prevents llama.cpp silently shrinking
#                                    GPU offload under memory pressure)
#   ttm.pages_limit=32505856       - TTM allocator capped at 124 GB; the same
#                                    value `amd-ttm --set 124` writes
#
# Earlier revisions of this script also set ttm.page_pool_size and
# amdgpu.no_system_mem_limit; the current guidance drops them, and this
# script removes them (and stale values of managed params) when found.
#
# Also applies the tuned "accelerator-performance" profile when tuned is
# installed, per the upstream Strix Halo guidance
# (https://strix-halo-toolboxes.com/#config, "Ryzen AI Halo").
#
# Supports systemd-boot and GRUB. Idempotent: params already present are
# not duplicated. A reboot is required for the changes to take effect.

set -euo pipefail

PARAMS="amd_iommu=off amdgpu.gttsize=126976 ttm.pages_limit=32505856"
# Params managed by earlier revisions, no longer in the guidance: stripped.
REMOVE_KEYS="ttm.page_pool_size amdgpu.no_system_mem_limit"
STAMP=$(date +%Y%m%d-%H%M%S)

if [ "$EUID" -ne 0 ]; then
    echo "Error: run as root (e.g. via sudo)." >&2
    exit 1
fi

# Sanity: this tuning assumes ~128 GB of RAM. Warn on smaller nodes,
# where a 124 GB GTT window would starve the OS.
TOTAL_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
if [ "$TOTAL_KB" -lt 120000000 ]; then
    echo "Warning: this node has $((TOTAL_KB / 1024 / 1024)) GB RAM; the GTT sizing" >&2
    echo "in this script assumes a 128 GB Strix Halo node. Adjust PARAMS first." >&2
    exit 1
fi

# Merge PARAMS into a cmdline string. Tokens whose key matches a managed
# param are replaced (so value changes don't leave stale duplicates) and
# tokens in REMOVE_KEYS are dropped.
merge_cmdline() {
    local out="" tok p key drop
    for tok in $1; do
        drop=0
        for p in $PARAMS; do
            key="${p%%=*}"
            case "$tok" in "$key" | "$key="*) drop=1 ;; esac
        done
        for key in $REMOVE_KEYS; do
            case "$tok" in "$key" | "$key="*) drop=1 ;; esac
        done
        [ "$drop" -eq 0 ] && out="$out $tok"
    done
    for p in $PARAMS; do
        out="$out $p"
    done
    echo "$out" | sed 's/^ *//; s/ *$//; s/  */ /g'
}

# Build the list of params not already on the running cmdline, and of
# obsolete params still present on it
running=" $(tr -s ' \n' ' ' < /proc/cmdline) "
missing=""
for p in $PARAMS; do
    case "$running" in
        *" $p "*) echo "Already active: $p" ;;
        *) missing="$missing $p" ;;
    esac
done
stale=""
for key in $REMOVE_KEYS; do
    case "$running" in
        *" $key "* | *" $key="*) stale="$stale $key" ;;
    esac
done

apply_systemd_boot() {
    local esp entry
    esp=$(bootctl -p 2>/dev/null) || esp=""
    [ -n "$esp" ] || return 1
    [ -d "$esp/loader/entries" ] || return 1

    echo "Detected systemd-boot (ESP: $esp)"

    # /etc/kernel/cmdline is used by kernel-install for future kernels
    if [ -f /etc/kernel/cmdline ]; then
        cp /etc/kernel/cmdline "/etc/kernel/cmdline.bak-$STAMP"
        merge_cmdline "$(tr -s ' \n' ' ' < /etc/kernel/cmdline)" > /etc/kernel/cmdline
        echo "Updated /etc/kernel/cmdline"
    fi

    # Patch the options line of every installed entry
    for entry in "$esp"/loader/entries/*.conf; do
        [ -f "$entry" ] || continue
        cp "$entry" "/root/$(basename "$entry").bak-$STAMP"
        local opts
        opts=$(merge_cmdline "$(sed -n 's/^options[[:space:]]*//p' "$entry")")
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
    current=$(merge_cmdline "$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/\1/p' /etc/default/grub)")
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

echo "=== AMD AI Halo LLM tuning ==="

reboot_needed=0
if [ -n "$missing$stale" ]; then
    [ -n "$missing" ] && echo "Adding:$missing"
    [ -n "$stale" ] && echo "Removing (no longer in guidance):$stale"
    case " $missing " in
        *" amd_iommu=off "*)
            echo
            echo "Note: amd_iommu=off disables the NPU (XDNA) and DMA attack protection."
            echo "If you need either, restore the .bak files (or remove the param from"
            echo "the cmdline) before rebooting; nothing takes effect until reboot."
            ;;
    esac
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
    reboot_needed=1
    echo
    echo "Backups saved with suffix .bak-$STAMP (in /root for boot entries)."
else
    echo "All kernel parameters already active."
fi

# Upstream guidance: pin CPU throughput with the accelerator-performance
# tuned profile (disables higher-latency C-states).
if command -v tuned-adm > /dev/null; then
    # power-profiles-daemon declares Conflicts=tuned.service; if left enabled
    # it starts at boot and systemd stops tuned (the AMD developer-platform
    # image ships it this way). Mask it so tuned survives reboots.
    if systemctl cat power-profiles-daemon.service > /dev/null 2>&1 && \
       [ "$(systemctl is-enabled power-profiles-daemon 2>/dev/null)" != "masked" ]; then
        systemctl mask --now power-profiles-daemon > /dev/null 2>&1 || true
        echo "Masked power-profiles-daemon (conflicts with tuned)."
        echo "  Revert with: systemctl unmask power-profiles-daemon"
    fi
    systemctl enable --now tuned > /dev/null 2>&1 || true
    # 'tuned-adm active' prints the preset profile name even when the daemon
    # is dead, so match the running-daemon line exactly.
    if tuned-adm active 2>/dev/null | grep -q "^Current active profile: accelerator-performance"; then
        echo "tuned profile already accelerator-performance."
    else
        tuned-adm profile accelerator-performance
        echo "Applied tuned profile: accelerator-performance"
    fi
else
    echo "Note: tuned is not installed; skipping the accelerator-performance"
    echo "profile. Install it (apt/dnf install tuned), then run:"
    echo "  sudo tuned-adm profile accelerator-performance"
fi

echo
if [ "$reboot_needed" -eq 1 ]; then
    echo "Done. Reboot to activate, then verify with:"
    echo "  cat /proc/cmdline"
    echo "  ls /sys/kernel/iommu_groups | wc -l   # should be 0"
    echo "  sudo dmesg | grep 'GTT memory ready'  # should report 126976M"
else
    echo "Done. No reboot needed."
fi
echo
echo "Optional (frees desktop RAM/CPU for inference):"
echo "  sudo systemctl set-default multi-user.target   # revert: graphical.target"
