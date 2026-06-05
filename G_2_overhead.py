#!/usr/bin/env python3
"""
G_2_overhead.py - CNI daemon CPU/memory overhead comparison plots.

Usage:
    python3 G_2_overhead.py [--results-dir <ignored>] [--out-dir <path>]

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

from G_2_cni_analysis_common import (
    CNI_COLORS,
    CNI_LABELS,
    CNI_ORDER,
    collect_overhead_phase_stats,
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

PHASES = ("idle", "loaded")
PHASE_HATCH = {"idle": "", "loaded": "///"}
PHASE_ALPHA = {"idle": 0.75, "loaded": 1.0}


def collect_data() -> dict:
    raw = collect_overhead_phase_stats(None)
    data = {}
    for cni in CNI_ORDER:
        cni_stats = raw.get(cni)
        if not cni_stats:
            continue
        if any(phase not in cni_stats for phase in PHASES):
            continue
        data[cni] = cni_stats
    return data


def grouped_bar(ax, cnis, phase_means, phase_stds, colors, xlabels, ylabel, title, unit=""):
    """Draw grouped bars with idle/loaded bars for each CNI."""
    n = len(cnis)
    group_w = 0.65
    bar_w = group_w / 2

    x = np.arange(n)
    offsets = [-bar_w / 2, bar_w / 2]

    for pi, phase in enumerate(PHASES):
        means = phase_means[phase]
        stds = phase_stds[phase]
        bars = ax.bar(
            x + offsets[pi],
            means,
            width=bar_w,
            color=colors,
            alpha=PHASE_ALPHA[phase],
            hatch=PHASE_HATCH[phase],
            edgecolor="white",
            linewidth=0.7,
            yerr=stds,
            capsize=3,
            error_kw=dict(elinewidth=1.0, ecolor="#555555", capthick=1.0),
            zorder=3,
            label=phase.capitalize(),
        )
        for bar, mean in zip(bars, means):
            ax.text(
                bar.get_x() + bar.get_width() / 2,
                bar.get_height() + 0.5,
                f"{mean:.1f}{unit}",
                ha="center",
                va="bottom",
                fontsize=8,
                color="#333333",
            )

    ax.set_xticks(x)
    ax.set_xticklabels(xlabels)
    ax.set_ylabel(ylabel)
    ax.set_title(title, pad=12)
    ax.set_xlim(-0.55, n - 0.45)
    all_means = [v for vals in phase_means.values() for v in vals]
    ax.set_ylim(0, max(all_means + [1.0]) * 1.35)
    ax.legend(loc="upper right")


def plot(data: dict, out_dir: Path) -> None:
    cnis = [c for c in CNI_ORDER if c in data]
    colors = [CNI_COLORS[c] for c in cnis]
    xlabels = [CNI_LABELS[c].replace(" ", "\n") for c in cnis]

    def means_stds(metric_mean: str, metric_std: str):
        phase_means = {}
        phase_stds = {}
        for phase in PHASES:
            phase_means[phase] = [float(data[c][phase][metric_mean]) for c in cnis]
            phase_stds[phase] = [float(data[c][phase][metric_std]) for c in cnis]
        return phase_means, phase_stds

    cpu_means, cpu_stds = means_stds("cpu_m_mean", "cpu_m_stdev")
    fig, ax = plt.subplots(figsize=(7.5, 4.5))
    grouped_bar(
        ax,
        cnis,
        cpu_means,
        cpu_stds,
        colors,
        xlabels,
        ylabel="CPU (millicores, sum across CNI daemon pods)",
        title="CNI Daemon CPU Overhead - Idle vs Loaded",
    )
    fig.tight_layout()
    cpu_path = out_dir / "overhead_cpu.png"
    fig.savefig(cpu_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  [OK] Saved: {cpu_path}")

    mem_means, mem_stds = means_stds("mem_mib_mean", "mem_mib_stdev")
    fig, ax = plt.subplots(figsize=(7.5, 4.5))
    grouped_bar(
        ax,
        cnis,
        mem_means,
        mem_stds,
        colors,
        xlabels,
        ylabel="Memory (MiB, sum across CNI daemon pods)",
        title="CNI Daemon Memory Overhead - Idle vs Loaded",
    )
    fig.tight_layout()
    mem_path = out_dir / "overhead_mem.png"
    fig.savefig(mem_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  [OK] Saved: {mem_path}")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--results-dir", default=None, help="Ignored (embedded benchmark dataset is used)")
    ap.add_argument("--out-dir", default=None)
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    out_dir = Path(args.out_dir) if args.out_dir else project_root / "results" / "plots"

    print("Using embedded benchmark dataset snapshot from results/*.csv")
    data = collect_data()

    if not data:
        print("No hardcoded overhead data found.", file=sys.stderr)
        sys.exit(1)

    print(f"Found hardcoded data for: {list(data.keys())}")
    out_dir.mkdir(parents=True, exist_ok=True)
    plot(data, out_dir)


if __name__ == "__main__":
    main()
