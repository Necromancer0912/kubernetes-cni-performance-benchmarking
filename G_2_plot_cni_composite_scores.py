#!/usr/bin/env python3
"""Plot composite CNI scores computed from advanced analysis metrics."""

import argparse
import sys
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

from G_2_cni_analysis_common import CNI_COLORS, CNI_LABELS, CNI_ORDER, collect_scoring_metrics, compute_composite_scores, default_project_root
from G_2_plot_hardcoded_dataset import DATASET_META
from G_2_plot_style_common import apply_plot_style


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate CNI composite score bar chart from hardcoded dataset snapshot")
    ap.add_argument("--results-dir", default=None, help="Ignored. Data is hardcoded in G_2_plot_hardcoded_dataset.py")
    ap.add_argument("--out", default=None, help="Output PNG path")
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    results_root = project_root / "results"
    out_path = Path(args.out) if args.out else results_root / "plots" / "composite_scores.png"

    if args.results_dir:
        print("[note] --results-dir is ignored; using hardcoded dataset snapshot.")

    metrics = collect_scoring_metrics(results_root)
    scores = compute_composite_scores(metrics)

    rows = []
    for cni in CNI_ORDER:
        final_score = scores[cni]["final_score"]
        if np.isnan(final_score):
            continue
        rows.append((cni, float(final_score)))

    if not rows:
        print("No valid data found for composite score plot", file=sys.stderr)
        sys.exit(1)

    rows.sort(key=lambda x: x[1], reverse=True)
    labels = [CNI_LABELS[r[0]].replace(" ", "\n") for r in rows]
    values = [r[1] for r in rows]
    colors = [CNI_COLORS.get(r[0], "#6c757d") for r in rows]

    apply_plot_style()
    fig, ax = plt.subplots(figsize=(7.2, 4.5))
    bars = ax.bar(labels, values, color=colors, edgecolor="white", linewidth=0.8)

    for i, (bar, val) in enumerate(zip(bars, values), start=1):
        ax.text(bar.get_x() + bar.get_width() / 2, val + 1.0, f"{val:.1f}", ha="center", va="bottom", fontsize=9)
        ax.text(bar.get_x() + bar.get_width() / 2, 2.0, f"#{i}", ha="center", va="bottom", fontsize=9, color="#1f1f1f")

    ax.set_ylabel("Composite Score (0-100)")
    ax.set_title("CNI Composite Ranking (Performance + Consistency)\n"
                 f"(hardcoded snapshot from {', '.join(DATASET_META['source_files'].values())})")
    ax.set_ylim(0, max(values + [1.0]) * 1.2)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_path, bbox_inches="tight")
    plt.close(fig)
    print(f"  ✔ Saved: {out_path}")


if __name__ == "__main__":
    main()
