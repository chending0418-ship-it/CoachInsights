#!/usr/bin/env python3
"""Collect Release editor timings from the dedicated QA simulators."""
import argparse
from playback_benchmark import ROOT, run_benchmark

parser = argparse.ArgumentParser()
parser.add_argument('--label', required=True)
parser.add_argument('--device', choices=['both', 'iphone', 'ipad'], default='both')
args = parser.parse_args()
raise SystemExit(run_benchmark(
    source=ROOT, label=args.label, device=args.device, test_class='PlaybackPerformanceTests',
    log_name='benchmark.log', result_prefix='Performance', derived_data=ROOT/'build/PlaybackBenchmark',
    reports={'playback-performance.json': 'metrics.json', 'playback-startup.json': 'startup.json'}))
