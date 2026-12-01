#!/usr/bin/env python3
"""Print a local or checked-in benchmark JSON using the same metric definitions."""
import argparse
import json
from pathlib import Path
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from bench import report

parser=argparse.ArgumentParser()
parser.add_argument('result',type=Path)
args=parser.parse_args()
report(json.loads(args.result.read_text()))
