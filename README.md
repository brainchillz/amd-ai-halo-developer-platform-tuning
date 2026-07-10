# strix-halo-tuning

Kernel-parameter tuning for LLM inference on AMD Strix Halo (Ryzen AI MAX) nodes running llama.cpp.

This exists specifically to apply the normal Strix Halo kernel performance tuning to the new **AMD AI Halo developer platform** machines: the developer-platform image ships with a stock kernel command line (IOMMU on, default GTT sizing), unlike typical tuned Strix Halo installs, and this script brings those machines up to the same baseline.

## What it does

Out of the box, many distro images for Strix Halo machines leave two things on the table for large-model inference on the integrated GPU:

1. **The IOMMU is enabled.** The iGPU reads model weights from system RAM (GTT), and with the IOMMU active every one of those accesses goes through DMA remapping. LLM inference is memory-bandwidth-bound, so this costs real tokens per second — especially prompt processing.
2. **The default GTT window is too small.** On a 128 GB node the driver typically maps only ~96 GB of RAM for the GPU. Load a ~60 GB model, add KV cache, compute buffers, and a desktop session, and you can run out of GPU-visible memory. llama.cpp then silently reduces GPU offload and generation speed collapses (e.g. ~50 → ~30 t/s), or the server fails to load the model entirely.

`tune-strix-halo-llm.sh` fixes both by adding kernel boot parameters:

```
amd_iommu=off
amdgpu.gttsize=117760        # 115 GB GPU-visible RAM
amdgpu.no_system_mem_limit=1
ttm.pages_limit=33554432
ttm.page_pool_size=33554432
```

It supports both **systemd-boot** (patches `/etc/kernel/cmdline` and all loader entries, so future kernel installs inherit the params) and **GRUB** (patches `GRUB_CMDLINE_LINUX_DEFAULT` and regenerates the config).

## Usage

```sh
sudo ./tune-strix-halo-llm.sh
sudo reboot
```

Verify after reboot:

```sh
cat /proc/cmdline                      # params present
ls /sys/kernel/iommu_groups | wc -l    # 0 = IOMMU off
sudo dmesg | grep "GTT memory ready"   # 117760M
```

## Safety

- Requires root; refuses to run on nodes with less than ~120 GB RAM (the GTT sizing assumes 128 GB — edit `PARAMS` for other configurations).
- Backs up every file it modifies with a timestamped `.bak-` suffix before touching it.
- Idempotent: parameters already active are detected and skipped; re-running is always safe.
- Never reboots on its own — you control the timing.

## Measured results

On a pair of otherwise-identical 128 GB Ryzen AI MAX+ 395 nodes running gpt-oss-120b (MXFP4) under llama.cpp with full GPU offload, the untuned node measured ~24% slower prompt processing and ~6% slower generation than the tuned one, and was susceptible to memory-pressure episodes where generation dropped to ~30 t/s at short context. After tuning, the nodes perform within ~2–5% of each other at every context depth tested.

Note: generation speed falling with context depth (~49 t/s near-empty → ~30 t/s at 12k tokens on the hardware above) is inherent to memory-bandwidth-bound inference, not a configuration problem. Compare nodes at the same context length.
