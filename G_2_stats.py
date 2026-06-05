#!/usr/bin/env python3
"""
G_2_stats.py — Benchmark Statistics Summary
Group 2 | Part 4.2

Usage:
    python3 G_2_stats.py [--results-dir <path>] [--json]

Reads the parsed CSVs produced by G_2_parse_results.py and prints a
formatted statistics table (mean, stdev, median, min, max) for every
metric × CNI combination.

With --json: also writes results/stats_summary.json
"""

import argparse
import csv
import json
import statistics
import sys
from collections import defaultdict
from pathlib import Path

# ── ANSI colours ──────────────────────────────────────────────────────────────
RESET  = "\033[0m"
BOLD   = "\033[1m"
CYAN   = "\033[1;36m"
GREEN  = "\033[0;32m"
YELLOW = "\033[0;33m"
DIM    = "\033[2m"


def _c(text: str, code: str) -> str:
    return f"{code}{text}{RESET}"


# ── CNI order ─────────────────────────────────────────────────────────────────
CNI_ORDER  = ["flannel", "calico_vxlan", "calico_bgp", "cilium"]
CNI_ALIASES = {
    "flannel": ["flannel"],
    "calico_vxlan": ["calico_vxlan"],
    "calico_bgp": ["calico_bgp"],
    "cilium": ["cilium", "cilium_ebpf"],
}
CNI_CANONICAL = {
    alias: canonical for canonical, aliases in CNI_ALIASES.items() for alias in aliases
}
CNI_LABELS = {
    "flannel":      "Flannel (VXLAN)",
    "calico_vxlan": "Calico  (VXLAN)",
    "calico_bgp":   "Calico  (BGP)  ",
    "cilium":       "Cilium  (eBPF) ",
}


def canonical_cni(name: str) -> str:
    return CNI_CANONICAL.get(name, name)


# ── Statistics helper ─────────────────────────────────────────────────────────
def stats(values: list[float]) -> dict:
    if not values:
        return {"n": 0, "mean": 0, "stdev": 0, "median": 0, "min": 0, "max": 0}
    return {
        "n":      len(values),
        "mean":   statistics.mean(values),
        "stdev":  statistics.stdev(values) if len(values) > 1 else 0.0,
        "median": statistics.median(values),
        "min":    min(values),
        "max":    max(values),
    }


# ── CSV reader ────────────────────────────────────────────────────────────────
def read_csv(path: Path) -> list[dict]:
    if not path.exists():
        return []
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


# ── Print section header ──────────────────────────────────────────────────────
def section(title: str) -> None:
    line = "─" * 72
    print()
    print(_c(f"  {title}", CYAN + BOLD))
    print(_c(f"  {line}", DIM))
    print(_c(f"  {'CNI':<22}{'N':>3}  {'Mean':>8}  {'Stdev':>7}  {'Median':>8}  {'Min':>8}  {'Max':>8}", BOLD))
    print(_c(f"  {line}", DIM))


def row_line(label: str, s: dict, fmt: str = ".4f") -> None:
    if s["n"] == 0:
        print(f"  {label:<22}{'—':>3}  {'N/A':>8}")
        return
    print(
        f"  {label:<22}{s['n']:>3}"
        f"  {s['mean']:{fmt}}"
        f"  {s['stdev']:{fmt}}"
        f"  {s['median']:{fmt}}"
        f"  {s['min']:{fmt}}"
        f"  {s['max']:{fmt}}"
    )


# ── Main ──────────────────────────────────────────────────────────────────────
def main() -> None:
    ap = argparse.ArgumentParser(description="Print benchmark statistics")
    ap.add_argument("--results-dir", default=None)
    ap.add_argument("--json", action="store_true", help="Also write stats_summary.json")
    ap.add_argument(
        "--with-latency",
        action="store_true",
        help="Include latency sections in output (disabled by default for throughput-first workflow)",
    )
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    results_dir = Path(args.results_dir) if args.results_dir else project_root / "results"

    print()
    print(_c("=" * 74, CYAN + BOLD))
    print(_c("  CNI Plugin Performance — Statistical Summary", CYAN + BOLD))
    print(_c("  Group 2 | MT25041 · MT25082 · MT25085 · MT25190", DIM))
    print(_c("=" * 74, CYAN + BOLD))

    summary: dict = {}
    summary["latency_included"] = args.with_latency

    # ── TCP Throughput ────────────────────────────────────────────────────────
    tp_rows = read_csv(results_dir / "throughput.csv")
    by_cni: dict = defaultdict(list)
    for r in tp_rows:
        try:
            key = canonical_cni(r["cni"])
            by_cni[key].append(float(r["throughput_gbps"]))
        except (KeyError, ValueError):
            pass

    section("TCP THROUGHPUT  (Gbps)  ·  5 × 60 s iPerf3  ·  pod-to-pod cross-node")
    tp_stats = {}
    for cni in CNI_ORDER:
        lbl = CNI_LABELS.get(cni, cni)
        s = stats(by_cni.get(cni, []))
        tp_stats[cni] = s
        row_line(lbl, s, ".4f")
    summary["throughput_gbps"] = tp_stats

    if args.with_latency:
        # ── ICMP Latency (avg RTT) ─────────────────────────────────────────────
        lat_rows = read_csv(results_dir / "latency.csv")
        by_cni_avg: dict = defaultdict(list)
        by_cni_max: dict = defaultdict(list)
        for r in lat_rows:
            try:
                key = canonical_cni(r["cni"])
                by_cni_avg[key].append(float(r["avg_ms"]))
                by_cni_max[key].append(float(r["max_ms"]))
            except (KeyError, ValueError):
                pass

        section("ICMP LATENCY — Average RTT  (ms)  ·  optional")
        lat_stats = {}
        for cni in CNI_ORDER:
            lbl = CNI_LABELS.get(cni, cni)
            s = stats(by_cni_avg.get(cni, []))
            lat_stats[cni] = s
            row_line(lbl, s, ".3f")
        summary["latency_avg_ms"] = lat_stats

        section("ICMP LATENCY — Max RTT  (ms)  ·  optional")
        lat_max_stats = {}
        for cni in CNI_ORDER:
            lbl = CNI_LABELS.get(cni, cni)
            s = stats(by_cni_max.get(cni, []))
            lat_max_stats[cni] = s
            row_line(lbl, s, ".3f")
        summary["latency_max_ms"] = lat_max_stats
    else:
        print()
        print(_c("  ICMP latency sections skipped (use --with-latency to include)", DIM))

    # ── UDP Throughput + Loss ──────────────────────────────────────────────────
    udp_rows = read_csv(results_dir / "udp.csv")
    by_cni_gbps: dict = defaultdict(list)
    by_cni_loss: dict = defaultdict(list)
    for r in udp_rows:
        try:
            key = canonical_cni(r["cni"])
            by_cni_gbps[key].append(float(r["throughput_gbps"]))
            by_cni_loss[key].append(float(r["lost_pct"]))
        except (KeyError, ValueError):
            pass

    section("UDP THROUGHPUT  (Gbps)  ·  3 × 30 s iPerf3 @ 100 Mbps target")
    udp_gbps_stats = {}
    for cni in CNI_ORDER:
        lbl = CNI_LABELS.get(cni, cni)
        s = stats(by_cni_gbps.get(cni, []))
        udp_gbps_stats[cni] = s
        row_line(lbl, s, ".4f")
    summary["udp_throughput_gbps"] = udp_gbps_stats

    section("UDP PACKET LOSS  (%)  ·  3 × 30 s iPerf3 @ 100 Mbps target")
    udp_loss_stats = {}
    for cni in CNI_ORDER:
        lbl = CNI_LABELS.get(cni, cni)
        s = stats(by_cni_loss.get(cni, []))
        udp_loss_stats[cni] = s
        row_line(lbl, s, ".3f")
    summary["udp_lost_pct"] = udp_loss_stats

    # ── CNI Daemon Overhead ────────────────────────────────────────────────────
    oh_rows = read_csv(results_dir / "overhead_agg.csv")
    oh_by_cni: dict = defaultdict(dict)
    for r in oh_rows:
        try:
            key = canonical_cni(r["cni"])
            oh_by_cni[key][r["phase"]] = {
                "cpu_m_mean":    float(r["cpu_m_mean"]),
                "cpu_m_stdev":   float(r["cpu_m_stdev"]),
                "mem_mib_mean":  float(r["mem_mib_mean"]),
                "mem_mib_stdev": float(r["mem_mib_stdev"]),
                "samples":       int(r["samples"]),
            }
        except (KeyError, ValueError):
            pass

    if oh_by_cni:
        print()
        print(_c("  CNI DAEMON OVERHEAD  (per-worker-node, sum of all CNI pod containers)", CYAN + BOLD))
        print(_c("  " + "─" * 72, DIM))
        hdr = f"  {'CNI':<22}  {'IDLE cpu(m)':>11}  {'IDLE mem(MiB)':>14}  {'LOADED cpu(m)':>13}  {'LOADED mem(MiB)':>15}"
        print(_c(hdr, BOLD))
        print(_c("  " + "─" * 72, DIM))
        oh_summary = {}
        for cni in CNI_ORDER:
            lbl = CNI_LABELS.get(cni, cni)
            phases = oh_by_cni.get(cni, {})
            idle   = phases.get("idle",   {})
            loaded = phases.get("loaded", {})
            ic  = idle.get("cpu_m_mean", 0)
            im  = idle.get("mem_mib_mean", 0)
            lc  = loaded.get("cpu_m_mean", 0)
            lm  = loaded.get("mem_mib_mean", 0)
            if not idle and not loaded:
                print(f"  {lbl:<22}  {'N/A':>11}  {'N/A':>14}  {'N/A':>13}  {'N/A':>15}")
            else:
                print(f"  {lbl:<22}  {ic:>10.1f}m  {im:>13.1f}  {lc:>12.1f}m  {lm:>15.1f}")
            oh_summary[cni] = {"idle": idle, "loaded": loaded}
        summary["overhead"] = oh_summary

    print()
    print(_c("=" * 74, DIM))
    print()

    # ── Optional JSON output ──────────────────────────────────────────────────
    if args.json:
        def _conv(o):
            if isinstance(o, float): return round(o, 6)
            raise TypeError(type(o))
        out = results_dir / "stats_summary.json"
        out.parent.mkdir(parents=True, exist_ok=True)
        with open(out, "w") as f:
            json.dump(summary, f, indent=2, default=_conv)
        print(f"  ✔ JSON summary written to {out}")
        print()


if __name__ == "__main__":
    main()
