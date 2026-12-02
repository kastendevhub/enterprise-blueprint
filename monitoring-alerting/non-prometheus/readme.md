# Kasten alerting without Prometheus (Splunk, Zabbix, BMC Helix...)

## The situation

The alerting of this blueprint is written as Prometheus rules
([kasten-rules.yaml](../kasten-rules.yaml) and
[kasten-kube-state-rules.yaml](../kasten-kube-state-rules.yaml)) and relies on
Alertmanager to deliver the alerts. This works when the customer has a Prometheus
stack: OpenShift monitoring, the community stack, or a central Prometheus fed by
remote write.

Many operations teams run something else: Splunk, Zabbix, BMC Helix, Dynatrace,
Nagios... They have no remote write endpoint, or one that works very differently,
and PromQL and Alertmanager are not what they use every day. The rules alone do not
help them much. They need a translation: for each alert, what to check, and
what the alert looks like (name, severity, summary, description), so they can
build the same alerts in their own tool.

This folder gives them that translation as a CronJob that runs a bash script.
Every 5 minutes, it evaluates all the Kasten rules and prints each firing alert
as one JSON line, with the same name, labels, summary, description and runbook
as Prometheus would produce. The customer then plugs their tool on this output.

## First, check whether you really need it

Before you deploy the CronJob, check whether the monitoring tool can read Prometheus
data directly. It is less code to maintain:

- Many tools can scrape a Prometheus endpoint or receive an Alertmanager webhook.
  The Splunk OpenTelemetry Collector has a Prometheus receiver, Zabbix has
  Prometheus item preprocessing, and most event managers accept a webhook. If yours
  can, use the [standard rules](../readme.md) and point Alertmanager to it.
- On OpenShift, the [user workload monitoring](../openshift.md) evaluates the rules
  for you. Only the last step, delivering the alerts, has to reach your tool.

Use this CronJob when none of this is possible, or as a readable reference for
writing the same checks in your tool.

## Use the Kasten Prometheus, not the Kubernetes API

Kasten ships its own Prometheus (`prometheus-server` in `kasten-io`), which already
scrapes all the Kasten metrics and keeps them for 30 days. The script sends the
same PromQL expressions as the rules to it.

Use this Prometheus as much as you can, and do not rebuild the checks with calls to
the Kubernetes API (`oc get backupactions`, `oc get policies`...):

- **Less load on the Kubernetes API.** A Prometheus query does not touch the API
  server. Listing Kasten actions, restore points or policies every few minutes on
  every cluster does, and these lists can be large.
- **History and rates.** "Failed in the last hour", "no successful DR backup in 25
  hours" and "new failure since one hour ago" need a time series. Prometheus has it,
  the API only has the current state.
- **Same logic as the rules.** The expressions are copied from the PrometheusRules,
  so the result is the same whether a customer uses Prometheus or this script.

Only one rule needs the API: `kasten-deployment-down` reads the deployments in
`kasten-io`, because the Kasten Prometheus has no kube-state-metrics. This is one
`list` per run, in a single namespace.

The script still runs in an OpenShift image that contains `oc` (and `kubectl`,
`curl`, `jq`). If you need an extra check that only the API can answer, `oc` is
there and the ServiceAccount only needs a Role for it. Keep these calls few and
scoped to a namespace.

## What the script checks

| Alert | Severity | Source | Check |
|---|---|---|---|
| `kasten-catalog-over-50-percent` | warning | Kasten Prometheus | `100 - catalog_persistent_volume_free_space_percent > 50` |
| `kasten-failed-action` | critical | Kasten Prometheus | `increase(action_ended_total{state="failed"}[1h]) > 0` |
| `kasten-skipped-action` | warning | Kasten Prometheus | `increase(action_skipped_total[1h]) > 0` |
| `kasten-license-non-compliant` | warning | Kasten Prometheus | `metering_license_compliance_status == 0` |
| `kasten-dr-policy-not-in-place` | critical | Kasten Prometheus | no successful `k10-disaster-recovery-policy` action in 25h |
| `kasten-policies-without-export-location` | critical | Kasten Prometheus | `policies_count{action="backup",chained="",status="Success"} > 0` |
| `kasten-event-group` | critical | Kasten Prometheus | `events_service_event_groups > 0` |
| `kasten-service-down` | critical | Kasten Prometheus | `up{application="k10"} == 0` |
| `kasten-full-maintenance-failed` | critical | Kasten Prometheus | new or increasing `repository_data_procedure_total{status!="success",operation="maintenance_full"}` |
| `kasten-deployment-down` | critical | Kubernetes API (`oc`) | a `*-svc`, `gateway` or `prometheus-server` deployment with no available replica for 5 minutes |
| `kasten-alert-evaluation-failed` | critical | script | a query to the Kasten Prometheus failed (one alert per rule) |

`kasten-alert-evaluation-failed` exists only in the script. With Prometheus, a broken
rule shows up in the Prometheus UI. Here, a silent script would look like "no
alert". If `prometheus-server` itself is down, you also get `kasten-deployment-down`
for it, which tells you why.

The full expressions are in [kasten-alerts.sh](./kasten-alerts.sh), one `rule`
call per alert, in the same order as in the PrometheusRules.

## Output

One JSON line per firing alert, on the container stdout. The structure is the
structure of an alert in an Alertmanager webhook:

```json
{
  "status": "firing",
  "labels": {
    "cluster": "kasten-se-lab",
    "alertname": "kasten-event-group",
    "severity": "critical",
    "namespace": "kasten-io",
    "action": "invalidPolicy",
    "application": "k10",
    "instance": "state-svc.kasten-io.svc:8001",
    "job": "httpServiceDiscovery",
    "service": "events"
  },
  "annotations": {
    "summary": "A kasten critical event is detected on cluster kasten-se-lab",
    "description": "The kasten event invalidPolicy has been emitted on cluster kasten-se-lab.",
    "runbook_url": "https://docs.kasten.io/latest/operating/support.html"
  },
  "value": "5",
  "evaluatedAt": "2026-12-02T08:34:44Z",
  "fingerprint": "f654826e2a58a008"
}
```

- `labels`: the labels of the series (same as in Prometheus), plus `alertname`,
  `severity`, `namespace` and `cluster`. Route on `severity`, or on `app_namespace`
  to send the failed actions of one application to its own team.
- `annotations`: the exact texts of the rules, with the `{{ $labels.x }}` and
  `{{ $value }}` values filled in.
- `fingerprint`: a hash of the labels. It stays the same while the same
  problem keeps firing, so use it to deduplicate.

Set `OUTPUT_FORMAT=text` for one human-readable line per alert instead:

```
2026-12-02T08:34:44Z [CRITICAL] kasten-event-group: A kasten critical event is detected on cluster kasten-se-lab - The kasten event invalidPolicy has been emitted on cluster kasten-se-lab.
```

Logs of the script itself (errors, end of run) go to stderr, prefixed with
`[kasten-alerts]`, so stdout only contains alerts.

### The cluster name

The rules print `on cluster <name>` only when the series has a `cluster` label.
The Kasten Prometheus has none, so the script always adds one:

1. the `cluster` label of the series, if it exists,
2. otherwise the `CLUSTER_NAME` variable of the CronJob,
3. otherwise the cluster name detected from the OpenShift API URL
   (`https://api.<cluster>.<domain>:6443`). This needs the small ClusterRole
   `kasten-alerts-cluster-name` (read-only on the `Infrastructure` named `cluster`).

Set `CLUSTER_NAME` explicitly. It avoids the extra API call, works on clusters
that are not OpenShift, and gives the name your operators know (`prod-paris-01`)
rather than a technical one. The cluster name is in the `cluster` label, in the
`summary` and in the `description` of every alert, `kasten-deployment-down`
included (its PrometheusRule does not print it, the script does).

### Firing only, no "resolved"

Alertmanager keeps a state and sends a "resolved" notification. A CronJob does not
keep a state: each run prints the alerts that are firing now, and nothing for the
ones that stopped. Configure your tool accordingly:

- deduplicate on `fingerprint`: the same alert comes back every 5 minutes while
  it is true. `kasten-failed-action` stays firing for 1 hour after a failure,
  because the rule looks at `increase(...[1h])`.
- close an alert when its `fingerprint` has not been received for some time
  (for example 15 minutes, 3 runs).

## Install

The script is mounted from a ConfigMap, so you can read and change it without
building an image.

```
oc create configmap kasten-alerts-script -n kasten-io \
  --from-file=kasten-alerts.sh --dry-run=client -o yaml | oc apply -f -
oc apply -f kasten-alerts-cronjob.yaml
```

Edit `CLUSTER_NAME` in [kasten-alerts-cronjob.yaml](./kasten-alerts-cronjob.yaml)
before you apply it. To update the script later, run the first command again. The
next run uses it.

Run it once without waiting for the schedule:

```
oc create job -n kasten-io --from=cronjob/kasten-alerts kasten-alerts-manual
oc logs -n kasten-io job/kasten-alerts-manual
oc delete job -n kasten-io kasten-alerts-manual
```

What it needs:

- **Network**: the Kasten NetworkPolicy `prometheus-server` already allows any
  pod to reach Prometheus on port 9090, so no extra NetworkPolicy is needed. The
  egress to your tool (Splunk HEC, Zabbix, Helix...) must be allowed if you
  restrict egress.
- **RBAC**: `list deployments` in `kasten-io`, and optionally `get` on the
  `Infrastructure` `cluster`. Nothing else.
- **Image**: the OpenShift `tools` image, present on every OpenShift cluster in
  the `openshift` namespace. It contains `bash`, `oc`, `kubectl`, `curl` and `jq`.
  If the internal image registry is disabled, use the image the image stream
  points to:
  ```
  oc get istag -n openshift tools:latest -o jsonpath='{.image.dockerImageReference}'
  ```
  This `quay.io/openshift-release-dev/...@sha256:...` image is pulled with the
  cluster pull secret. On a cluster that is not OpenShift, use any image with
  `bash`, `curl`, `jq` and `kubectl` (the script uses `oc` if present, else
  `kubectl`), remove the ClusterRole and set `CLUSTER_NAME`.

## Build your translator

Everything goes through the `send_alert` function at the top of
[kasten-alerts.sh](./kasten-alerts.sh). It receives one alert as JSON on stdin.
By default it prints it. There are two ways to connect your tool.

### Option 1: collect the logs (no code)

If the container logs of the cluster already go to your tool (OpenShift Logging
`ClusterLogForwarder` to Splunk, Splunk Connect for Kubernetes, a Zabbix or Helix
log agent...), there is nothing to change. Filter on the container `kasten-alerts`
in the namespace `kasten-io`, parse the JSON, and build the alert on
`labels.alertname`, `labels.severity`, `labels.cluster` and
`annotations.description`. For instance in Splunk:

```
index=openshift kubernetes.namespace_name="kasten-io" kubernetes.container_name="kasten-alerts"
| spath input=message
| search status="firing"
| dedup fingerprint
| table evaluatedAt labels.cluster labels.severity labels.alertname annotations.description
```

(Adapt the index and the field names to your log forwarder.)

### Option 2: push the alert from the script

Replace the body of `send_alert`. For instance, to send each alert as an event to the
Splunk HTTP Event Collector:

```bash
send_alert() {
  jq -c '{sourcetype: "kasten:alert", event: .}' \
  | curl -sS --fail --max-time 10 \
      -H "Authorization: Splunk $SPLUNK_HEC_TOKEN" \
      --data-binary @- "$SPLUNK_HEC_URL/services/collector/event" >/dev/null \
  || echo "[kasten-alerts] ERROR: cannot send to Splunk" >&2
}
```

The same pattern works for any tool with an HTTP API for events (BMC Helix event
ingestion, Zabbix API, a generic webhook): change the `jq` filter to the format the
tool expects, and the `curl` call. Keep the `|| echo ... >&2`, so that a failed
delivery is visible in the job logs. Store the token in a Secret and pass it as an
environment variable to the CronJob, not in the ConfigMap.

## Tested

Kasten 9.0.11 on OpenShift 4.18 (2 Dec 2026):

- the CronJob runs with the restricted SCC, detects the cluster name and prints the
  same alerts as the PromQL expressions of the rules evaluated by hand on the
  Kasten Prometheus (`kasten-policies-without-export-location` and two
  `kasten-event-group` on the test cluster),
- every alert template, the `cluster` label priority, the deployment check and the
  "Prometheus down" case were checked with simulated data.

## Limitations

- `for: 5m` of `kasten-deployment-down` is approximated without state: the alert
  fires when the deployment has no available replica and its status has not
  changed for 5 minutes. A deployment scaled to 0 can fire on the first run.
- The CronJob runs every 5 minutes, so an alert can arrive up to 5 minutes later
  than with Prometheus (which evaluates every minute or less).
- If you change the PrometheusRules, change the script too. The `rule` calls
  follow the order of the rules, so the two are easy to compare.
