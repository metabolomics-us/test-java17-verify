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
check "docker feature on every g7 node"         '^NodeName=kvm-node-\[1,3-8\] .*Feature=g7,docker( |$)'
check "docker feature on the prepared bigmem node" '^NodeName=kvm-node-9 .*Feature=bigmem,docker( |$)'
if grep -qE '^NodeName=kvm-node-[^ ]* .*Feature=g7( |$)' "$TPL"; then
  echo "  FAIL: a g7 node line has no docker feature"; fail=1
else echo "  ok: no g7 node is left without docker"; fi
# Lowest weight is filled first: the small nodes must weigh less than the big
# node, so kvm-node-9 (the only node for jobs over ~55 GB) is filled last.
weight(){ grep -E "^NodeName=$1 " "$TPL" | grep -oE 'Weight=[0-9]+' | cut -d= -f2; }
small_w=$(weight 'kvm-node-\[1,3-8\]'); big_w=$(weight 'kvm-node-9')
if [ -n "$small_w" ] && [ -n "$big_w" ] && [ "$small_w" -lt "$big_w" ]; then
  echo "  ok: small nodes (Weight=$small_w) fill before kvm-node-9 (Weight=$big_w)"
else
  echo "  FAIL: small nodes need a lower Weight than kvm-node-9 (got ${small_w:-unset} vs ${big_w:-unset})"; fail=1
fi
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

# CI runs in `low` and waits behind everyone: low must have a strictly lower
# PriorityTier than every other partition, and preemption must stay off (Slurm
# would otherwise let higher tiers kill running jobs when PreemptType is
# preempt/partition_prio).
tier(){ grep -E "^PartitionName=$1 " "$TPL" | grep -oE 'PriorityTier=[0-9]+' | head -1 | cut -d= -f2; }
low_tier=$(tier low)
if [ -z "$low_tier" ]; then
  echo "  FAIL: low has no PriorityTier"; fail=1
else
  for p in compute mpi bigmem high; do
    t=$(tier "$p")
    if [ -n "$t" ] && [ "$low_tier" -lt "$t" ]; then
      echo "  ok: low (tier $low_tier) is strictly below $p (tier $t)"
    else
      echo "  FAIL: low (tier $low_tier) must be strictly below $p (tier ${t:-unset})"; fail=1
    fi
  done
fi
if grep -qE '^[[:space:]]*PreemptType[[:space:]]*=[[:space:]]*preempt/partition_prio' "$TPL"; then
  echo "  FAIL: PreemptType=preempt/partition_prio would let tiers preempt running jobs"; fail=1
else
  echo "  ok: PreemptType is not preempt/partition_prio"
fi
if grep -qE '^[[:space:]]*PreemptMode[[:space:]]*=[[:space:]]*[A-Za-z]' "$TPL" \
   && ! grep -qE '^[[:space:]]*PreemptMode[[:space:]]*=[[:space:]]*OFF' "$TPL"; then
  echo "  FAIL: PreemptMode must stay OFF/unset"; fail=1
else
  echo "  ok: PreemptMode is OFF or unset"
fi

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
