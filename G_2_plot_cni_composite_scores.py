#!/usr/bin/env python3
"""Plot composite CNI scores from hardcoded analysis outputs."""

import argparse
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

from G_2_plot_style_common import apply_plot_style


CNI_ORDER = ["flannel", "calico_vxlan", "calico_bgp", "cilium"]
CNI_COLORS = {
    "flannel": "#4895EF",
    "calico_vxlan": "#F4A261",
    "calico_bgp": "#4CC9B0",
    "cilium": "#E63946",
}

# Hardcoded from results/analysis/cni_performance_summary.json
COMPOSITE_FINAL_SCORES = {
    "flannel": 61.6614,
    "calico_bgp": 59.0174,
    "calico_vxlan": 46.0375,
    "cilium": 34.8314,
}


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate CNI composite score bar chart from hardcoded values")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    out_path = Path(args.out) if args.out else project_root / "results" / "plots" / "G_2_composite_scores.png"

    rows = []
    for cni in CNI_ORDER:
        final_score = COMPOSITE_FINAL_SCORES.get(cni)
        if final_score is None:
            continue
        rows.append((cni, float(final_score)))

    rows.sort(key=lambda x: x[1], reverse=True)
    labels = [r[0] for r in rows]
    values = [r[1] for r in rows]
    colors = [CNI_COLORS.get(lbl, "#6c757d") for lbl in labels]

    apply_plot_style()
    fig, ax = plt.subplots(figsize=(7.2, 4.5))
    bars = ax.bar(labels, values, color=colors, edgecolor="white", linewidth=0.8)

    for i, (bar, val) in enumerate(zip(bars, values), start=1):
        ax.text(bar.get_x() + bar.get_width() / 2, val + 1.0, f"{val:.1f}", ha="center", va="bottom", fontsize=9)
        ax.text(bar.get_x() + bar.get_width() / 2, 2.0, f"#{i}", ha="center", va="bottom", fontsize=9, color="#1f1f1f")

    ax.set_ylabel("Composite Score (0-100)")
    ax.set_title("CNI Composite Ranking (Throughput + Overhead + Loss Priority)")
    ax.set_ylim(0, max(values + [1.0]) * 1.2)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
