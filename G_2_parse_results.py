#!/usr/bin/env python3
"""
G_2_parse_results.py — Raw benchmark output → structured CSVs
Group 2 | Part 4.1

Usage:
    python3 G_2_parse_results.py [--results-dir <path>]

Reads:
    results/throughput/<cni>_tcp_run*.json
    results/latency/<cni>_ping_run*.txt
    results/udp/<cni>_udp_run*.json
    results/overhead/<cni>_overhead.csv

Produces:
    results/throughput.csv   — columns: cni, run, throughput_gbps, retransmits
    results/latency.csv      — columns: cni, run, min_ms, avg_ms, max_ms, mdev_ms
    results/udp.csv          — columns: cni, run, throughput_gbps, lost_pct, lost_pkts
    results/overhead_agg.csv — columns: cni, phase, cpu_m_mean, cpu_m_stdev,
                                         mem_mib_mean, mem_mib_stdev, samples
"""

import argparse
import csv
import json
import re
import sys
from pathlib import Path

# ── CNI order for the report ──────────────────────────────────────────────────
CNI_ORDER = ["flannel", "calico_vxlan", "calico_bgp", "cilium"]

# Matches both standard Linux and BusyBox 1.28 ping RTT summary lines
_RTT_RE = re.compile(
    r"(?:rtt|round-trip)\s+min/avg/max(?:/mdev)?\s*=\s*"
    r"([\d.]+)/([\d.]+)/([\d.]+)(?:/([\d.]+))?\s*ms",
    re.IGNORECASE,
)


# ─────────────────────────── Throughput ──────────────────────────────────────
def parse_throughput(results_dir: Path) -> list[dict]:
    rows = []
    tdir = results_dir / "throughput"
    if not tdir.is_dir():
        print(f"  [warn] no throughput dir: {tdir}", file=sys.stderr)
        return rows

    for cni in CNI_ORDER:
        run_files = sorted(tdir.glob(f"{cni}_tcp_run*.json"))
        for run_num, path in enumerate(run_files, 1):
            try:
                with open(path) as f:
                    d = json.load(f)
                end = d["end"]
                if "sum_received" in end:
                    bps = end["sum_received"]["bits_per_second"]
                elif "sum" in end:
                    bps = end["sum"]["bits_per_second"]
                else:
                    bps = sum(s["receiver"]["bits_per_second"]
                              for s in end.get("streams", []))
                retransmits = end.get("sum_sent", {}).get("retransmits", 0)
                rows.append({
                    "cni": cni,
                    "run": run_num,
                    "throughput_gbps": round(bps / 1e9, 4),
                    "retransmits": retransmits,
                })
            except Exception as e:
                print(f"  [warn] throughput {path.name}: {e}", file=sys.stderr)
    return rows


# ─────────────────────────── Latency ─────────────────────────────────────────
def parse_latency(results_dir: Path) -> list[dict]:
    rows = []
    ldir = results_dir / "latency"
    if not ldir.is_dir():
        print(f"  [warn] no latency dir: {ldir}", file=sys.stderr)
        return rows

    for cni in CNI_ORDER:
        run_files = sorted(ldir.glob(f"{cni}_ping_run*.txt"))
        for run_num, path in enumerate(run_files, 1):
            try:
                text = path.read_text()
                m = _RTT_RE.search(text)
                if not m:
                    print(f"  [warn] no RTT line in {path.name}", file=sys.stderr)
                    continue
                min_ms, avg_ms, max_ms = float(m.group(1)), float(m.group(2)), float(m.group(3))
                mdev_ms = float(m.group(4)) if m.group(4) else 0.0
                rows.append({
                    "cni": cni,
                    "run": run_num,
                    "min_ms": min_ms,
                    "avg_ms": avg_ms,
                    "max_ms": max_ms,
                    "mdev_ms": mdev_ms,
                })
            except Exception as e:
                print(f"  [warn] latency {path.name}: {e}", file=sys.stderr)
    return rows


# ─────────────────────────── UDP ─────────────────────────────────────────────
def parse_udp(results_dir: Path) -> list[dict]:
    rows = []
    udir = results_dir / "udp"
    if not udir.is_dir():
        print(f"  [warn] no udp dir: {udir}", file=sys.stderr)
        return rows

    for cni in CNI_ORDER:
        run_files = sorted(udir.glob(f"{cni}_udp_run*.json"))
        for run_num, path in enumerate(run_files, 1):
            try:
                with open(path) as f:
                    d = json.load(f)
                end = d["end"]
                # For UDP client-side JSON:
                #   end.sum           = sender summary (target bandwidth, always near 900M)
                #   end.sum_received  = receiver summary (actual received throughput + loss stats)
                # Always prefer the receiver-side throughput; fall back to sum only when absent.
                sum_recv = end.get("sum_received") or {}
                sum_any  = end.get("sum") or sum_recv
                bps       = sum_recv.get("bits_per_second") or sum_any.get("bits_per_second", 0)
                lost_pct  = sum_any.get("lost_percent",  0.0)   # loss is in sender sum
                lost_pkts = sum_any.get("lost_packets",  0)
                rows.append({
                    "cni": cni,
                    "run": run_num,
                    "throughput_gbps": round(bps / 1e9, 4),
                    "lost_pct": round(float(lost_pct), 4),
                    "lost_pkts": lost_pkts,
                })
            except Exception as e:
                print(f"  [warn] udp {path.name}: {e}", file=sys.stderr)
    return rows


# ─────────────────────────── Overhead (aggregate) ────────────────────────────
def parse_overhead(results_dir: Path) -> list[dict]:
    """Aggregate per-sample overhead CSV into per-phase mean/stdev rows."""
    import statistics
    from collections import defaultdict

    rows = []
    odir = results_dir / "overhead"
    if not odir.is_dir():
        print(f"  [warn] no overhead dir: {odir}", file=sys.stderr)
        return rows

    for cni in CNI_ORDER:
        csv_path = odir / f"{cni}_overhead.csv"
        if not csv_path.exists():
            continue
        try:
            phase_data: dict = defaultdict(lambda: {"cpu_m": [], "mem_mib": []})
            with open(csv_path, newline="") as f:
                for row in csv.DictReader(f):
                    try:
                        phase_data[row["phase"]]["cpu_m"].append(float(row["cpu_m"]))
                        phase_data[row["phase"]]["mem_mib"].append(float(row["mem_mib"]))
                    except (KeyError, ValueError):
                        pass

            for phase, vals in phase_data.items():
                cv, mv = vals["cpu_m"], vals["mem_mib"]
                if not cv:
                    continue
                rows.append({
                    "cni": cni,
                    "phase": phase,
                    "cpu_m_mean":    round(statistics.mean(cv), 2),
                    "cpu_m_stdev":   round(statistics.stdev(cv) if len(cv) > 1 else 0, 2),
                    "mem_mib_mean":  round(statistics.mean(mv), 2),
                    "mem_mib_stdev": round(statistics.stdev(mv) if len(mv) > 1 else 0, 2),
                    "samples": len(cv),
                })
        except Exception as e:
            print(f"  [warn] overhead {csv_path.name}: {e}", file=sys.stderr)
    return rows


# ─────────────────────────── Write CSV ───────────────────────────────────────
def write_csv(rows: list[dict], out_path: Path) -> None:
    if not rows:
        print(f"  [skip] no data for {out_path.name}", file=sys.stderr)
        return
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=rows[0].keys())
        w.writeheader()
        w.writerows(rows)
    print(f"  ✔ {out_path}  ({len(rows)} rows)")


# ─────────────────────────── Main ────────────────────────────────────────────
def main() -> None:
    ap = argparse.ArgumentParser(description="Parse benchmark results to CSVs")
    ap.add_argument("--results-dir", default=None,
                    help="Path to the results/ directory (default: ../results)")
    args = ap.parse_args()

    script_dir = Path(__file__).parent
    project_root = script_dir if (script_dir / "G_2_orchestrator.sh").exists() else script_dir.parent
    results_dir = Path(args.results_dir) if args.results_dir else project_root / "results"

    print(f"Results directory: {results_dir}")
    print()

    # Throughput
    print("Parsing TCP throughput...")
    tp_rows = parse_throughput(results_dir)
    write_csv(tp_rows, results_dir / "throughput.csv")

    # Latency
    print("Parsing ICMP latency...")
    lat_rows = parse_latency(results_dir)
    write_csv(lat_rows, results_dir / "latency.csv")

    # UDP
    print("Parsing UDP results...")
    udp_rows = parse_udp(results_dir)
    write_csv(udp_rows, results_dir / "udp.csv")

    # Overhead
    print("Aggregating overhead...")
    oh_rows = parse_overhead(results_dir)
    write_csv(oh_rows, results_dir / "overhead_agg.csv")

    print()
    print("Done. Summary:")
    print(f"  Throughput: {len(tp_rows)} rows")
    print(f"  Latency:    {len(lat_rows)} rows")
    print(f"  UDP:        {len(udp_rows)} rows")
    print(f"  Overhead:   {len(oh_rows)} rows")


if __name__ == "__main__":
    main()
