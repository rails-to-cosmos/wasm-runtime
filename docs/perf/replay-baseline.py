#!/usr/bin/env python3
"""Measure a pinned Org Glance synthetic replay baseline and write raw CSV."""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time

# Org Glance 10de14cfc9d3c5d1cb36e43460896531c382a42e.
PINNED_SOURCES = {
    "org-glance-storage.el": "83037381b0b88f63237a649cdfdfde3f7de6162f8948fd4c0bdb21e486499cc0",
    "org-glance-graph.el": "32b628835d63647e04a575a27f10693f181e49872edbc1bdb8df2a917dfcf432",
}
SEGMENT_RECORDS = 2048
MODES = ("full", "decode")
GUEST_MODES = ("full", "cold", "reused")
DRIVER = Path(__file__).with_suffix(".el")
COLUMNS = (
    "records", "distinct_ids", "log_bytes", "pair", "position", "mode",
    "scan_ms", "process_ms", "peak_rss_bytes",
)


def fixture(directory, records, distinct):
    """Write JSONL with fixed-width IDs and titles and an open segment last."""
    meta = directory / ".org-glance" / "meta"
    meta.mkdir(parents=True)
    sealed = []
    log_bytes = 0
    for offset in range(0, records, SEGMENT_RECORDS):
        end = min(offset + SEGMENT_RECORDS, records)
        name = "headlines.jsonl"
        if end < records:
            name = f"seg-{len(sealed) + 1:010d}.jsonl"
            sealed.append(name)
        with (meta / name).open("wb") as stream:
            for index in range(offset, end):
                record = {
                    "id": f"synthetic-{index % distinct:08d}",
                    "seq": index + 1,
                    "title": f"Headline {index:08d}",
                    "state": "TODO",
                    "tags": ["synthetic", "baseline"],
                }
                line = json.dumps(record, separators=(",", ":")).encode("ascii") + b"\n"
                log_bytes += stream.write(line)
    (meta / "MANIFEST").write_text(
        json.dumps({"version": 2, "segments": sealed}) + "\n", encoding="ascii"
    )
    return log_bytes


def measure(command, system, env):
    """Return scan time, process elapsed time and peak resident bytes."""
    if system == "Darwin":
        timer = ["/usr/bin/time", "-l"]
        rss_pattern = r"^\s*(\d+)\s+maximum resident set size"
        rss_scale = 1
    else:
        timer = ["/usr/bin/time", "-f", "peak_rss_kib %M"]
        rss_pattern = r"^peak_rss_kib (\d+)$"
        rss_scale = 1024
    start = time.monotonic_ns()
    sample = subprocess.run(
        timer + command, capture_output=True, text=True, env=env, check=False,
    )
    process_ms = (time.monotonic_ns() - start) / 1e6
    if sample.returncode:
        raise RuntimeError(sample.stderr.strip())
    rss = re.search(rss_pattern, sample.stderr, flags=re.MULTILINE)
    if rss is None:
        raise RuntimeError(f"Unable to read peak RSS from {sample.stderr!r}")
    return float(sample.stdout), process_ms, int(rss[1]) * rss_scale


def sample_order(pair, guest):
    """Alternate the baseline pair, or cycle the guest modes over all orders."""
    modes = MODES
    if guest:
        rotation = (pair - 1) % len(GUEST_MODES)
        modes = GUEST_MODES[rotation:] + GUEST_MODES[:rotation]
    return modes if pair % 2 else reversed(modes)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("glance", type=Path, help="directory containing pinned Org Glance")
    parser.add_argument("--dep", type=Path, action="append", default=[],
                        help="dependency directory to add to Emacs load-path (repeatable)")
    parser.add_argument("--emacs", default="emacs")
    parser.add_argument("--pairs", type=int, default=20)
    parser.add_argument("--guest", type=Path, help="compare a compiled replay guest")
    parser.add_argument("--runtime", type=Path, default=DRIVER.resolve().parents[2],
                        help="wasm-runtime Lisp and native module directory")
    parser.add_argument("--check-guest", action="store_true",
                        help="run correctness checks in place of sampling")
    args = parser.parse_args()
    if args.pairs < 1:
        parser.error("--pairs must be positive")
    if args.check_guest and not args.guest:
        parser.error("--check-guest requires --guest")
    if args.guest and not args.guest.is_file():
        parser.error("--guest must name a compiled guest file")
    system = platform.system()
    if system not in ("Darwin", "Linux"):
        parser.error("peak RSS sampling requires macOS or GNU time on Linux")

    source = args.glance / "src" / "data"
    for filename, expected in PINNED_SOURCES.items():
        if hashlib.sha256((source / filename).read_bytes()).hexdigest() != expected:
            parser.error(f"{filename} does not match the pinned Org Glance source")

    env = dict(os.environ, LC_ALL="C")
    with tempfile.TemporaryDirectory(prefix="wasm-replay-") as directory:
        root = Path(directory)
        data = root / "data"
        shutil.copytree(source, data, ignore=shutil.ignore_patterns("*.elc"))
        driver = Path(shutil.copyfile(DRIVER, root / DRIVER.name))
        emacs = [args.emacs, "-Q", "--batch", "-L", str(data)]
        for dep in args.dep:
            emacs.extend(("-L", str(dep.resolve())))
        sources = [str(data / filename) for filename in PINNED_SOURCES]
        guest_worker = []
        if args.guest:
            emacs.extend(("-L", str(args.runtime.resolve())))
            adapter = Path(shutil.copyfile(DRIVER.with_name("replay-guest.el"),
                                           root / "replay-guest.el"))
            sources.append(str(adapter))
            guest_worker = ["-l", str(adapter.with_suffix(".elc"))]
        subprocess.run(
            emacs + ["-f", "batch-byte-compile"] + sources + [str(driver)],
            env=env, stdout=sys.stderr, check=True,
        )
        worker = ["-l", str(driver.with_suffix(".elc")),
                  "-f", "wasm-replay-baseline-run"]
        if args.check_guest:
            checks = emacs + guest_worker + ["-l", str(DRIVER.with_name("replay-guest-test.el")), "-f"]
            subprocess.run(checks + ["wasm-replay-guest-test-run", str(args.guest.resolve())],
                           env=env, check=True)
        writer = csv.writer(sys.stdout, lineterminator="\n")
        if not args.check_guest:
            writer.writerow(COLUMNS)
        warm_graph = root / "warm"
        if args.guest and not args.check_guest:
            fixture(warm_graph, 2, 1)
        for records in (256, 8192):
            for distinct in (records, 16):
                graph = root / f"log-{records}-{distinct}"
                log_bytes = fixture(graph, records, distinct)
                if args.check_guest:
                    subprocess.run(
                        checks + ["wasm-replay-guest-test-fixture",
                                  str(args.guest.resolve()), str(graph)],
                        env=env, check=True,
                    )
                    continue
                for pair in range(1, args.pairs + 1):
                    for position, mode in enumerate(sample_order(pair, args.guest), 1):
                        command = emacs.copy()
                        arguments = [str(graph), mode, str(records), str(distinct)]
                        if mode in GUEST_MODES[1:]:
                            command.extend(guest_worker)
                            arguments.append(str(args.guest.resolve()))
                        if mode == "reused":
                            arguments.append(str(warm_graph))
                        scan_ms, process_ms, rss = measure(
                            command + worker + arguments, system, env,
                        )
                        writer.writerow((records, distinct, log_bytes, pair, position, mode,
                                         f"{scan_ms:.6f}", f"{process_ms:.6f}", rss))
                    sys.stdout.flush()


if __name__ == "__main__":
    main()
