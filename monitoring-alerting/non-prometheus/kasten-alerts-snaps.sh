#!/usr/bin/env bash
###############################################################################
# Second example for monitoring tools that do not speak Prometheus: a report
# on the Kasten snapshots and restore points, plus the kasten-failed-action
# alert of ../kasten-rules.yaml. See readme.md.
#
# Every run prints one JSON line per value ("type": "metric") and one JSON line
# per firing alert ("status": "firing", same format as kasten-alerts.sh):
#
#   kasten_live_artifacts                 live artifacts (dashboard, Activity)
#   kasten_retired_artifacts              retired artifacts (dashboard, Activity)
#   kasten_oldest_storage_snapshot        age in seconds of the oldest Kasten VolumeSnapshot
#   kasten_newest_storage_snapshot        age in seconds of the newest Kasten VolumeSnapshot
#   kasten_snapshot_count                 snapshots in the Kasten catalog (dashboard, Data Usage)
#   kasten_snapshot_size_bytes            size of these snapshots (dashboard, Data Usage)
#   kasten_volumesnapshot_count           Kasten VolumeSnapshots present on the cluster
#   kasten_volumesnapshot_size_bytes      sum of their restoreSize
#   kasten-failed-action (alert)
#
# Sources, from the cheapest to the most expensive:
#   - the Kasten Prometheus: snapshot count and size, failed actions
#   - dashboardbff (internal Kasten API, the one of the dashboard): artifacts.
#     Not in Prometheus. Undocumented, can change between Kasten versions.
#   - the Kubernetes API: one list of VolumeSnapshots, for the oldest/newest.
#
# Environment: same as kasten-alerts.sh, plus
#   DASHBOARDBFF_URL  default http://dashboardbff-svc.kasten-io.svc:8000/v0
###############################################################################
set -uo pipefail

PROMETHEUS_URL="${PROMETHEUS_URL:-http://prometheus-server.kasten-io.svc/k10/prometheus}"
DASHBOARDBFF_URL="${DASHBOARDBFF_URL:-http://dashboardbff-svc.kasten-io.svc:8000/v0}"
KASTEN_NAMESPACE="${KASTEN_NAMESPACE:-kasten-io}"
OUTPUT_FORMAT="${OUTPUT_FORMAT:-json}"
CLUSTER_NAME="${CLUSTER_NAME:-}"
KUBECTL="$(command -v oc || command -v kubectl)"
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ERRORS=0

log() { echo "$NOW [kasten-alerts-snaps] $*" >&2; }

###############################################################################
# send: called once per metric or alert, with one JSON document on stdin.
# Replace it to push to your tool (see "Build your translator" in readme.md).
###############################################################################
send() {
  if [ "$OUTPUT_FORMAT" = "text" ]; then
    jq -r 'if .type == "metric"
           then "\(.evaluatedAt) [METRIC] \(.name) = \(.value) \(.unit)\(if (.labels | length) > 0 then " (" + (.labels | to_entries | map("\(.key)=\(.value)") | join(", ")) + ")" else "" end)"
           else "\(.evaluatedAt) [\(.labels.severity | ascii_upcase)] \(.labels.alertname): \(.annotations.summary) - \(.annotations.description)" end'
  else
    jq -c .
  fi
}

# Cluster name: same logic as kasten-alerts.sh.
if [ -z "$CLUSTER_NAME" ]; then
  CLUSTER_NAME="$("$KUBECTL" get infrastructure cluster -o jsonpath='{.status.apiServerURL}' 2>/dev/null \
    | sed -E 's#^https?://api\.##; s#[.:].*$##')"
  [ -z "$CLUSTER_NAME" ] && { log "WARNING: CLUSTER_NAME not set and not detected, using 'unknown'"; CLUSTER_NAME=unknown; }
fi

# metric NAME VALUE UNIT SOURCE [LABELS_JSON]
metric() {
  local labels="${5:-}"
  [ -z "$labels" ] && labels='{}'
  jq -nc --arg name "$1" --arg value "$2" --arg unit "$3" --arg source "$4" --argjson labels "$labels" \
         --arg cluster "$CLUSTER_NAME" --arg now "$NOW" '
    {type: "metric", name: $name, value: ($value | tonumber? // $value), unit: $unit,
     cluster: $cluster, source: $source, labels: $labels, evaluatedAt: $now}' | send
}

# prom_value PROMQL -> value of the first series, "0" if the result is empty
prom_value() {
  local out
  if ! out="$(curl -sS --fail --max-time 30 -G "$PROMETHEUS_URL/api/v1/query" --data-urlencode "query=$1" 2>&1)"; then
    log "ERROR: query failed on $PROMETHEUS_URL: $out"
    return 1
  fi
  printf '%s' "$out" | jq -r '.data.result[0].value[1] // "0"'
}

###############################################################################
# 1. Live and retired artifacts: what the dashboard shows under Activity.
# The catalog does not export them to Prometheus, so we ask dashboardbff like
# the dashboard does. The pod needs the label access-k10-services=allowed: the
# Kasten NetworkPolicy access-k10-services then lets it reach port 8000.
# "live artifacts" counts every artifact of the catalog (one per Kubernetes
# resource, volume, snapshot... of each restore point), not the restore points.
###############################################################################
if summary="$(curl -sS --fail --max-time 30 "$DASHBOARDBFF_URL/snapshots/summary" 2>&1)"; then
  metric kasten_live_artifacts    "$(printf '%s' "$summary" | jq -r '.count')"        artifacts dashboardbff
  metric kasten_retired_artifacts "$(printf '%s' "$summary" | jq -r '.retiredCount')" artifacts dashboardbff
else
  ERRORS=$((ERRORS + 1))
  log "ERROR: cannot read $DASHBOARDBFF_URL/snapshots/summary: $summary"
fi

###############################################################################
# 3a. Snapshots in the Kasten catalog: the "Snapshots (188) 2 TiB" of the
# dashboard (Data Usage). The size is the one Kasten records for each snapshot:
# the restoreSize of the VolumeSnapshotContent, usually the size of the PVC.
# The space really allocated by the storage depends on the CSI driver, and most
# drivers report the full volume size there.
###############################################################################
if v="$(prom_value 'sum(catalog_storage_artifact_count{category="snapshot",retirement="live"})')"; then
  metric kasten_snapshot_count "$v" snapshots prometheus
else ERRORS=$((ERRORS + 1)); fi
if v="$(prom_value 'sum(snapshot_storage_size_bytes{category="snapshot",type="physical"})')"; then
  metric kasten_snapshot_size_bytes "$v" bytes prometheus
else ERRORS=$((ERRORS + 1)); fi

###############################################################################
# 2. and 3b. The storage snapshots themselves: the VolumeSnapshots that Kasten
# created (label kasten_io_jobid), in all namespaces. One API call.
# Their count can differ from the catalog: a VolumeSnapshot deleted outside of
# Kasten, a snapshot still being retired, a snapshot that is not a CSI
# VolumeSnapshot... A gap that keeps growing is worth a look.
###############################################################################
if snaps="$("$KUBECTL" get volumesnapshots -A -l kasten_io_jobid -o json 2>&1)"; then
  # jq: Kubernetes quantity ("10Gi", "500M", "1073741824") to bytes
  JQ_BYTES='def bytes: if . == null then 0 else
      capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$")
      | (.n | tonumber) * ({"": 1, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "P": 1e15,
                            "Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511627776,
                            "Pi": 1125899906842624}[.u] // 1)
      | floor end;'

  metric kasten_volumesnapshot_count "$(printf '%s' "$snaps" | jq '.items | length')" snapshots kubernetes
  metric kasten_volumesnapshot_size_bytes \
    "$(printf '%s' "$snaps" | jq "$JQ_BYTES [.items[].status.restoreSize | bytes] | add // 0")" bytes kubernetes

  for which in oldest newest; do
    [ "$which" = oldest ] && pick=min_by || pick=max_by
    snap="$(printf '%s' "$snaps" | jq -c --arg now "$NOW" "$JQ_BYTES
      .items | if length == 0 then empty else $pick(.metadata.creationTimestamp) end
      | {age: ((\$now | fromdateiso8601) - (.metadata.creationTimestamp | fromdateiso8601)),
         labels: {namespace: .metadata.namespace, volumesnapshot: .metadata.name,
                  pvc: (.metadata.labels.kasten_io_pvc // \"\"),
                  creationTimestamp: .metadata.creationTimestamp,
                  restoreSize: (.status.restoreSize // \"\"),
                  readyToUse: (.status.readyToUse // false)}}")"
    [ -n "$snap" ] && metric "kasten_${which}_storage_snapshot" \
      "$(printf '%s' "$snap" | jq -r .age)" seconds kubernetes "$(printf '%s' "$snap" | jq -c .labels)"
  done
else
  ERRORS=$((ERRORS + 1))
  log "ERROR: cannot list the Kasten VolumeSnapshots: $snaps"
fi

###############################################################################
# 4. kasten-failed-action, copied from kasten-alerts.sh (../kasten-rules.yaml)
###############################################################################
if failed="$(curl -sS --fail --max-time 30 -G "$PROMETHEUS_URL/api/v1/query" \
               --data-urlencode 'query=increase(action_ended_total{state="failed"}[1h]) > 0' 2>&1)"; then
  printf '%s' "$failed" | jq -c --arg cluster "$CLUSTER_NAME" --arg ns "$KASTEN_NAMESPACE" --arg now "$NOW" '
    def L(k): (.labels[k] // "");
    .data.result[]
    | {labels: ({cluster: $cluster} + (.metric | del(.__name__))), value: .value[1]}
    | (" on cluster " + .labels.cluster) as $c
    | {
        status: "firing",
        labels: (.labels + {alertname: "kasten-failed-action", severity: "critical", namespace: $ns}),
        annotations: {
          summary: "Action on error\($c)",
          description: "The action of type \(L("action"))\(if L("subtype") != "" then " and subtype \(L("subtype"))" else "" end) executed on policy \(L("policy")) for the namespace \(L("app_namespace"))\($c) is failing.",
          runbook_url: "https://docs.kasten.io/latest/operating/support.html"
        },
        value: .value,
        evaluatedAt: $now
      }
    | .fingerprint = (.labels | to_entries | sort_by(.key) | map("\(.key)=\(.value)") | join(","))
  ' | while IFS= read -r alert; do
    fp="$(printf '%s' "$alert" | jq -r .fingerprint | sha256sum | cut -c1-16)"
    printf '%s' "$alert" | jq -c --arg fp "$fp" '.fingerprint = $fp' | send
  done
else
  ERRORS=$((ERRORS + 1))
  log "ERROR: query failed on $PROMETHEUS_URL: $failed"
fi

log "report done on cluster $CLUSTER_NAME, $ERRORS error(s)"
[ "$ERRORS" -eq 0 ]
