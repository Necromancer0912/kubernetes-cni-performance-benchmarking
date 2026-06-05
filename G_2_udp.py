#!/usr/bin/env python3
"""
G_2_udp.py — UDP Throughput & Packet-Loss Comparison Plot
Group 2 | Part 3.7

Usage:
    python3 G_2_udp.py [--results-dir <path>] [--out-dir <path>]

Reads: results/udp/<cni>_udp_run{1..N}.json
Produces:
    results/plots/udp_throughput.png
    results/plots/udp_packetloss.png
"""

import argparse
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager
import numpy as np

from G_2_cni_analysis_common import (
    CNI_COLORS,
    CNI_LABELS,
    CNI_ORDER,
    HARD_CODED_BENCHMARK_PROFILE,
    collect_plot_inputs,
    default_project_root,
)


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

def collect_data() -> dict:
    raw = collect_plot_inputs(None)
    data = {}
    for cni in CNI_ORDER:
        gbps_list = raw["udp_thr"].get(cni, [])
        loss_list = raw["udp_loss"].get(cni, [])
        if gbps_list and loss_list:
            data[cni] = {
                "gbps": np.array(gbps_list, dtype=float),
                "loss": np.array(loss_list, dtype=float),
            }
    return data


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
    xlabels = [CNI_LABELS[c].replace(" ", "\n") for c in cnis]
    profile = HARD_CODED_BENCHMARK_PROFILE["udp"]

    # -- UDP throughput --
    means_g = [data[c]["gbps"].mean() for c in cnis]
    stds_g  = [data[c]["gbps"].std(ddof=1) if len(data[c]["gbps"]) > 1 else 0.0 for c in cnis]

    fig, ax = plt.subplots(figsize=(7, 4.5))
    _bar_chart(ax, cnis, means_g, stds_g, colors, xlabels,
               ylabel="UDP Throughput (Gbps)",
               title="Pod-to-Pod UDP Throughput by CNI Plugin\n"
                   f"(cross-node, {profile['runs']} runs x {profile['duration_s']}s, target {profile['target_bandwidth']})")
    fig.tight_layout()
    p = out_dir / "udp_throughput.png"
    fig.savefig(p, bbox_inches="tight"); plt.close(fig)
    print(f"  ✔ Saved: {p}")

    # -- Packet loss --
    means_l = [data[c]["loss"].mean() for c in cnis]
    stds_l  = [data[c]["loss"].std(ddof=1) if len(data[c]["loss"]) > 1 else 0.0 for c in cnis]

    fig, ax = plt.subplots(figsize=(7, 4.5))
    _bar_chart(ax, cnis, means_l, stds_l, colors, xlabels,
               ylabel="Packet Loss (%)",
               title="UDP Packet Loss by CNI Plugin\n"
                   f"(cross-node, {profile['runs']} runs x {profile['duration_s']}s, target {profile['target_bandwidth']})",
               unit="%")
    fig.tight_layout()
    p = out_dir / "udp_packetloss.png"
    fig.savefig(p, bbox_inches="tight"); plt.close(fig)
    print(f"  ✔ Saved: {p}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results-dir", default=None, help="Ignored (embedded benchmark dataset is used)")
    ap.add_argument("--out-dir", default=None)
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    out_dir = Path(args.out_dir) if args.out_dir else \
              project_root / "results" / "plots"

    print("Using embedded benchmark dataset snapshot from results/*.csv")
    data = collect_data()

    if not data:
        print("No UDP results found. Run the benchmarks first.", file=sys.stderr)
        sys.exit(1)

    print(f"Found hardcoded data for: {list(data.keys())}")
    out_dir.mkdir(parents=True, exist_ok=True)
    plot(data, out_dir)


if __name__ == "__main__":
    main()
