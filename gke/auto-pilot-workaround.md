# Kasten export fails on GKE Autopilot: zone-key workaround

## Symptom

On a GKE Autopilot cluster, exporting a restore point fails with an error like this:

```
admission webhook "warden-validating.common-webhooks.networking.gke.io" denied the request:
GKE Warden rejected the request because it violates one or more constraints.
Violations details: {"[denied by autogke-node-affinity-selector-limitation]":
["Key 'topology.gke.io/zone' is not allowed with node affinity; Autopilot only allows labels with keys:
cloud.google.com/compute-class, ..., topology.kubernetes.io/region, topology.kubernetes.io/zone, ..."]}
```

## Root cause

For a file-mode export, Kasten starts a `copy-vol-data-` pod in the Kasten namespace. Kasten copies the PV's `spec.nodeAffinity.required` into that pod unchanged, so the pod gets scheduled in the volume's zone.

The GCE PD CSI driver labels every PV it creates with this node affinity:

```yaml
nodeAffinity:
  required:
    nodeSelectorTerms:
    - matchExpressions:
      - key: topology.gke.io/zone
        operator: In
        values: [us-west1-a]
```

Autopilot's Warden validating webhook rejects any pod whose node affinity uses `topology.gke.io/zone`. It accepts only the standard label, `topology.kubernetes.io/zone`. The copy pod is therefore never created, and the export fails. Kasten has no setting to change this.

## Workaround

A `MutatingAdmissionPolicy` renames the key to `topology.kubernetes.io/zone` on the Kasten copy pods and keeps the zone values. Kubernetes runs mutating admission before validating admission, so Warden only sees the rewritten pod. You don't need to change or restart Kasten.

### Validation

These are the test conditions:
- GKE Autopilot 1.36.4 on the regular channel.
- A PD-CSI `standard-rwo` PVC.
- VolumeSnapshot CRDs and a `VolumeSnapshotClass`, installed by hand.
- An S3-compatible export target.

### Prerequisites

- The cluster must serve `MutatingAdmissionPolicy` from `admissionregistration.k8s.io/v1`. To check:

  ```bash
  kubectl api-resources --api-group=admissionregistration.k8s.io | grep -i mutatingadmissionpolicy
  ```

  The policy was validated on GKE 1.36.4. GKE 1.35 and older don't serve this API. On those clusters, use the [Kyverno workaround](#workaround-for-clusters-without-mutatingadmissionpolicy-kyverno) instead.
- You need permission to create the cluster-scoped `MutatingAdmissionPolicy` and `MutatingAdmissionPolicyBinding`, which normally means cluster-admin.
- The policy assumes Kasten runs in the `kasten-io` namespace. If yours runs elsewhere, change `kasten-io` in the `matchConditions` expression.

### Deploy

1. Save the following as `k10-autopilot-zone-key.yaml`:

   ```yaml
   apiVersion: admissionregistration.k8s.io/v1
   kind: MutatingAdmissionPolicy
   metadata:
     name: k10-autopilot-zone-key
   spec:
     failurePolicy: Fail
     reinvocationPolicy: Never
     matchConstraints:
       resourceRules:
       - apiGroups: [""]
         apiVersions: ["v1"]
         operations: ["CREATE"]
         resources: ["pods"]
     matchConditions:
     - name: k10-copy-vol-data-with-gke-zone-key
       expression: >-
         object.metadata.namespace == 'kasten-io' &&
         has(object.metadata.generateName) &&
         object.metadata.generateName.startsWith('copy-vol-data-') &&
         has(object.spec.affinity) && has(object.spec.affinity.nodeAffinity) &&
         has(object.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution) &&
         object.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key == 'topology.gke.io/zone'
     mutations:
     - patchType: JSONPatch
       jsonPatch:
         expression: >-
           [JSONPatch{op: "replace",
             path: "/spec/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution/nodeSelectorTerms/0/matchExpressions/0/key",
             value: "topology.kubernetes.io/zone"}]
   ---
   apiVersion: admissionregistration.k8s.io/v1
   kind: MutatingAdmissionPolicyBinding
   metadata:
     name: k10-autopilot-zone-key
   spec:
     policyName: k10-autopilot-zone-key
   ```

2. Optionally, validate it on the server first:

   ```bash
   kubectl apply --dry-run=server -f k10-autopilot-zone-key.yaml
   ```

3. Apply it:

   ```bash
   kubectl apply -f k10-autopilot-zone-key.yaml
   ```

   Autopilot may print this warning, which you can ignore:

   ```
   Warning: AdmissionWebhookController: mutated namespaceselector of the policies to enforce GKE Autopilot policies.
   ```

   Autopilot changes the policy so that it skips system namespaces. This doesn't affect `kasten-io`.

4. Wait about 20 seconds for the policy to take effect.

5. **Run the export again.** Kasten doesn't retry a failed ExportAction, so start a new export from the dashboard, a policy run, or a new `ExportAction` with `spec.exportData.enabled: true`.

### Verify

- The new export should reach `Complete`. Without the policy, the same export fails with `autogke-node-affinity-selector-limitation`.
- To watch the rewrite while an export runs, look at the copy pod. It only exists while data is being copied. The output should show the key `topology.kubernetes.io/zone` where the PV has `topology.gke.io/zone`:

  ```bash
  kubectl -n kasten-io get pod -l createdBy=kanister \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.affinity.nodeAffinity}{"\n"}{end}'
  ```

  This command was not tested. If the label selector matches nothing, run `kubectl -n kasten-io get pod` and find the `copy-vol-data-*` pod.
- Check that both objects exist:

  ```bash
  kubectl get mutatingadmissionpolicy,mutatingadmissionpolicybinding k10-autopilot-zone-key
  ```

### Scope and behaviour

- **What it matches:** only pod CREATE requests in `kasten-io` where the `generateName` prefix is `copy-vol-data-` and the first node-selector requirement's key is exactly `topology.gke.io/zone`. The policy skips every other pod.
- **What it changes:** only the key name. The zone values stay, including the multiple zones of a regional PD, so the pod is still scheduled where the volume is.
- **Limit:** it only rewrites the first expression of the first term. GCE PD PVs, zonal and regional, have a single expression, so this covers them. A PV with more terms or expressions that use `topology.gke.io/zone` would still be rejected.
- **Failure mode:** `failurePolicy: Fail` means an evaluation error blocks matching pods. The match conditions keep it from blocking any other pod.
- **Not tested:**
  - Kasten 9.0.7 with the policy. The policy doesn't depend on the Kasten version.
  - Block-mode export.
  - Restore.
  - Other Kasten pods that might inherit the PV's affinity.

### Remove

Remove the policy once a Kasten release with the fix is installed, or if you need to roll back:

```bash
kubectl delete mutatingadmissionpolicybinding k10-autopilot-zone-key
kubectl delete mutatingadmissionpolicy k10-autopilot-zone-key
```

Delete the binding first, so that the policy stops applying right away. After removal, exports on Autopilot fail again until the fix is in the product.

## Workaround for clusters without MutatingAdmissionPolicy (Kyverno)

GKE 1.35 and older don't serve `MutatingAdmissionPolicy`. Applying the policy above there fails with `no matches for kind "MutatingAdmissionPolicy" in version "admissionregistration.k8s.io/v1"`. On those clusters, Kyverno can do the same rewrite through its own mutating webhook.

Use Kyverno's **`MutatingPolicy`** (`policies.kyverno.io/v1`), not the classic `ClusterPolicy` (`kyverno.io/v1`). Kyverno 1.20 no longer accepts new or updated `ClusterPolicy` objects, and rejects them with `Kyverno v1.20 removed execution of legacy kyverno.io policy types`. `MutatingPolicy` uses the same CEL and JSONPatch syntax as the Kubernetes policy, but Kyverno enforces it, so the cluster doesn't need the Kubernetes API.

### Validation

These are the test conditions:
- GKE Autopilot **1.35.8-gke.1796000** on the stable channel. Like the clusters described above, it doesn't serve `MutatingAdmissionPolicy`.
- Kyverno 1.20.0, installed with Helm chart `kyverno/kyverno` 3.10.0 and default values.
- Kasten 9.0.8.
- A PD-CSI `standard-rwo` PVC and an S3-compatible export target.

Results:
- Without the policy, the export failed with the Warden `autogke-node-affinity-selector-limitation` denial.
- With the policy, the export reached `Complete`, in two separate runs. The copy pod was created with key `topology.kubernetes.io/zone` and the original zone value.
- With the policy in place, a pod in `kasten-io` without the `copy-vol-data-` prefix and with the same affinity was still rejected by Warden. This shows the policy doesn't touch other pods.

### Prerequisites

- Kyverno is installed and serves `policies.kyverno.io/v1` `MutatingPolicy`. To check:

  ```bash
  kubectl get crd mutatingpolicies.policies.kyverno.io -o jsonpath='{.spec.versions[*].name}'
  ```

  The output must include `v1`. Only Kyverno 1.20.0 was tested.
- To install Kyverno:

  ```bash
  helm repo add kyverno https://kyverno.github.io/kyverno/
  helm repo update kyverno
  helm install kyverno kyverno/kyverno --version 3.10.0 -n kyverno --create-namespace
  kubectl -n kyverno rollout status deploy/kyverno-admission-controller
  ```

- You need permission to create the cluster-scoped `MutatingPolicy`, which normally means cluster-admin.
- The policy assumes Kasten runs in the `kasten-io` namespace. If yours runs elsewhere, change `kasten-io` in the `matchConditions` expression.

### Deploy

1. Save the following as `k10-autopilot-zone-key-kyverno.yaml`:

   ```yaml
   apiVersion: policies.kyverno.io/v1
   kind: MutatingPolicy
   metadata:
     name: k10-autopilot-zone-key
   spec:
     autogen:
       podControllers:
         controllers: []
     failurePolicy: Fail
     reinvocationPolicy: Never
     matchConstraints:
       resourceRules:
       - apiGroups: [""]
         apiVersions: ["v1"]
         operations: ["CREATE"]
         resources: ["pods"]
     matchConditions:
     - name: k10-copy-vol-data-with-gke-zone-key
       expression: >-
         object.metadata.namespace == 'kasten-io' &&
         has(object.metadata.generateName) &&
         object.metadata.generateName.startsWith('copy-vol-data-') &&
         has(object.spec.affinity) && has(object.spec.affinity.nodeAffinity) &&
         has(object.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution) &&
         object.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key == 'topology.gke.io/zone'
     mutations:
     - patchType: JSONPatch
       jsonPatch:
         expression: >-
           [JSONPatch{op: "replace",
             path: "/spec/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution/nodeSelectorTerms/0/matchExpressions/0/key",
             value: "topology.kubernetes.io/zone"}]
   ```

   `autogen.podControllers.controllers: []` stops Kyverno from also generating rules for Deployments, Jobs and other controllers. Kasten creates the copy pod directly, so a rule on Pods is enough.

2. Apply it and check that it is ready:

   ```bash
   kubectl apply -f k10-autopilot-zone-key-kyverno.yaml
   kubectl get mutatingpolicy k10-autopilot-zone-key -o jsonpath='{.status.conditionStatus.ready}{"\n"}'
   ```

   The second command should print `true`.

3. **Run the export again.** Kasten doesn't retry a failed ExportAction, so start a new export.

### Verify

- The new export should reach `Complete`.
- While the export runs, the `copy-vol-data-*` pod in `kasten-io` should show key `topology.kubernetes.io/zone`:

  ```bash
  kubectl -n kasten-io get pod -o json | jq -r '.items[] | select(.metadata.name|startswith("copy-vol-data-")) | "\(.metadata.name) \(.spec.affinity.nodeAffinity|tojson)"'
  ```

### Scope and behaviour

The scope and limits are the same as for the MutatingAdmissionPolicy above, since the match conditions and patch are identical. In addition:

- With `failurePolicy: Fail`, Kasten copy pods can't be created while the Kyverno admission controller is unavailable. Other pods are not affected by this policy.
- If Kyverno is removed, or the policy is deleted, exports on Autopilot fail again.

### Remove

```bash
kubectl delete mutatingpolicy k10-autopilot-zone-key
```

## Product fix

The proposed fix is for Kasten to translate `topology.gke.io/zone` to `topology.kubernetes.io/zone`, keeping the values, when it builds the copy pod's node affinity. Another option is to copy only the standard topology labels.
