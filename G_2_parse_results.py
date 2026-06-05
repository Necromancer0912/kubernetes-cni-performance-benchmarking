#!/usr/bin/env python3
"""
G_2_parse_results.py — hardcoded benchmark dataset -> structured CSVs
Group 2 | Part 4.1

Usage:
    python3 G_2_parse_results.py [--out-dir <path>]

Writes:
    results/throughput.csv   — columns: cni, run, throughput_gbps, retransmits
    results/latency.csv      — columns: cni, run, min_ms, avg_ms, max_ms, mdev_ms
    results/udp.csv          — columns: cni, run, throughput_gbps, lost_pct, lost_pkts
    results/overhead_agg.csv — columns: cni, phase, cpu_m_mean, cpu_m_stdev,
                                         mem_mib_mean, mem_mib_stdev, samples
"""

import argparse
import csv
from pathlib import Path

from G_2_plot_data_hardcoded import CNI_ORDER, PLOT_DATA


def build_throughput_rows() -> list[dict]:
    rows: list[dict] = []
    for cni in CNI_ORDER:
        for run, value in enumerate(PLOT_DATA["throughput_gbps"].get(cni, []), start=1):
            rows.append({
                "cni": cni,
                "run": run,
                "throughput_gbps": round(float(value), 4),
                "retransmits": 0,
            })
    return rows


def build_latency_rows() -> list[dict]:
    rows: list[dict] = []
    for cni in CNI_ORDER:
        mins = [float(v) for v in PLOT_DATA["latency_min_ms"].get(cni, [])]
        avgs = [float(v) for v in PLOT_DATA["latency_avg_ms"].get(cni, [])]
        maxs = [float(v) for v in PLOT_DATA["latency_max_ms"].get(cni, [])]
        run_count = min(len(mins), len(avgs), len(maxs))
        for idx in range(run_count):
            rows.append({
                "cni": cni,
                "run": idx + 1,
                "min_ms": round(mins[idx], 3),
                "avg_ms": round(avgs[idx], 3),
                "max_ms": round(maxs[idx], 3),
                "mdev_ms": 0.0,
            })
    return rows


def build_udp_rows() -> list[dict]:
    rows: list[dict] = []
    for cni in CNI_ORDER:
        thr = [float(v) for v in PLOT_DATA["udp_throughput_gbps"].get(cni, [])]
        loss = [float(v) for v in PLOT_DATA["udp_loss_pct"].get(cni, [])]
        run_count = min(len(thr), len(loss))
        for idx in range(run_count):
            rows.append({
                "cni": cni,
                "run": idx + 1,
                "throughput_gbps": round(thr[idx], 4),
                "lost_pct": round(loss[idx], 4),
                "lost_pkts": 0,
            })
    return rows


def build_overhead_rows() -> list[dict]:
    rows: list[dict] = []
    for cni in CNI_ORDER:
        phases = PLOT_DATA["overhead"].get(cni, {})
        for phase in ("idle", "loaded"):
            payload = phases.get(phase)
            if not payload:
                continue
            rows.append({
                "cni": cni,
                "phase": phase,
                "cpu_m_mean": round(float(payload.get("cpu_m_mean", 0.0)), 2),
                "cpu_m_stdev": round(float(payload.get("cpu_m_stdev", 0.0)), 2),
                "mem_mib_mean": round(float(payload.get("mem_mib_mean", 0.0)), 2),
                "mem_mib_stdev": round(float(payload.get("mem_mib_stdev", 0.0)), 2),
                "samples": int(payload.get("samples", 0)),
            })
    return rows


def write_csv(rows: list[dict], out_path: Path) -> None:
    if not rows:
        print(f"  [skip] no data for {out_path.name}")
        return

    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)
    print(f"  ✔ {out_path}  ({len(rows)} rows)")


def main() -> None:
    ap = argparse.ArgumentParser(description="Write parsed benchmark CSVs from hardcoded project dataset")
    ap.add_argument("--out-dir", default=None, help="Output directory for generated CSV files")
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    out_dir = Path(args.out_dir) if args.out_dir else project_root / "results"

    print(f"Output directory: {out_dir}")
    print("Building CSVs from embedded hardcoded dataset...")

    tp_rows = build_throughput_rows()
    lat_rows = build_latency_rows()
    udp_rows = build_udp_rows()
    oh_rows = build_overhead_rows()

    write_csv(tp_rows, out_dir / "throughput.csv")
    write_csv(lat_rows, out_dir / "latency.csv")
    write_csv(udp_rows, out_dir / "udp.csv")
    write_csv(oh_rows, out_dir / "overhead_agg.csv")

    print()
    print("Done. Summary:")
    print(f"  Throughput: {len(tp_rows)} rows")
    print(f"  Latency:    {len(lat_rows)} rows")
    print(f"  UDP:        {len(udp_rows)} rows")
    print(f"  Overhead:   {len(oh_rows)} rows")


if __name__ == "__main__":
    main()
