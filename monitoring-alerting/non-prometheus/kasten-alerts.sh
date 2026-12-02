#!/usr/bin/env bash
###############################################################################
# Evaluate the Kasten alerting rules without Prometheus Alertmanager.
#
# Translation of ../kasten-rules.yaml and ../kasten-kube-state-rules.yaml for
# monitoring tools that do not speak Prometheus (Splunk, Zabbix, BMC Helix...).
#
# Every rule is evaluated against the Prometheus embedded in Kasten, with the
# same PromQL expression as in the PrometheusRule. Each firing alert is printed
# as one JSON line with the same labels and annotations (summary, description,
# runbook_url) that Prometheus would produce. Only kasten-deployment-down needs
# the Kubernetes API, because the embedded Prometheus has no kube-state-metrics.
#
# Replace send_alert() to push the alerts to your own tool.
#
# Environment:
#   CLUSTER_NAME      name of the cluster, added as label "cluster" and as
#                     "on cluster <name>" in summary/description. If empty, it
#                     is read from the OpenShift Infrastructure resource.
#   PROMETHEUS_URL    default http://prometheus-server.kasten-io.svc/k10/prometheus
#   KASTEN_NAMESPACE  default kasten-io
#   OUTPUT_FORMAT     json (default) or text
###############################################################################
set -uo pipefail

PROMETHEUS_URL="${PROMETHEUS_URL:-http://prometheus-server.kasten-io.svc/k10/prometheus}"
KASTEN_NAMESPACE="${KASTEN_NAMESPACE:-kasten-io}"
OUTPUT_FORMAT="${OUTPUT_FORMAT:-json}"
CLUSTER_NAME="${CLUSTER_NAME:-}"
KUBECTL="$(command -v oc || command -v kubectl)"
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ERRORS=0

log() { echo "$NOW [kasten-alerts] $*" >&2; }

###############################################################################
# send_alert: called once per firing alert with one JSON document on stdin:
#   {
#     "status": "firing",
#     "labels": {"alertname": "...", "severity": "...", "namespace": "kasten-io",
#                "cluster": "...", <labels of the series>},
#     "annotations": {"summary": "...", "description": "...", "runbook_url": "..."},
#     "value": "...", "evaluatedAt": "...", "fingerprint": "..."
#   }
# This is the place to build your translator: curl to the Splunk HEC or the BMC
# Helix event API, zabbix_sender, ... By default the alert is printed on stdout,
# where a log collector (OpenShift Logging, Splunk Connect...) can pick it up.
###############################################################################
send_alert() {
  if [ "$OUTPUT_FORMAT" = "text" ]; then
    jq -r '"\(.evaluatedAt) [\(.labels.severity | ascii_upcase)] \(.labels.alertname): \(.annotations.summary) - \(.annotations.description)"'
  else
    jq -c .
  fi
}

###############################################################################
# Cluster name. Prometheus rules print "on cluster <name>" only when the series
# has a "cluster" label; the embedded Prometheus has none, so we always add it.
###############################################################################
if [ -z "$CLUSTER_NAME" ]; then
  # https://api.<cluster>.<base domain>:6443 -> <cluster>
  CLUSTER_NAME="$("$KUBECTL" get infrastructure cluster -o jsonpath='{.status.apiServerURL}' 2>/dev/null \
    | sed -E 's#^https?://api\.##; s#[.:].*$##')"
  [ -z "$CLUSTER_NAME" ] && { log "WARNING: CLUSTER_NAME not set and not detected, using 'unknown'"; CLUSTER_NAME=unknown; }
fi

# jq helpers shared by all the templates:
#   L("x")  label x of the series, "" when missing (as Go templates do)
#   $c      " on cluster <name>"   (the {{ with $labels.cluster }} block)
#   $v      value of the series, formatted like the humanize function
JQ_HELPERS='
  def L(k): (.labels[k] // "");
  def humanize: tonumber | if . == floor then tostring else (. * 100 | round / 100 | tostring) end;
'

# build_alerts NAME SEVERITY RUNBOOK SUMMARY DESCRIPTION
# Reads a JSON array of {labels, value} on stdin and sends one alert per item.
# SUMMARY and DESCRIPTION are jq string expressions using L(), $c and $v.
build_alerts() {
  local name="$1" severity="$2" runbook="$3" summary="$4" description="$5"
  jq -c --arg name "$name" --arg severity "$severity" --arg runbook "$runbook" \
        --arg cluster "$CLUSTER_NAME" --arg ns "$KASTEN_NAMESPACE" --arg now "$NOW" "
    $JQ_HELPERS
    .[]
    # the series label wins over CLUSTER_NAME, as with a ServiceMonitor relabeling
    | .labels = ({cluster: \$cluster} + .labels)
    | (.labels.cluster) as \$cl
    | (\" on cluster \" + \$cl) as \$c
    | (.value | humanize) as \$v
    | {
        status: \"firing\",
        labels: (.labels + {alertname: \$name, severity: \$severity, namespace: \$ns}),
        annotations: {summary: ($summary), description: ($description), runbook_url: \$runbook},
        value: .value,
        evaluatedAt: \$now
      }
    # stable id of the alert across runs, to deduplicate / auto-close in your tool
    | .fingerprint = (.labels | to_entries | sort_by(.key) | map(\"\(.key)=\(.value)\") | join(\",\"))
  " | while IFS= read -r alert; do
    fp="$(printf '%s' "$alert" | jq -r .fingerprint | sha256sum | cut -c1-16)"
    printf '%s' "$alert" | jq -c --arg fp "$fp" '.fingerprint = $fp' | send_alert
  done
}

# prom_query PROMQL -> JSON array of {labels, value}, without __name__ (as Prometheus does for alerts)
prom_query() {
  local out
  if ! out="$(curl -sS --fail --max-time 30 -G "$PROMETHEUS_URL/api/v1/query" --data-urlencode "query=$1" 2>&1)"; then
    log "ERROR: query failed on $PROMETHEUS_URL: $out"
    return 1
  fi
  printf '%s' "$out" | jq -c '[.data.result[] | {labels: (.metric | del(.__name__)), value: .value[1]}]'
}

# rule NAME SEVERITY RUNBOOK PROMQL SUMMARY DESCRIPTION
rule() {
  local result
  if ! result="$(prom_query "$4")"; then
    ERRORS=$((ERRORS + 1))
    jq -nc --arg rule "$1" '[{labels: {rule: $rule}, value: "0"}]' | build_alerts kasten-alert-evaluation-failed critical \
      'https://docs.kasten.io/latest/operating/support.html' \
      '"Kasten alerts cannot be evaluated\($c)"' \
      "\"The rule $1 cannot be evaluated: the Kasten Prometheus ($PROMETHEUS_URL) does not answer\\(\$c).\""
    return
  fi
  printf '%s' "$result" | build_alerts "$1" "$2" "$3" "$5" "$6"
}

RUNBOOK_SUPPORT='https://docs.kasten.io/latest/operating/support.html'

###############################################################################
# ../kasten-rules.yaml
###############################################################################
rule kasten-catalog-over-50-percent warning \
  'https://docs.kasten.io/latest/references/best-practices.html#monitoring-and-alerting' \
  '100 - catalog_persistent_volume_free_space_percent > 50' \
  '"The size of the catalog is over 50 %\($c)."' \
  '"The size of the catalog is over 50 %: \($v) %\($c)."'

rule kasten-failed-action critical "$RUNBOOK_SUPPORT" \
  'increase(action_ended_total{state="failed"}[1h]) > 0' \
  '"Action on error\($c)"' \
  '"The action of type \(L("action"))\(if L("subtype") != "" then " and subtype \(L("subtype"))" else "" end) executed on policy \(L("policy")) for the namespace \(L("app_namespace"))\($c) is failing."'

rule kasten-skipped-action warning "$RUNBOOK_SUPPORT" \
  'increase(action_skipped_total[1h]) > 0' \
  '"Action skipped\($c)"' \
  '"The action of type \(L("action"))\(if L("subtype") != "" then " and subtype \(L("subtype"))" else "" end) executed on policy \(L("policy")) for the namespace \(L("app_namespace"))\($c) is skipped."'

rule kasten-license-non-compliant warning \
  'https://docs.kasten.io/latest/multicluster/concepts/license.html' \
  'metering_license_compliance_status == 0' \
  '"License non compliant\($c)"' \
  '"Your license is non compliant\($c), please check on the dashboard Settings > Licensing."'

rule kasten-dr-policy-not-in-place critical "$RUNBOOK_SUPPORT" \
  'sum by (policy, cluster) (increase(action_ended_total{policy="k10-disaster-recovery-policy",state="succeeded"}[25h])) < 1
   or
   absent_over_time(action_ended_total{policy="k10-disaster-recovery-policy",state="succeeded"}[25h])' \
  '"No successful Kasten DR backup in the last 25 hours\($c)"' \
  '"No successful Kasten DR backup\($c) in the last 25 hours: the DR policy is missing, deleted, invalid or failing."'

rule kasten-policies-without-export-location critical "$RUNBOOK_SUPPORT" \
  'policies_count{action="backup",chained="",status="Success"} > 0' \
  '"Policies without export location\($c)"' \
  '"One of the policies does not have export enabled\($c)."'

rule kasten-event-group critical "$RUNBOOK_SUPPORT" \
  'events_service_event_groups > 0' \
  '"A kasten critical event is detected\($c)"' \
  '"The kasten event \(L("action")) has been emitted\($c)."'

rule kasten-service-down critical "$RUNBOOK_SUPPORT" \
  'up{application="k10"} == 0' \
  '"Kasten service \(L("service")) is down\($c)"' \
  '"The kasten service \(L("service")) (pod \(L("pod"))) is down\($c)."'

rule kasten-full-maintenance-failed critical "$RUNBOOK_SUPPORT" \
  'increase(repository_data_procedure_total{status!="success",operation="maintenance_full"}[1h]) > 0
   or
   (repository_data_procedure_total{status!="success",operation="maintenance_full"}
    unless
    repository_data_procedure_total{status!="success",operation="maintenance_full"} offset 1h)' \
  '"Full repository maintenance failed\($c)"' \
  '"Full repository maintenance failed for repository \(L("repo_name"))\($c). Check details with: kubectl get --raw /apis/repositories.kio.kasten.io/v1alpha1/namespaces/kasten-io/storagerepositories/\(L("repo_name"))/details"'

###############################################################################
# ../kasten-kube-state-rules.yaml
# kube_deployment_status_replicas_available{namespace="kasten-io",
#   deployment=~".*-svc|gateway|prometheus-server"} == 0   for: 5m
# The embedded Prometheus has no kube-state-metrics: read the deployments with
# one API call. This rule also catches a down Kasten Prometheus, which makes all
# the other rules fail with kasten-alert-evaluation-failed.
# "for: 5m" needs a state that a CronJob does not keep: we use the time of the
# last change of the deployment status (lastUpdateTime of its conditions).
###############################################################################
if deployments="$("$KUBECTL" get deployments -n "$KASTEN_NAMESPACE" -o json 2>&1)"; then
  printf '%s' "$deployments" | jq -c --arg now "$NOW" '
    [ .items[]
      | select(.metadata.name | test("^(.*-svc|gateway|prometheus-server)$"))
      | select((.status.availableReplicas // 0) == 0)
      | select(([.status.conditions[]?.lastUpdateTime] | max // "1970-01-01T00:00:00Z" | fromdateiso8601)
               <= (($now | fromdateiso8601) - 300))
      | {labels: {deployment: .metadata.name}, value: "0"} ]' \
  | build_alerts kasten-deployment-down critical "$RUNBOOK_SUPPORT" \
      '"A Kasten deployment has no available replica\($c)"' \
      '"The Kasten deployment \(L("deployment")) has had no available replica for 5 minutes\($c)."'
else
  ERRORS=$((ERRORS + 1))
  log "ERROR: cannot list the deployments in $KASTEN_NAMESPACE: $deployments"
fi

log "evaluation done on cluster $CLUSTER_NAME, $ERRORS error(s)"
[ "$ERRORS" -eq 0 ]
