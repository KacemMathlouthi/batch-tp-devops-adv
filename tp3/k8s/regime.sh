#!/usr/bin/env bash
# Put pricing-engine in one of the four test regimes.
# usage: k8s/regime.sh nominal|errors|tail|saturation
set -euo pipefail
ns=(-n perf-lab)
case $1 in
  nominal)            env=(BASE_LATENCY_MS=15 SLOW_RATIO=0    SLOW_LATENCY_MS=0   ERROR_RATE=0    CPU_WORK=0) ;;
  saturation)         env=(BASE_LATENCY_MS=15 SLOW_RATIO=0    SLOW_LATENCY_MS=0   ERROR_RATE=0    CPU_WORK=3000) ;;  # + ~0.4 ms of CPU per request
  errors)             env=(BASE_LATENCY_MS=15 SLOW_RATIO=0    SLOW_LATENCY_MS=0   ERROR_RATE=0.10 CPU_WORK=0) ;;  # 10 % HTTP 500
  tail)               env=(BASE_LATENCY_MS=15 SLOW_RATIO=0.05 SLOW_LATENCY_MS=600 ERROR_RATE=0    CPU_WORK=0) ;;  # 5 % at 600 ms
  *) echo "unknown regime $1" >&2; exit 1 ;;
esac
if [[ $1 == saturation ]]; then
  kubectl "${ns[@]}" set resources deploy/pricing-engine --limits=cpu=100m
else
  kubectl "${ns[@]}" patch deploy/pricing-engine --type=json \
    -p='[{"op":"remove","path":"/spec/template/spec/containers/0/resources/limits"}]' 2>/dev/null || true
fi
kubectl "${ns[@]}" set env deploy/pricing-engine "${env[@]}"
kubectl "${ns[@]}" rollout status deploy/pricing-engine
