# AMD AI Halo Developer Platform Tuning

Kernel-parameter tuning for LLM inference on the new **AMD AI Halo developer platform** machines (Strix Halo / Ryzen AI MAX) running llama.cpp.

The developer-platform image ships with a stock kernel command line (IOMMU on, default GTT sizing), unlike typical tuned Strix Halo installs. This script applies the normal Strix Halo kernel performance tuning to bring those machines up to the same baseline.

## What it does

Out of the box, many distro images for Strix Halo machines leave two things on the table for large-model inference on the integrated GPU:

1. **The IOMMU is enabled.** The iGPU reads model weights from system RAM (GTT), and with the IOMMU active every one of those accesses goes through DMA remapping. LLM inference is memory-bandwidth-bound, so this costs real tokens per second — especially prompt processing.
2. **The default GTT window is too small.** On a 128 GB node the driver typically maps only ~96 GB of RAM for the GPU. Load a ~60 GB model, add KV cache, compute buffers, and a desktop session, and you can run out of GPU-visible memory. llama.cpp then silently reduces GPU offload and generation speed collapses (e.g. ~50 → ~30 t/s), or the server fails to load the model entirely.

`tune-amd-ai-halo-llm.sh` fixes both by adding kernel boot parameters:

```
amd_iommu=off
amdgpu.gttsize=126976        # 124 GB GPU-visible RAM
ttm.pages_limit=32505856     # 124 GB TTM cap — same value `amd-ttm --set 124` writes
```

This matches the current [upstream guidance](https://strix-halo-toolboxes.com/#config) ("Ryzen AI Halo" section). Earlier revisions of this script also set `ttm.page_pool_size` and `amdgpu.no_system_mem_limit`; the guidance has since dropped them, and the script now removes them — along with outdated values of the managed params — from machines tuned by an older revision.

It supports both **systemd-boot** (patches `/etc/kernel/cmdline` and all loader entries, so future kernel installs inherit the params) and **GRUB** (patches `GRUB_CMDLINE_LINUX_DEFAULT` and regenerates the config).

> **Caveat:** `amd_iommu=off` also disables the NPU (XDNA) and removes DMA attack protection. If you need the NPU or care about DMA hardening, remove that parameter from `PARAMS` before running — the GTT/TTM sizing still applies without it.

Following the [upstream Strix Halo guidance](https://strix-halo-toolboxes.com/#config) ("Ryzen AI Halo" section), the script additionally applies the **tuned `accelerator-performance` profile** when `tuned` is installed, which disables higher-latency CPU C-states for better sustained throughput. If `tuned` is missing, the script prints the commands instead of failing.

When applying the profile it also **masks `power-profiles-daemon`**, which declares a systemd conflict with tuned. The AMD developer-platform image ships both enabled, so without the mask power-profiles-daemon wins at boot and silently stops tuned a few seconds in. Revert with `sudo systemctl unmask power-profiles-daemon` if you'd rather keep desktop power-profile switching.

## Usage

```sh
sudo ./tune-amd-ai-halo-llm.sh
sudo reboot
```

Verify after reboot:

```sh
cat /proc/cmdline                      # params present
ls /sys/kernel/iommu_groups | wc -l    # 0 = IOMMU off
sudo dmesg | grep "GTT memory ready"   # 126976M
tuned-adm active                       # accelerator-performance
```

## Optional: run headless

The upstream guidance also recommends freeing the desktop session's RAM and CPU for inference by booting to a text console:

```sh
sudo systemctl set-default multi-user.target && sudo reboot
```

Revert with `sudo systemctl set-default graphical.target && sudo reboot`. The script suggests this but never changes the boot target itself.

## Relation to `amd-ttm`

The upstream guidance sizes unified memory with `amd-ttm --set 124` from the [`amd-debug-tools`](https://pypi.org/project/amd-debug-tools/) package (installed via `pipx`). That tool writes `options ttm pages_limit=32505856` to `/etc/modprobe.d/ttm.conf` and regenerates the initramfs — the same 124 GB cap this script sets as the `ttm.pages_limit` kernel parameter, without the Python/pipx dependency. Use one approach or the other, not both; if you previously ran `amd-ttm --set`, remove `/etc/modprobe.d/ttm.conf` to avoid two sources of truth.

## Safety

- Requires root; refuses to run on nodes with less than ~120 GB RAM (the GTT sizing assumes 128 GB — edit `PARAMS` for other configurations).
- Backs up every file it modifies with a timestamped `.bak-` suffix before touching it.
- Idempotent: parameters already active are detected and skipped; re-running is always safe.
- Installs nothing: the tuned profile is applied only if `tuned` is already present (in which case the conflicting `power-profiles-daemon` is masked — see above).
- Never reboots on its own, and never changes the boot target — you control the timing.

## Measured results

Measured with an earlier revision of this script (115 GB GTT window); the mechanism is unchanged, the window is now simply larger.

On a pair of otherwise-identical 128 GB Ryzen AI MAX+ 395 nodes running gpt-oss-120b (MXFP4) under llama.cpp with full GPU offload, the untuned node measured ~24% slower prompt processing and ~6% slower generation than the tuned one, and was susceptible to memory-pressure episodes where generation dropped to ~30 t/s at short context. After tuning, the nodes perform within ~2–5% of each other at every context depth tested.

Note: generation speed falling with context depth (~49 t/s near-empty → ~30 t/s at 12k tokens on the hardware above) is inherent to memory-bandwidth-bound inference, not a configuration problem. Compare nodes at the same context length.
