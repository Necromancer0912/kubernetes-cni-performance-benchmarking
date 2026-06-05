#!/usr/bin/env python3
"""
G_2_overhead.py — CNI Daemon CPU & Memory Overhead Comparison Plot
Group 2 | Part 3.7

Usage:
    python3 G_2_overhead.py [--out-dir <path>]

Data source: hardcoded values from project dataset (see G_2_plot_data_hardcoded.py)

Produces:
    results/plots/overhead_cpu.png
    results/plots/overhead_mem.png
"""

import argparse
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib import font_manager
import numpy as np

from G_2_plot_data_hardcoded import CNI_COLORS, CNI_LABELS, CNI_ORDER, PLOT_DATA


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

PHASES = ("idle", "loaded")
PHASE_HATCH = {"idle": "", "loaded": "///"}
PHASE_ALPHA = {"idle": 0.75, "loaded": 1.0}


def collect_data() -> dict:
    data = {}
    for cni in CNI_ORDER:
        phases = PLOT_DATA["overhead"].get(cni, {})
        if phases:
            data[cni] = phases
    return data


def grouped_bar(ax, cnis, phase_means, phase_stds, colors, xlabels, ylabel, title, unit=""):
    """Draw a grouped bar chart with two bars per CNI (idle vs loaded)."""
    n = len(cnis)
    group_w = 0.65
    bar_w   = group_w / 2

    x = np.arange(n)
    offsets = [-bar_w / 2, bar_w / 2]

    for pi, phase in enumerate(PHASES):
        means = phase_means[phase]
        stds  = phase_stds[phase]
        label_offset = max(0.4, (max(means + [1.0]) * 0.02))
        bars  = ax.bar(
            x + offsets[pi], means, width=bar_w,
            color=colors, alpha=PHASE_ALPHA[phase],
            hatch=PHASE_HATCH[phase],
            edgecolor="white", linewidth=0.7,
            yerr=stds, capsize=3,
            error_kw=dict(elinewidth=1.0, ecolor="#555555", capthick=1.0),
            zorder=3, label=phase.capitalize(),
        )
        for bar, mean in zip(bars, means):
            ax.text(bar.get_x() + bar.get_width() / 2,
                    bar.get_height() + label_offset,
                    f"{mean:.0f}{unit}",
                    ha="center", va="bottom", fontsize=8, color="#333333")

    ax.set_xticks(x)
    ax.set_xticklabels(xlabels)
    ax.set_ylabel(ylabel)
    ax.set_title(title, pad=12)
    ax.set_xlim(-0.55, n - 0.45)
    all_means = [v for vlist in phase_means.values() for v in vlist]
    ax.set_ylim(0, max(all_means + [1]) * 1.35)
    ax.legend(loc="upper right")


def plot(data: dict, out_dir: Path) -> None:
    cnis    = [c for c in CNI_ORDER if c in data]
    colors  = [CNI_COLORS[c] for c in cnis]
    xlabels = [CNI_LABELS[c].replace(" ", "\n") for c in cnis]

    def means_stds(metric):
        pm, ps = {}, {}
        mean_key = f"{metric}_mean"
        stdev_key = f"{metric}_stdev"
        for phase in PHASES:
            vals = [float(data[c].get(phase, {}).get(mean_key, 0.0)) for c in cnis]
            stds = [float(data[c].get(phase, {}).get(stdev_key, 0.0)) for c in cnis]
            pm[phase] = vals
            ps[phase] = stds
        return pm, ps

    # CPU plot
    cpu_means, cpu_stds = means_stds("cpu_m")
    fig, ax = plt.subplots(figsize=(7.5, 4.5))
    grouped_bar(ax, cnis, cpu_means, cpu_stds, colors, xlabels,
                ylabel="CPU (millicores, sum over all CNI pods)",
                title="CNI Daemon CPU Overhead — Idle vs Loaded\n"
                    "(means ± stdev from collected samples)")
    fig.tight_layout()
    p = out_dir / "overhead_cpu.png"
    fig.savefig(p, bbox_inches="tight"); plt.close(fig)
    print(f"  ✔ Saved: {p}")

    # Memory plot
    mem_means, mem_stds = means_stds("mem_mib")
    fig, ax = plt.subplots(figsize=(7.5, 4.5))
    grouped_bar(ax, cnis, mem_means, mem_stds, colors, xlabels,
                ylabel="Memory (MiB, sum over all CNI pods)",
                title="CNI Daemon Memory Overhead — Idle vs Loaded\n"
                    "(means ± stdev from collected samples)")
    fig.tight_layout()
    p = out_dir / "overhead_mem.png"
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

    print("Loading hardcoded overhead dataset")
    data = collect_data()

    if not data:
        print("No overhead data found in hardcoded dataset.", file=sys.stderr)
        sys.exit(1)

    print(f"Found data for: {list(data.keys())}")
    out_dir.mkdir(parents=True, exist_ok=True)
    plot(data, out_dir)


if __name__ == "__main__":
    main()
