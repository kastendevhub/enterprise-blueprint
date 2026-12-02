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

One JSON line per firing alert, on the container stdout. Here is the log of a run
in the OpenShift console, with three alerts firing (a failed backup, an
`invalidPolicy` event and a failed repository maintenance), then the end-of-run line:

![Log of a kasten-alerts run in the OpenShift console](images/kasten-alerts-output.png)

When nothing is wrong, the log has only the last line (`evaluation done on cluster
..., 0 error(s)`). An empty log body means "no alert", not "the script did not run".

The structure of each line is the structure of an alert in an Alertmanager webhook:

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
`[kasten-alerts]`, so stdout only contains alerts. The console and `oc logs` show
both streams together, which is why the end-of-run line appears after the alerts.
A log forwarder can usually tell them apart (the `stream` field in OpenShift
Logging).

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

### Example: a metric to BMC Helix Operations Management

The values of the [second example](#second-example-snapshots-and-restore-points)
can go to the metric API of BMC Helix Operations Management
([`POST /metrics-gateway-service/api/v1.0/insert`](https://docs.helixops.ai/bin/IT-Operations-Management/Operations-Management/BMC-Helix-Operations-Management/bhom253/Policy-event-data-and-metric-data-management-endpoints-in-the-REST-API/Metric-operation-management-endpoints-in-the-REST-API/)).
This replacement of `send` in [kasten-alerts-snaps.sh](./kasten-alerts-snaps.sh)
sends `kasten_retired_artifacts` to Helix and prints everything else as before, so the
alerts stay in the job logs:

```bash
send() {
  local doc body
  doc="$(cat)"
  body="$(printf '%s' "$doc" | jq -c '
    select(.type == "metric" and .name == "kasten_retired_artifacts")
    | [{
        labels: {
          metricName:   .name,
          hostname:     .cluster,
          source:       "kasten",
          entityTypeId: "KastenCatalog",
          entityName:   "catalog",
          instanceName: "catalog",
          entityId:     "kasten:\(.cluster):KastenCatalog:catalog",
          hostType:     "cluster",
          isKpi:        "true",
          unit:         "Count"
        },
        samples: [{value: .value, timestamp: (.evaluatedAt | fromdateiso8601 * 1000)}]
      }]')"
  if [ -z "$body" ]; then
    printf '%s\n' "$doc"          # alerts and other metrics: unchanged, on stdout
    return
  fi
  curl -sS --fail --max-time 10 \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer $BMC_HELIX_TOKEN" \
      --data-binary "$body" "$BMC_HELIX_URL/metrics-gateway-service/api/v1.0/insert" >/dev/null \
  || echo "[kasten-alerts-snaps] ERROR: cannot send $(printf '%s' "$doc" | jq -r .name) to BMC Helix" >&2
}
```

For the run shown above, Helix receives:

```json
[
  {
    "labels": {
      "metricName": "kasten_retired_artifacts",
      "hostname": "kasten-se-lab",
      "source": "kasten",
      "entityTypeId": "KastenCatalog",
      "entityName": "catalog",
      "instanceName": "catalog",
      "entityId": "kasten:kasten-se-lab:KastenCatalog:catalog",
      "hostType": "cluster",
      "isKpi": "true",
      "unit": "Count"
    },
    "samples": [
      { "value": 334516, "timestamp": 1796224799000 }
    ]
  }
]
```

How the labels are filled:

- **`hostname` is the cluster**, so the metrics of all clusters land on one device
  per cluster in Helix. This is why `CLUSTER_NAME` matters.
- **`entityId` follows the pattern of the BMC examples**,
  `source:hostname:entityTypeId:entityName`. It must stay the same from one run
  to the next, so the samples add up to one time series.
- **`timestamp` is `evaluatedAt` in epoch milliseconds**, the 13-digit format of the
  BMC examples.
- **The other values (`KastenCatalog`, `catalog`, `cluster`, `Count`) are a choice.**
  Agree on them with the Helix team, because they decide where the metric appears
  in their console. The API is case sensitive.

To send all 8 values, remove `and .name == "kasten_retired_artifacts"` and take the
unit from the metric (`seconds`, `bytes`...), mapped to the unit names your Helix
uses. To save calls, collect the documents and send one array per run instead of
one call per value. This example was written from the BMC documentation (Helix
Operations Management 25.3) and has not been run against a Helix instance. Getting
the token (JWT or API key, see the BMC page on access and authentication) is up to
you.

## Second example: snapshots and restore points

[kasten-alerts-snaps.sh](./kasten-alerts-snaps.sh) is a second, independent example,
built around snapshots and restore points. Every 5 minutes it reports these values,
plus the `kasten-failed-action` alert copied from `kasten-alerts.sh`:

| Value | Source | Dashboard |
|---|---|---|
| `kasten_live_artifacts` | dashboardbff `/v0/snapshots/summary` | Activity > live artifacts |
| `kasten_retired_artifacts` | dashboardbff `/v0/snapshots/summary` | Activity > retired artifacts |
| `kasten_snapshot_count` | Prometheus `sum(catalog_storage_artifact_count{category="snapshot",retirement="live"})` | Data Usage > Snapshots (count) |
| `kasten_snapshot_size_bytes` | Prometheus `sum(snapshot_storage_size_bytes{category="snapshot",type="physical"})` | Data Usage > Snapshots (size) |
| `kasten_volumesnapshot_count` | Kubernetes API: VolumeSnapshots with the label `kasten_io_jobid` | |
| `kasten_volumesnapshot_size_bytes` | same, sum of `status.restoreSize` | |
| `kasten_oldest_storage_snapshot` | same, oldest `creationTimestamp` | |
| `kasten_newest_storage_snapshot` | same, newest `creationTimestamp` | |

Each value is one JSON line with `"type": "metric"`, and the alerts keep the format of
`kasten-alerts.sh` (`"status": "firing"`):

```json
{"type":"metric","name":"kasten_oldest_storage_snapshot","value":24125404,"unit":"seconds","cluster":"kasten-se-lab","source":"kubernetes","labels":{"namespace":"ppiutti-pacman","volumesnapshot":"k10-csi-snap-nlz722rf5qf7blsq","pvc":"pacman-mongodb","creationTimestamp":"2026-02-26T09:16:18Z","restoreSize":"8Gi","readyToUse":true},"evaluatedAt":"2026-12-02T14:46:22Z"}
```

A run in the OpenShift console: the 8 values are always there, one line each. The
`kasten-failed-action` alerts (lines 9 and 10, here produced by the
[test below](#trigger-a-test-alert)) only appear when an action failed in the
last hour:

![Log of a kasten-alerts-snaps run in the OpenShift console](images/kasten-alerts-snaps-output.png)

Your tool tells them apart with `type`: `"metric"` for a value, absent for an
alert (which has `"status": "firing"` instead).

The oldest and newest snapshots are given as an age in seconds, a number your tool can
graph and compare with a threshold. For instance, alert if the oldest snapshot is older
than your longest retention (a snapshot that Kasten never retired), or if the newest one
is older than your backup frequency (no snapshot is being taken anymore).

Install it like the first one:

```
oc create configmap kasten-alerts-snaps-script -n kasten-io \
  --from-file=kasten-alerts-snaps.sh --dry-run=client -o yaml | oc apply -f -
oc apply -f kasten-alerts-snaps-cronjob.yaml
```

Notes on the sources:

- **The live and retired artifacts are not in Prometheus.** The catalog only exports
  per-category counts. The script asks dashboardbff, the backend of the dashboard,
  as the dashboard does. This endpoint is internal and undocumented, so check it
  after an upgrade. It does not touch the Kubernetes API. The pod carries the
  label `access-k10-services: allowed`, which the Kasten NetworkPolicy
  `access-k10-services` uses to open port 8000 of the Kasten services.
- **"Live artifacts" is not the number of restore points.** It counts every
  artifact in the catalog: each Kubernetes resource, volume and snapshot of each
  restore point. On the test cluster, 55,710 live artifacts for 188 snapshots.
- **The size of a snapshot is the size needed to restore it, not the space it
  uses.** Kasten records the `restoreSize` of the VolumeSnapshotContent, usually the
  size of the PVC. The space really allocated by the storage depends on the CSI
  driver, and most drivers report the full volume size, so `logical` and `physical`
  are usually equal. To know the real consumption, ask the storage (the console
  of the array, Ceph, the cloud provider's bill...).
- **The catalog and the cluster can disagree.** `kasten_snapshot_count` comes from
  the Kasten catalog, `kasten_volumesnapshot_count` from the VolumeSnapshots on the
  cluster (188 and 171 on the test cluster). A snapshot that is not a CSI
  VolumeSnapshot, a snapshot still being retired, or a VolumeSnapshot deleted
  outside of Kasten makes them differ. A gap that keeps growing is worth a look.
- **One API call per run** for the VolumeSnapshots, in all namespaces, filtered on
  the label `kasten_io_jobid`. This needs a read-only ClusterRole (`list
  volumesnapshots`). Everything else comes from Kasten.

## Trigger a test alert

On a healthy cluster, the scripts print no alert, and you cannot tell whether
your tool would receive one. [test-failed-action.yaml](./test-failed-action.yaml)
creates an application whose backup fails every time: a normal deployment, with a
Kanister blueprint whose backup action runs `exit 1`, and an on-demand policy for it.

```
oc apply -f test-failed-action.yaml
# run the policy
cat <<EOF | oc create -f -
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-kasten-fail-demo-
spec:
  subject:
    apiVersion: config.kio.kasten.io/v1alpha1
    kind: Policy
    name: kasten-fail-demo-backup
    namespace: kasten-io
EOF
```

(or click "Run Once" on the policy in the dashboard). After a couple of minutes,
the backup is `Failed` ("Job failed to be executed"). Then run a job without
waiting for the schedule:

```
oc create job -n kasten-io --from=cronjob/kasten-alerts-snaps test-alert
oc logs -n kasten-io job/test-alert
```

You get two `kasten-failed-action` alerts, as in the screenshot above: one for the
`backup` action (with `app_namespace: kasten-fail-demo`) and one for the policy
`run` action, which has no `app_namespace`. `kasten-alerts` gives the same two
alerts. They keep firing on every run for one hour after the failure, then
disappear: this is the moment your tool should close them.

Clean up:

```
oc delete job -n kasten-io test-alert
oc delete policy kasten-fail-demo-backup blueprint kasten-fail-demo-bp -n kasten-io
oc delete ns kasten-fail-demo
```

## Tested

Kasten 9.0.11 on OpenShift 4.18 (2 Dec 2026):

- `kasten-alerts-snaps.sh` returns the same live artifacts (55,710), retired
  artifacts (334,516), snapshot count (188) and snapshot size (2 TiB) as the
  dashboard, and the oldest/newest VolumeSnapshot found with `oc`,
- [test-failed-action.yaml](./test-failed-action.yaml) makes the backup fail, and
  the next run prints the two `kasten-failed-action` alerts,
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
