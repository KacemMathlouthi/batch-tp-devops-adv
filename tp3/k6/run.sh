#!/usr/bin/env bash
# Run a k6 script inside the cluster (order-api is a ClusterIP Service) and print its summary.
# usage: k6/run.sh constant.js|ramp.js [regime]
#   with a regime name, the k6 start and end times are saved in results/<regime>.start|.end
set -euo pipefail
script=$1
regime=${2:-}
cd "$(dirname "$0")"
kubectl -n perf-lab delete job k6 --ignore-not-found --wait=true >/dev/null
kubectl -n perf-lab create configmap k6-scripts --from-file=constant.js --from-file=ramp.js \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n perf-lab apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: k6
  namespace: perf-lab
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: k6
          image: grafana/k6:1.8.3
          args: ["run", "--quiet", "/scripts/${script}"]
          volumeMounts: [{name: scripts, mountPath: /scripts}]
      volumes:
        - name: scripts
          configMap: {name: k6-scripts}
YAML
kubectl -n perf-lab wait --for=condition=Ready pod -l job-name=k6 --timeout=300s >/dev/null
kubectl -n perf-lab logs -f job/k6
if [[ -n $regime ]]; then
  kubectl -n perf-lab wait --for=condition=complete job/k6 --timeout=60s >/dev/null
  state=$(kubectl -n perf-lab get pod -l job-name=k6 -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.startedAt} {.items[0].status.containerStatuses[0].state.terminated.finishedAt}')
  date -d "${state% *}" +%s > ../results/$regime.start
  date -d "${state#* }" +%s > ../results/$regime.end
fi
