#!/usr/bin/env python3
"""Collect loop, cold/warm cache and presentation samples on each QA simulator."""
import argparse
from pathlib import Path
from playback_benchmark import ROOT, run_benchmark

parser = argparse.ArgumentParser()
parser.add_argument('--source-root', type=Path, default=ROOT)
parser.add_argument('--label', required=True)
parser.add_argument('--build-only', action='store_true')
args = parser.parse_args()
raise SystemExit(run_benchmark(
    source=args.source_root.resolve(), label=args.label, device='both', test_class='PlaybackLoopBenchmarkTests',
    log_name='loop.log', result_prefix='Loop', derived_data=ROOT/'build'/('Loop-' + args.label),
    reports={'playback-loop.json': 'loop.json'}, build_only=args.build_only))
