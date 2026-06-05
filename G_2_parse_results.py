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
CNI_ALIASES = {
    "flannel": ["flannel"],
    "calico_vxlan": ["calico_vxlan"],
    "calico_bgp": ["calico_bgp"],
    # Accept both historical and current cilium naming schemes.
    "cilium": ["cilium_ebpf", "cilium"],
}

# Matches both standard Linux and BusyBox 1.28 ping RTT summary lines
_RTT_RE = re.compile(
    r"(?:rtt|round-trip)\s+min/avg/max(?:/mdev)?\s*=\s*"
    r"([\d.]+)/([\d.]+)/([\d.]+)(?:/([\d.]+))?\s*ms",
    re.IGNORECASE,
)

_RUN_RE = re.compile(r"_run(\d+)")


def _extract_run_number(name: str) -> int | None:
    m = _RUN_RE.search(name)
    return int(m.group(1)) if m else None


def _collect_run_files(base_dir: Path, aliases: list[str], suffix: str) -> list[tuple[int, Path]]:
    """Collect run-numbered files with alias fallback, keeping alias priority."""
    by_run: dict[int, Path] = {}
    for alias in aliases:
        for path in sorted(base_dir.glob(f"{alias}_{suffix}_run*")):
            run_num = _extract_run_number(path.name)
            if run_num is None:
                continue
            # Keep the first seen file for a run based on alias priority.
            by_run.setdefault(run_num, path)
    return sorted(by_run.items(), key=lambda x: x[0])


def _pick_overhead_csv(base_dir: Path, aliases: list[str]) -> Path | None:
    for alias in aliases:
        candidate = base_dir / f"{alias}_overhead.csv"
        if candidate.exists():
            return candidate
    return None


# ─────────────────────────── Throughput ──────────────────────────────────────
def parse_throughput(results_dir: Path) -> list[dict]:
    rows = []
    tdir = results_dir / "throughput"
    if not tdir.is_dir():
        print(f"  [warn] no throughput dir: {tdir}", file=sys.stderr)
        return rows

    for cni in CNI_ORDER:
        aliases = CNI_ALIASES.get(cni, [cni])
        run_files = _collect_run_files(tdir, aliases, "tcp")
        for run_num, path in run_files:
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
        aliases = CNI_ALIASES.get(cni, [cni])
        run_files = _collect_run_files(ldir, aliases, "ping")
        for run_num, path in run_files:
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
        aliases = CNI_ALIASES.get(cni, [cni])
        run_files = _collect_run_files(udir, aliases, "udp")
        for run_num, path in run_files:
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
    """Aggregate overhead CSV into per-phase mean/stdev rows.

    Each input CSV row is per-container. For cluster-level CNI overhead, we must
    first sum all CNI containers within the same (epoch, phase) sample, then
    compute mean/stdev across those per-epoch totals.
    """
    import statistics
    from collections import defaultdict

    rows = []
    odir = results_dir / "overhead"
    if not odir.is_dir():
        print(f"  [warn] no overhead dir: {odir}", file=sys.stderr)
        return rows

    for cni in CNI_ORDER:
        aliases = CNI_ALIASES.get(cni, [cni])
        csv_path = _pick_overhead_csv(odir, aliases)
        if not csv_path:
            continue
        try:
            # phase -> epoch -> summed totals over all CNI containers
            epoch_totals: dict = defaultdict(lambda: defaultdict(lambda: {"cpu_m": 0.0, "mem_mib": 0.0}))
            with open(csv_path, newline="") as f:
                for row in csv.DictReader(f):
                    try:
                        phase = row["phase"].strip().lower()
                        epoch = row["epoch"]
                        epoch_totals[phase][epoch]["cpu_m"] += float(row["cpu_m"])
                        epoch_totals[phase][epoch]["mem_mib"] += float(row["mem_mib"])
                    except (KeyError, ValueError):
                        pass

            for phase, by_epoch in epoch_totals.items():
                cv = [tot["cpu_m"] for tot in by_epoch.values()]
                mv = [tot["mem_mib"] for tot in by_epoch.values()]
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
