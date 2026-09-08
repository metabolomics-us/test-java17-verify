#!/usr/bin/env bash
#
# test-slurm-partitions.sh — pins the partition table in slurm.conf.j2.
#
# `high` and `low` exist here only to carry the partition names hive uses, so a
# production-shaped job or config lands on whiteale instead of failing to submit.
# They are aliases over the same nodes, not capacity equivalents: hive's `high` is
# 151 nodes at 256GB+, ours is 7 at 57GB plus one at 245GB.
#
# The failure this guards against is a second `Default=YES`. Slurm takes the last
# default it parses, so adding one to `high` — the natural thing to do when
# "matching production", since `high` is hive's default — would silently move every
# partition-less submission off `compute` and onto a partition that exists only for
# its name.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TPL="$ROOT/ansible/roles/head/templates/slurm.conf.j2"

fail=0
check(){ if grep -qE -- "$2" "$TPL"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $TPL"; fail=1; fi; }

[ -f "$TPL" ] || { echo "FAIL: $TPL missing"; exit 1; }

check "compute is declared and is the default"  '^PartitionName=compute .*Default=YES'
check "mpi is declared exclusive"               '^PartitionName=mpi .*OverSubscribe=EXCLUSIVE'
check "bigmem is declared on kvm-node-9"        '^PartitionName=bigmem Nodes=kvm-node-9'
check "high exists for hive name-compatibility" '^PartitionName=high '
check "low exists for hive name-compatibility"  '^PartitionName=low '
check "low mirrors hive's 7-day walltime"       '^PartitionName=low .*MaxTime=7-00:00:00'

# Exactly one default, and it is compute.
defaults=$(grep -cE '^PartitionName=.*Default=YES' "$TPL")
if [ "$defaults" -eq 1 ]; then
  echo "  ok: exactly one partition is marked Default=YES"
else
  echo "  FAIL: $defaults partitions are marked Default=YES; slurm takes the last one parsed"
  fail=1
fi
if grep -qE '^PartitionName=(high|low) .*Default=YES' "$TPL"; then
  echo "  FAIL: high/low must not be the default — they exist for their names, not their capacity"
  fail=1
else
  echo "  ok: neither high nor low claims the default"
fi

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
