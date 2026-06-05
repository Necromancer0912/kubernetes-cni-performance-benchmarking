#!/usr/bin/env python3
"""
G_2_udp.py — UDP Throughput & Packet-Loss Comparison Plot (Hardcoded Data)
Group 2 | Part 3.7

Usage:
    python3 G_2_udp.py [--out-dir <path>]

Data source:
    Hardcoded values copied from results/udp.csv

Produces:
    results/plots/G_2_udp_throughput.png
    results/plots/G_2_udp_packetloss.png
"""

import argparse
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager
import numpy as np


def pick_font_family() -> str:
    preferred = (
        "Iosevka",
        "Iosevka NFP",
        "Iosevka Nerd Font",
        "DejaVu Sans Mono",
        "DejaVu Sans",
    )
    installed = {f.name for f in font_manager.fontManager.ttflist}
    for family in preferred:
        if family in installed:
            return family
    return "DejaVu Sans"


FONT_FAMILY = pick_font_family()

plt.rcParams.update({
    "font.family":       FONT_FAMILY,
    "font.size":         11,
    "axes.titlesize":    13,
    "axes.labelsize":    12,
    "xtick.labelsize":   10,
    "ytick.labelsize":   10,
    "legend.fontsize":   10,
    "figure.dpi":        150,
    "axes.spines.top":   False,
    "axes.spines.right": False,
    "axes.grid":         True,
    "grid.color":        "#e0e0e0",
    "grid.linewidth":    0.6,
    "axes.axisbelow":    True,
})

CNI_ORDER  = ["flannel", "calico_vxlan", "calico_bgp", "cilium"]
CNI_ALIASES = {
    "flannel": ["flannel"],
    "calico_vxlan": ["calico_vxlan"],
    "calico_bgp": ["calico_bgp"],
    "cilium": ["cilium_ebpf", "cilium"],
}
CNI_LABELS = {
    "flannel":      "Flannel\n(VXLAN)",
    "calico_vxlan": "Calico\n(VXLAN)",
    "calico_bgp":   "Calico\n(BGP)",
    "cilium":       "Cilium\n(eBPF)",
}
CNI_COLORS = {
    "flannel":      "#4895EF",
    "calico_vxlan": "#F4A261",
    "calico_bgp":   "#4CC9B0",
    "cilium":       "#E63946",
}

HARD_CODED_UDP = {
    "flannel": {
        "gbps": np.array([0.0498, 0.0497, 0.0496]),
        "loss": np.array([0.2959, 0.2830, 0.2131]),
    },
    "calico_vxlan": {
        "gbps": np.array([0.0491, 0.0497, 0.0497]),
        "loss": np.array([1.8015, 0.3427, 0.5350]),
    },
    "calico_bgp": {
        "gbps": np.array([0.0498, 0.0499, 0.0499]),
        "loss": np.array([0.0397, 0.1145, 0.0420]),
    },
    "cilium": {
        "gbps": np.array([0.0499, 0.0500, 0.0485]),
        "loss": np.array([0.0693, 0.0249, 2.3921]),
    },
}


def _bar_chart(ax, cnis, means, stds, colors, xlabels, ylabel, title, unit=""):
    x = np.arange(len(cnis))
    bar_w = 0.52
    bars = ax.bar(x, means, width=bar_w, color=colors,
                  edgecolor="white", linewidth=0.8,
                  yerr=stds, capsize=4,
                  error_kw=dict(elinewidth=1.2, ecolor="#555555", capthick=1.2),
                  zorder=3)
    for bar, mean in zip(bars, means):
        ax.text(bar.get_x() + bar.get_width() / 2,
                bar.get_height() + max(stds or [0]) * 0.15 + 0.005,
                f"{mean:.3f}{unit}",
                ha="center", va="bottom", fontsize=9.5, color="#333333")
    ax.set_xticks(x)
    ax.set_xticklabels(xlabels)
    ax.set_ylabel(ylabel)
    ax.set_title(title, pad=12)
    ax.set_xlim(-0.55, len(cnis) - 0.45)
    ax.set_ylim(0, max(means + [0.01]) * 1.35)


def plot(data: dict, out_dir: Path) -> None:
    cnis    = [c for c in CNI_ORDER if c in data]
    colors  = [CNI_COLORS[c] for c in cnis]
    xlabels = [CNI_LABELS[c] for c in cnis]

    # -- UDP throughput --
    means_g = [data[c]["gbps"].mean() for c in cnis]
    stds_g  = [data[c]["gbps"].std(ddof=1) if len(data[c]["gbps"]) > 1 else 0.0 for c in cnis]

    fig, ax = plt.subplots(figsize=(7, 4.5))
    _bar_chart(ax, cnis, means_g, stds_g, colors, xlabels,
               ylabel="UDP Throughput (Gbps)",
               title="Pod-to-Pod UDP Throughput by CNI Plugin\n"
                   "(cross-node, iPerf3 30 s × 3 runs)")
    fig.tight_layout()
    p = out_dir / "G_2_udp_throughput.png"
    fig.savefig(p, bbox_inches="tight"); plt.close(fig)
    print(f"  ✔ Saved: {p}")

    # -- Packet loss --
    means_l = [data[c]["loss"].mean() for c in cnis]
    stds_l  = [data[c]["loss"].std(ddof=1) if len(data[c]["loss"]) > 1 else 0.0 for c in cnis]

    fig, ax = plt.subplots(figsize=(7, 4.5))
    _bar_chart(ax, cnis, means_l, stds_l, colors, xlabels,
               ylabel="Packet Loss (%)",
               title="UDP Packet Loss by CNI Plugin\n"
                   "(cross-node, iPerf3 30 s × 3 runs)",
               unit="%")
    fig.tight_layout()
    p = out_dir / "G_2_udp_packetloss.png"
    fig.savefig(p, bbox_inches="tight"); plt.close(fig)
    print(f"  ✔ Saved: {p}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", default=None)
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    out_dir = Path(args.out_dir) if args.out_dir else \
              project_root / "results" / "plots"

    data = HARD_CODED_UDP
    out_dir.mkdir(parents=True, exist_ok=True)
    plot(data, out_dir)


if __name__ == "__main__":
    main()
