#!/usr/bin/env python3
"""Extended CNI ranking and consistency analysis from parsed benchmark CSVs."""

import argparse
import csv
import json
from datetime import datetime, timezone
from pathlib import Path

import numpy as np

from G_2_cni_analysis_common import (
    CNI_ORDER,
    DEFAULT_SCORE_WEIGHTS,
    collect_scoring_metrics,
    compute_composite_scores,
    default_project_root,
)


def to_num(value: float, digits: int = 6):
    if np.isnan(value):
        return None
    return round(float(value), digits)


def write_csv(rows: list[dict], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)


def write_markdown(rows: list[dict], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "w") as f:
        f.write("# CNI Performance Analysis\n\n")
        f.write("Composite ranking with throughput + overhead as primary signals, UDP loss as secondary, and latency as low-priority context.\n\n")
        f.write("| Rank | CNI | Final Score | Performance | Consistency | TCP (Gbps) | Loaded CPU (m) | Loaded Mem (MiB) | UDP Loss (%) | Latency (ms, optional) |\n")
        f.write("|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|\n")
        for row in rows:
            f.write(
                f"| {row['rank']} | {row['cni']} | {row['final_score']:.2f} | {row['performance_score']:.2f} | "
                f"{row['consistency_score']:.2f} | {row['tcp_mean_gbps']:.4f} | {row['cpu_loaded_m']:.1f} | {row['mem_loaded_mib']:.1f} | {row['udp_loss_pct']:.3f} | {row['latency_avg_ms']:.3f} |\n"
            )

        if rows:
            f.write("\n")
            f.write(f"Best overall by this scoring model: **{rows[0]['cni']}**.\n")


def main() -> None:
    ap = argparse.ArgumentParser(description="Generate CNI ranking and consistency analysis")
    ap.add_argument("--results-dir", default=None, help="Path to results directory containing parsed CSVs")
    ap.add_argument("--out-dir", default=None, help="Output directory for analysis files")
    args = ap.parse_args()

    project_root = default_project_root(Path(__file__))
    results_dir = Path(args.results_dir) if args.results_dir else project_root / "results"
    out_dir = Path(args.out_dir) if args.out_dir else results_dir / "analysis"

    metrics = collect_scoring_metrics(results_dir)
    scores = compute_composite_scores(metrics)

    ranked_rows = []
    for cni in CNI_ORDER:
        metric_row = metrics[cni]
        score_row = scores[cni]
        if np.isnan(score_row["final_score"]):
            continue
        ranked_rows.append({
            "cni": cni,
            "tcp_mean_gbps": metric_row["tcp_mean"],
            "tcp_cv": metric_row["tcp_cv"],
            "latency_avg_ms": metric_row["latency_mean"],
            "latency_cv": metric_row["latency_cv"],
            "udp_thr_gbps": metric_row["udp_thr_mean"],
            "udp_loss_pct": metric_row["udp_loss_mean"],
            "cpu_loaded_m": metric_row["cpu_loaded"],
            "mem_loaded_mib": metric_row["mem_loaded"],
            "performance_score": score_row["performance_score"],
            "consistency_score": score_row["consistency_score"],
            "final_score": score_row["final_score"],
            "normalized": score_row["normalized"],
        })

    if not ranked_rows:
        raise SystemExit("No valid data found. Ensure throughput.csv, latency.csv, and udp.csv exist in results/.")

    ranked_rows.sort(key=lambda row: row["final_score"], reverse=True)
    for idx, row in enumerate(ranked_rows, start=1):
        row["rank"] = idx

    csv_path = out_dir / "cni_performance_summary.csv"
    json_path = out_dir / "cni_performance_summary.json"
    md_path = out_dir / "cni_performance_report.md"

    csv_rows = []
    for row in ranked_rows:
        csv_rows.append({
            "rank": row["rank"],
            "cni": row["cni"],
            "tcp_mean_gbps": round(row["tcp_mean_gbps"], 6),
            "tcp_cv": round(row["tcp_cv"], 6),
            "latency_avg_ms": round(row["latency_avg_ms"], 6),
            "latency_cv": round(row["latency_cv"], 6),
            "udp_thr_gbps": round(row["udp_thr_gbps"], 6),
            "udp_loss_pct": round(row["udp_loss_pct"], 6),
            "cpu_loaded_m": round(row["cpu_loaded_m"], 6) if not np.isnan(row["cpu_loaded_m"]) else "",
            "mem_loaded_mib": round(row["mem_loaded_mib"], 6) if not np.isnan(row["mem_loaded_mib"]) else "",
            "performance_score": round(row["performance_score"], 4),
            "consistency_score": round(row["consistency_score"], 4),
            "final_score": round(row["final_score"], 4),
        })

    write_csv(csv_rows, csv_path)
    write_markdown(ranked_rows, md_path)

    payload = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "weights": DEFAULT_SCORE_WEIGHTS,
        "rows": [
            {
                "rank": row["rank"],
                "cni": row["cni"],
                "tcp_mean_gbps": to_num(row["tcp_mean_gbps"]),
                "tcp_cv": to_num(row["tcp_cv"]),
                "latency_avg_ms": to_num(row["latency_avg_ms"]),
                "latency_cv": to_num(row["latency_cv"]),
                "udp_thr_gbps": to_num(row["udp_thr_gbps"]),
                "udp_loss_pct": to_num(row["udp_loss_pct"]),
                "cpu_loaded_m": to_num(row["cpu_loaded_m"]),
                "mem_loaded_mib": to_num(row["mem_loaded_mib"]),
                "performance_score": to_num(row["performance_score"], 4),
                "consistency_score": to_num(row["consistency_score"], 4),
                "final_score": to_num(row["final_score"], 4),
                "normalized": {k: to_num(v, 4) for k, v in row["normalized"].items()},
            }
            for row in ranked_rows
        ],
    }

    json_path.parent.mkdir(parents=True, exist_ok=True)
    with open(json_path, "w") as f:
        json.dump(payload, f, indent=2)

    print(f"  ✔ {csv_path}")
    print(f"  ✔ {json_path}")
    print(f"  ✔ {md_path}")
    print("  ℹ Run plot_cni_composite_scores.py to generate composite score chart")


if __name__ == "__main__":
    main()
