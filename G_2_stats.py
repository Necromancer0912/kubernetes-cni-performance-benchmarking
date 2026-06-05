#!/usr/bin/env python3
"""
G_2_stats.py — Benchmark Statistics Summary from hardcoded dataset
Group 2 | Part 4.2

Usage:
    python3 G_2_stats.py [--json]

Computes statistics directly from embedded benchmark values.
With --json: also writes results/stats_summary.json
"""

import argparse
import json
import statistics
from pathlib import Path

from G_2_plot_data_hardcoded import BENCHMARK_CONTEXT, CNI_LABELS, CNI_ORDER, PLOT_DATA

# -- ANSI colours -------------------------------------------------------------
RESET = "\033[0m"
BOLD = "\033[1m"
CYAN = "\033[1;36m"
DIM = "\033[2m"


def _c(text: str, code: str) -> str:
    return f"{code}{text}{RESET}"


def stats(values: list[float]) -> dict:
    if not values:
        return {"n": 0, "mean": 0, "stdev": 0, "median": 0, "min": 0, "max": 0}
    return {
        "n": len(values),
        "mean": statistics.mean(values),
        "stdev": statistics.stdev(values) if len(values) > 1 else 0.0,
        "median": statistics.median(values),
        "min": min(values),
        "max": max(values),
    }


def section(title: str) -> None:
    line = "-" * 72
    print()
    print(_c(f"  {title}", CYAN + BOLD))
    print(_c(f"  {line}", DIM))
    print(_c(f"  {'CNI':<22}{'N':>3}  {'Mean':>8}  {'Stdev':>7}  {'Median':>8}  {'Min':>8}  {'Max':>8}", BOLD))
    print(_c(f"  {line}", DIM))


def row_line(label: str, s: dict, fmt: str = ".4f") -> None:
    if s["n"] == 0:
        print(f"  {label:<22}{'-':>3}  {'N/A':>8}")
        return
    print(
        f"  {label:<22}{s['n']:>3}"
        f"  {s['mean']:{fmt}}"
        f"  {s['stdev']:{fmt}}"
        f"  {s['median']:{fmt}}"
        f"  {s['min']:{fmt}}"
        f"  {s['max']:{fmt}}"
    )


def main() -> None:
    ap = argparse.ArgumentParser(description="Print benchmark statistics from hardcoded project dataset")
    ap.add_argument("--json", action="store_true", help="Also write stats_summary.json")
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    results_dir = project_root / "results"

    print()
    print(_c("=" * 74, CYAN + BOLD))
    print(_c("  CNI Plugin Performance — Statistical Summary", CYAN + BOLD))
    print(_c("  Group 2 | MT25041 · MT25082 · MT25085 · MT25190", DIM))
    print(_c("=" * 74, CYAN + BOLD))

    summary: dict = {}

    # -- TCP throughput -------------------------------------------------------
    section("TCP THROUGHPUT  (Gbps)  ·  5 × 60 s iPerf3  ·  pod-to-pod cross-node")
    tp_stats = {}
    for cni in CNI_ORDER:
        values = [float(v) for v in PLOT_DATA["throughput_gbps"].get(cni, [])]
        s = stats(values)
        tp_stats[cni] = s
        row_line(CNI_LABELS.get(cni, cni), s, ".4f")
    summary["throughput_gbps"] = tp_stats

    # -- Latency (avg and max) -----------------------------------------------
    section(
        f"ICMP LATENCY — Average RTT  (ms)  ·  "
        f"{BENCHMARK_CONTEXT['latency_runs']} × {BENCHMARK_CONTEXT['latency_ping_count']} pings  ·  cross-node"
    )
    lat_stats = {}
    for cni in CNI_ORDER:
        values = [float(v) for v in PLOT_DATA["latency_avg_ms"].get(cni, [])]
        s = stats(values)
        lat_stats[cni] = s
        row_line(CNI_LABELS.get(cni, cni), s, ".3f")
    summary["latency_avg_ms"] = lat_stats

    section(
        f"ICMP LATENCY — Max RTT  (ms)  ·  "
        f"{BENCHMARK_CONTEXT['latency_runs']} × {BENCHMARK_CONTEXT['latency_ping_count']} pings  ·  cross-node"
    )
    lat_max_stats = {}
    for cni in CNI_ORDER:
        values = [float(v) for v in PLOT_DATA["latency_max_ms"].get(cni, [])]
        s = stats(values)
        lat_max_stats[cni] = s
        row_line(CNI_LABELS.get(cni, cni), s, ".3f")
    summary["latency_max_ms"] = lat_max_stats

    # -- UDP -----------------------------------------------------------------
    section(
        f"UDP THROUGHPUT  (Gbps)  ·  "
        f"{BENCHMARK_CONTEXT['udp_runs']} × {BENCHMARK_CONTEXT['udp_duration_s']} s "
        f"iPerf3 @ {BENCHMARK_CONTEXT['udp_target_bandwidth_label']} target"
    )
    udp_gbps_stats = {}
    for cni in CNI_ORDER:
        values = [float(v) for v in PLOT_DATA["udp_throughput_gbps"].get(cni, [])]
        s = stats(values)
        udp_gbps_stats[cni] = s
        row_line(CNI_LABELS.get(cni, cni), s, ".4f")
    summary["udp_throughput_gbps"] = udp_gbps_stats

    section(
        f"UDP PACKET LOSS  (%)  ·  "
        f"{BENCHMARK_CONTEXT['udp_runs']} × {BENCHMARK_CONTEXT['udp_duration_s']} s "
        f"iPerf3 @ {BENCHMARK_CONTEXT['udp_target_bandwidth_label']} target"
    )
    udp_loss_stats = {}
    for cni in CNI_ORDER:
        values = [float(v) for v in PLOT_DATA["udp_loss_pct"].get(cni, [])]
        s = stats(values)
        udp_loss_stats[cni] = s
        row_line(CNI_LABELS.get(cni, cni), s, ".3f")
    summary["udp_lost_pct"] = udp_loss_stats

    # -- Overhead -------------------------------------------------------------
    print()
    print(_c("  CNI DAEMON OVERHEAD  (per-worker-node, sum of all CNI pod containers)", CYAN + BOLD))
    print(_c("  " + "-" * 72, DIM))
    hdr = f"  {'CNI':<22}  {'IDLE cpu(m)':>11}  {'IDLE mem(MiB)':>14}  {'LOADED cpu(m)':>13}  {'LOADED mem(MiB)':>15}"
    print(_c(hdr, BOLD))
    print(_c("  " + "-" * 72, DIM))

    oh_summary: dict = {}
    for cni in CNI_ORDER:
        phases = PLOT_DATA["overhead"].get(cni, {})
        idle = phases.get("idle", {})
        loaded = phases.get("loaded", {})
        ic = float(idle.get("cpu_m_mean", 0.0))
        im = float(idle.get("mem_mib_mean", 0.0))
        lc = float(loaded.get("cpu_m_mean", 0.0))
        lm = float(loaded.get("mem_mib_mean", 0.0))

        if not idle and not loaded:
            print(f"  {CNI_LABELS.get(cni, cni):<22}  {'N/A':>11}  {'N/A':>14}  {'N/A':>13}  {'N/A':>15}")
        else:
            print(f"  {CNI_LABELS.get(cni, cni):<22}  {ic:>10.1f}m  {im:>13.1f}  {lc:>12.1f}m  {lm:>15.1f}")

        oh_summary[cni] = {
            "idle": idle,
            "loaded": loaded,
        }

    summary["overhead"] = oh_summary

    print()
    print(_c("=" * 74, DIM))
    print()

    if args.json:
        out = results_dir / "stats_summary.json"
        out.parent.mkdir(parents=True, exist_ok=True)

        def _conv(o):
            if isinstance(o, float):
                return round(o, 6)
            raise TypeError(type(o))

        with open(out, "w") as f:
            json.dump(summary, f, indent=2, default=_conv)

        print(f"  ✔ JSON summary written to {out}")
        print()


if __name__ == "__main__":
    main()
