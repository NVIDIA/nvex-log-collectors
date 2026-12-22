# Run:AI Log Collector

A collection of diagnostic utilities for Run:AI environments. These scripts automate the collection of logs, configurations, and resource manifests from Kubernetes clusters to aid in debugging and troubleshooting.

Run the usage examples below from this component's directory. From the repository root:

```bash
cd runai
```

## Version

Component version: **1.3.0** (see [VERSION](VERSION) and [CHANGELOG.md](CHANGELOG.md) for component version and change history). This is separate from the [NVEX Log Collectors version](../VERSION).

This project uses [Semantic Versioning](https://semver.org/). Each release is tagged as `runai/v<MAJOR>.<MINOR>.<PATCH>` (e.g. `runai/v1.3.0`). Releases up to 1.2.1 were published from [runai-professional-services/log-collector](https://github.com/runai-professional-services/log-collector).

## Table of Contents

- [Version](#version)
- [Prerequisites](#prerequisites)
- [Scripts](#scripts)
- [cluster.sh](#clustersh)
  - [Prerequisites](#prerequisites-1)
  - [Usage](#usage)
  - [Container logs and flooding](#container-logs-and-flooding)
  - [Control-plane database snapshot](#control-plane-database-snapshot)
  - [Output](#output)
- [workload.sh](#workloadsh)
  - [Prerequisites](#prerequisites-2)
  - [Usage](#usage-1)
  - [Detection](#detection)
  - [Output](#output-1)
- [gpu.sh](#gpush)
  - [Prerequisites](#prerequisites-3)
  - [Usage](#usage-2)
  - [Namespace detection](#namespace-detection)
  - [Output](#output-2)
- [scheduler_snapshot.sh](#scheduler_snapshotsh)
  - [Usage](#usage-3)
  - [What the snapshot contains](#what-the-snapshot-contains)
  - [Output](#output-3)

## Prerequisites

- **kubectl** (with cluster access)
- **helm**

## Scripts

| Script | Purpose |
|--------|---------|
| `cluster.sh` | Cluster-wide logs from Run:AI namespaces + scheduler resources |
| `workload.sh` | Individual workload diagnostics |
| `gpu.sh` | GPU Operator logs and configuration |
| `scheduler_snapshot.sh` | Scheduler debug snapshots from all Run:AI scheduler deployments |

---

## cluster.sh

Collects Run:AI cluster logs via kubectl (or `oc` on OpenShift) and generates a general information dump to aid in debugging and troubleshooting Run:AI environments. It processes the following namespaces when present: `runai`, `runai-backend`, `knative-serving`, `knative-operator`, and `runai-reservation`. It also collects scheduler resources (projects, queues, nodepools, departments, access rules).

Every namespace is collected with the same object set — pods, ConfigMaps, Secret metadata, Services, Deployments, StatefulSets, DaemonSets, Jobs, CronJobs, PVCs, the PVs those claims are bound to, and Ingresses or Routes — with namespace-specific resources added on top. Namespaces that don't exist are skipped automatically. On OpenShift the script uses `oc` and collects Routes instead of Ingresses. If the Knative operator namespace uses the alternate spelling `knativeoperator`, it is detected and collected automatically.

### Prerequisites

- [kubectl](https://kubernetes.io/docs/tasks/tools/#kubectl) (with admin access to the cluster) — or `oc` on OpenShift
- [helm](https://helm.sh/docs/intro/install/)
- `curl` and `jq` (optional) — required only for the Run:AI control-plane API data (IDP settings, clusters, tenants, K8s settings)

### Usage

```bash
chmod +x ./cluster.sh
./cluster.sh
```

| Option | Description |
|--------|-------------|
| `--include-sensitive-data` | Include full Secret data, and leave Helm values and the rendered Helm manifest unredacted. |
| `--log-since <duration>` | Collect only the last `<duration>` of container logs (kubectl syntax: `30m`, `6h`, `1h30m`). Default: the full log the node still retains. |
| `--collect-db-snapshot` | Add a read-only snapshot of the control-plane tenant and realm tables. See [Control-plane database snapshot](#control-plane-database-snapshot). |
| `--help` | Show help and exit. |

Color output is enabled automatically on interactive terminals. Set `NO_COLOR=1` to disable it.

By default, Kubernetes Secret *values* are withheld (metadata only), Secret data
in the rendered Helm manifest is replaced with `"<REDACTED>"` (key names kept),
and Helm values are collected with credential values redacted
(`password`, `clientSecret`, `apiToken`, and similar). Configuration used for
upgrades and debugging — images, resources, feature flags, URLs, Secret
*references* (`existingSecret`, `extraEnvVarsSecret`, `imagePullSecrets`), and
Secret key *names* (`passwordKey`, `adminPasswordKey`) — is kept.

To include full Secret data and leave Helm output unredacted:

```bash
./cluster.sh --include-sensitive-data
```

Review an archive created with this option carefully before sharing it.

### Container logs and flooding

Container logs are collected in full by default, because a window narrowed at
collection time cannot be widened afterwards. `--log-since` bounds them when a
flooding container would otherwise make the collection impractical; previous
(pre-restart) logs are always collected in full, since the restart under
investigation may predate the window.

Any log of 500 lines or more also gets a `*.patterns.txt` beside it. It lists
the distinct messages in the log — timestamps, UUIDs, addresses and numbers
replaced with placeholders so repetitions of one message collapse into a single
row — with the count, share, first-seen and last-seen timestamp of each, and the
first occurrence of the ten most frequent verbatim.

Its header states the window the file actually covers. This matters when one
message dominates: the node rotates such a container's earlier output away, so a
19 MB log can hold five minutes of one repeated warning and nothing of the
startup sequence, and the `.log` file itself gives no sign of it. Logs where a
single pattern accounts for 80% or more of the lines are listed under **Flooded
container logs** in `collection-summary.txt`.

### Control-plane database snapshot

`--collect-db-snapshot` records what the control plane believes about its own
tenants: `tenants_manager.tenants`, `identity_manager.realms` and
`keycloak.realm`. When those three disagree, the symptom appears in the UI and
the API while every Kubernetes object looks healthy, so nothing else in the
archive can show it.

```bash
./cluster.sh --collect-db-snapshot
```

The queries run inside the backend Postgres pod in a session the server holds to
`default_transaction_read_only=on`. Credentials are resolved inside the
container, where the chart puts them: the Bitnami PostgreSQL the backend ships
mounts the password as a file and passes `POSTGRES_PASSWORD_FILE` rather than
exporting the value. The superuser is preferred, because the three schemas are
owned by different roles and a role that cannot read one of them reports it as
absent. A password found outside — older charts that do export one — is piped to
`psql` over stdin rather than passed as an argument.

Columns are named explicitly, and those whose names look like credentials are
left out unless `--include-sensitive-data` is also given — each file lists what
it withheld. On 2.26 none of the three tables has such a column, so in practice
the filter is a safety net rather than something that fires.

The statements are written to `db-snapshot/queries.sql` whether or not the
snapshot succeeds. If the backend uses an external database, or the pod cannot
be reached, `db-snapshot/NOT-COLLECTED.txt` says so and the SQL is there to hand
over as-is.

### Output

Creates a **single** combined archive containing one folder per collected namespace:

```
<control-plane>-runai-log-collector-output-<DD-MM-YYYY_HH-MM>.tar.gz
```

`<control-plane>` is derived from the control-plane URL (e.g. `itay-sloth-gpu-runailabs-cs-com`). Producing one archive means there is always exactly one file to attach, regardless of how many namespaces exist.

Collection happens inside a directory of the same name, created next to the archive and removed once the archive is written. Nothing else in the working directory is read, written, or deleted.

**Top-level structure:**

```
<control-plane>-runai-log-collector-output-<timestamp>/
├── collection-summary.txt
├── runai/
├── runai-backend/
├── knative-serving/
├── knative-operator/        # or "knativeoperator"
└── runai-reservation/
```

- **`collection-summary.txt`** — an at-a-glance report: cluster/control-plane URLs, CLI used, the log window, a per-namespace table of pods / total container restarts / issues, any skipped namespaces, the **event horizon** table, and any **flooded container logs**.

The event horizon table records how many events each namespace still held and
the timestamp of the oldest one. Kubernetes expires events after an hour by
default and OpenShift after three, so a near-empty `events_<namespace>.txt`
means the rest aged out rather than that the namespace was quiet — a distinction
that is not recoverable later. The same note is appended to each events file.

#### Filename convention

Every collected file is named so that it still says what it is after being
copied out of the archive and attached to a ticket:

| Form | Meaning | Example |
|------|---------|---------|
| `<plural>_<namespace>.<ext>` | Every object of one kind in one namespace | `statefulsets_runai-backend.yaml` |
| `<plural>.<api.group>_<namespace>.yaml` | Same, qualified when two groups' resources share a folder | `services.serving.knative.dev_knative-serving.yaml` |
| `<singular>_<object>.yaml` | One named object | `scheduler/project_team-a.yaml` |
| `<thing>-list.txt` | A `kubectl get` table rather than manifests | `node-list.txt`, `pod-list_runai.txt` |
| `<tool>-<subject>_<scope>.<ext>` | Output of something other than `kubectl` | `helm-history_runai-backend.txt` |
| `<schema>.<table>.txt` | A database table | `db-snapshot/keycloak.realm.txt` |

Underscores separate the name's fields, hyphens separate words inside a field,
and resource names are plural when the file holds a collection and singular when
it holds one object.

#### Common to every namespace folder

| File / dir | Description |
|------------|-------------|
| `logs/${POD}_describe.txt` | `kubectl describe pod $POD` |
| `logs/${POD}_${CONTAINER}.log` | Current container logs (`kubectl logs --timestamps`) |
| `logs/${POD}_${CONTAINER}.patterns.txt` | Deduplicated message patterns with counts and first-seen timestamps — present for logs of 500 lines or more |
| `logs/${POD}_${CONTAINER}_previous.log` | Previous (pre-restart) container logs — only present when a container had restarted |
| `logs/${POD}_${CONTAINER}_init.log` | Init container logs (and `_init_previous.log` when applicable) |
| `events_<namespace>.txt` | `kubectl -n <namespace> get events --sort-by=.lastTimestamp`, with the event horizon appended |
| `pod-list_<namespace>.txt` | `kubectl -n <namespace> get pods -o wide` |
| `pods_<namespace>.yaml` | `kubectl -n <namespace> get pods -o yaml` |
| `configmaps_<namespace>.yaml` | `kubectl -n <namespace> get cm -o yaml` |
| `secret-metadata_<namespace>.txt` | Secret names, types, and creation times; values withheld |
| `secrets_<namespace>.yaml` | Full Secret manifests; present only with `--include-sensitive-data` |
| `services_<namespace>.yaml` | `kubectl -n <namespace> get svc -o yaml` |
| `deployments_<namespace>.yaml` | `kubectl -n <namespace> get deployments.apps -o yaml --show-managed-fields` |
| `statefulsets_<namespace>.yaml` | `kubectl -n <namespace> get statefulsets.apps -o yaml --show-managed-fields` |
| `daemonsets_<namespace>.yaml` | `kubectl -n <namespace> get daemonsets.apps -o yaml` |
| `jobs_<namespace>.yaml` | `kubectl -n <namespace> get jobs.batch -o yaml` |
| `cronjobs_<namespace>.yaml` | `kubectl -n <namespace> get cronjobs.batch -o yaml` |
| `pvcs_<namespace>.yaml` | `kubectl -n <namespace> get pvc -o yaml` |
| `pvs_<namespace>.yaml` | The PersistentVolumes those claims are bound to, as YAML. States that there are none when the namespace has no bound claims. |
| `ingresses_<namespace>.yaml` / `routes_<namespace>.yaml` | Ingresses (kubectl) or Routes (OpenShift) |
| `collection-failures.txt` | Failures-only log for that namespace: any failed command with its `stderr`, plus warnings. States "no failures" when everything succeeded. |

Deployments and StatefulSets keep their managed fields: the field manager on
`spec.replicas` is routinely the only record that a workload was scaled by hand
rather than by the operator that owns it. A client too old for
`--show-managed-fields` is detected at startup and the objects are collected
without it.

PVCs and PVs are collected as YAML rather than as a listing so that
`creationTimestamp` is preserved — an AGE column has to be back-computed against
a "now" that the reader of the archive does not have.

Pods are collected as manifests as well as a listing. `describe` renders the
state a pod is in; the manifest keeps the resource requests, volume definitions,
node selectors and tolerations that explain how it got there.

#### `runai` namespace

| File | Command |
|------|---------|
| `helm-releases-list.txt` | `helm ls -A` |
| `helm-values_runai-cluster.yaml` | `helm -n runai get values runai-cluster` (credential keys redacted by default) |
| `helm-history_runai-cluster.txt` | `helm -n runai history runai-cluster` |
| `helm-manifest_runai-cluster.yaml` | `helm -n runai get manifest runai-cluster` (Secret data withheld by default) |
| `node-list.txt` | `kubectl get nodes -o wide` |
| `node-list-detailed.txt` | `kubectl get nodes` with CPU/RAM/GPU/OS/kubelet/runtime columns |
| `runaiconfigs_runai.yaml` | `kubectl -n runai get runaiconfig -o yaml` |
| `configs.kai.scheduler.yaml` (3.0+) or `configs.engine.run.ai_runai.yaml` (2.x) | `kubectl get configs.kai.scheduler -o yaml`, or `kubectl -n runai get configs.engine.run.ai -o yaml` |
| `scheduler/<resource>-list.txt` + `scheduler/project_*.yaml` | Projects: `projects.kai.resources` (3.0+) or `projects.run.ai` (2.x) |
| `scheduler/queues.scheduling.run.ai-list.txt` + `scheduler/queue_*.yaml` | Queues list and individual manifests |
| `scheduler/<resource>-list.txt` + `scheduler/nodepool_*.yaml` | Node pools: `nodepools.kai.resources` (3.0+) or `nodepools.run.ai` (2.x) |
| `scheduler/<resource>-list.txt` + `scheduler/department_*.yaml` | Departments: `departments.kai.resources` (3.0+) or `departments.scheduling.run.ai` (2.x) |
| `scheduler/accessrules.run.ai-list.txt` + `scheduler/accessrule_*.yaml` | Access rules list and individual manifests |
| `scheduler/<resource>-list.txt` + `scheduler/schedulingshard_*.yaml` | Scheduling shards: `schedulingshards.kai.scheduler` (3.0+) or `schedulingshards.engine.run.ai` (2.x) |
| `scheduler/topologies.kai.scheduler-list.txt` + `scheduler/topology_*.yaml` | Topologies, when the cluster serves them |

Where Run:AI 3.0 moved a resource to a `kai.*` API group, the 3.0 resource is
collected when the cluster serves it and the 2.x one otherwise. `<resource>`
in the file name is whichever was collected.

The `runai-public` ConfigMap is in `configmaps_runai.yaml` along with the rest of
the namespace, not in a file of its own.

#### `runai-backend` namespace

| File | Command |
|------|---------|
| `helm-values_runai-backend.yaml` | `helm -n runai-backend get values runai-backend` (credential keys redacted by default) |
| `helm-history_runai-backend.txt` | `helm -n runai-backend history runai-backend` |
| `helm-manifest_runai-backend.yaml` | `helm -n runai-backend get manifest runai-backend` (Secret data withheld by default) |
| `api-idp-settings.json` | IDP settings from the Run:AI API (requires `curl` + `jq`) |
| `api-clusters.json` | Clusters from the Run:AI API |
| `api-tenants.json` | Tenants from the Run:AI API |
| `api-k8s-settings.json` | K8s settings from the Run:AI API |
| `db-snapshot/` | Tenant and realm tables; present only with `--collect-db-snapshot` |

> API data is fetched from the Run:AI control plane using the admin username and
> `AUTH_SERVICE_URL` from the `runai-backend-tenants-manager` ConfigMap, plus the admin
> password from the `runai-backend-credentials` Secret (falling back to
> `runai-backend-tenants-manager` on older backends). If `curl`/`jq` are missing or the
> API call fails, a `*-error.txt` is written instead and the failure is noted in
> `collection-failures.txt`, which names the specific lookup that came up empty.

#### `knative-serving` namespace

| File | Command |
|------|---------|
| `knativeservings_knative-serving.yaml` | `kubectl -n knative-serving get knativeserving -o yaml` |
| `services.serving.knative.dev_knative-serving.yaml` | `kubectl -n knative-serving get services.serving.knative.dev -o yaml` |
| `revisions.serving.knative.dev_knative-serving.yaml` | `kubectl -n knative-serving get revisions.serving.knative.dev -o yaml` |
| `routes.serving.knative.dev_knative-serving.yaml` | `kubectl -n knative-serving get routes.serving.knative.dev -o yaml` |
| `configurations.serving.knative.dev_knative-serving.yaml` | `kubectl -n knative-serving get configurations.serving.knative.dev -o yaml` |
| `domainmappings.serving.knative.dev_knative-serving.yaml` | `kubectl -n knative-serving get domainmappings.serving.knative.dev -o yaml` |
| `mutatingwebhookconfigurations_knative.yaml` | Knative mutating webhook configurations (cluster-scoped, selected by name) |
| `validatingwebhookconfigurations_knative.yaml` | Knative validating webhook configurations (cluster-scoped, selected by name) |

The Knative CRs carry their API group in the filename because this folder also
holds the common object set: `services_knative-serving.yaml` is core `v1`
Services and `services.serving.knative.dev_knative-serving.yaml` is Knative's,
and the same pair exists for Routes on OpenShift.

#### `knative-operator` and `runai-reservation` namespaces

Nothing beyond the common object set.

#### `db-snapshot/` (with `--collect-db-snapshot`)

| File | Contents |
|------|----------|
| `tenants_manager.tenants.txt` | Tenant rows, one field per line, with the source database, row count and any withheld columns in the header |
| `identity_manager.realms.txt` | The identity manager's realm records |
| `keycloak.realm.txt` | Keycloak's own realms |
| `queries.sql` | The statements used, always written |
| `NOT-COLLECTED.txt` | Why the snapshot was skipped — written instead of the files above |

> **Security note:** Full Kubernetes Secret data is excluded by default (metadata
> only), including the Secret data in the rendered Helm manifest. Helm values are
> always collected; credential values (`password`, `clientSecret`, …) are replaced
> with `"<REDACTED>"`, while Secret references and key-name fields are kept. The
> database snapshot is opt-in, read-only, and excludes credential-looking columns.
> Use `--include-sensitive-data` for unredacted output.

---

## workload.sh

Collects and archives Run:AI workload diagnostics into a single timestamped archive.

The workload type and the CR architecture are detected from the cluster, so only the project and the workload name are needed. This matters from Run:AI 2.26 on, where the native per-type CRDs (`InteractiveWorkload`, `TrainingWorkload`, …) can be replaced by a single generic `WorkloadRunner` reconciled by the any-workload controller. The two shapes coexist on the same cluster — conversion is opt-in per workload type — and a converted Workspace and a converted Training workload have identical kinds at every level, so the type can no longer be inferred from the CR kind.

### Prerequisites

- `kubectl` installed and configured — or `oc` on OpenShift
- Access to Kubernetes cluster with Run:AI workloads

### Usage

```bash
chmod +x ./workload.sh
./workload.sh --project <PROJECT> --workload <WORKLOAD>
```

**Parameters:**

| Parameter | Description |
|-----------|-------------|
| `--project` | Run:AI project name (required) |
| `--workload` | Workload name (required) |

**Example:**

```bash
./workload.sh --project ml-team --workload bert-training
```

### Detection

The script resolves the project's namespace from `projects.kai.resources` (3.0+) or `projects.run.ai` (2.x), falling back to the `runai/queue` label, then probes for the workload in this order:

1. **`workloadrunners.run.ai`** — the 2.26+ architecture. Probed first because the native CRDs remain registered on 2.26 and still receive workloads whose type is not enabled for any-workload submission, so a single cluster can hold both shapes at once. The logical type is read from the embedded template's `workloadKind` label; the `WorkloadRunner`'s own labels only describe the wrapped GVK.
2. **The native workload CRDs** — `interactiveworkloads`, `trainingworkloads`, `distributedworkloads`, `inferenceworkloads`, `distributedinferenceworkloads`. Probed one at a time, because kubectl aborts an entire multi-kind `get` when a single type is unknown to the server.
3. **`externalworkloads.run.ai`** — a third-party resource (Deployment, StatefulSet, …) scheduled by Run:AI, matched on `spec.originalWorkloadName`.

Nothing in the detection path touches pods, so stopped and suspended workloads resolve correctly.

Child resources are then collected by walking owner references outward from the workload's UID. The tree is traversed by UID membership rather than down a single spine: on 2.26 the PVCs and personal-credential secrets hang off the `WorkloadRunner` while the networking resources hang off the `Job` one level below. Non-controller owner references are followed deliberately — 2.26 networking uses plain owner references, so filtering on `controller: true` would drop all of it.

### Output

Creates `<PROJECT>_<TYPE>_<WORKLOAD>_v<VERSION>_<TIMESTAMP>.tar.gz` containing a single folder:

```
<project>_<type>_<workload>_v<version>_<timestamp>/
├── detection.txt
├── workload/
├── pods/
└── namespace/
```

#### `detection.txt`

The detection result and the resource tree that drove collection: architecture, workload type, top-level CR, the template GVK a `WorkloadRunner` runs, whether the workload was converted from a native type, `workloadId`, root UID, and the owner-reference tree with non-controller references marked. For example:

```
architecture    : workloadrunner (WorkloadRunner / any-workload controller (2.26+))
workload type   : Workspace
top-level CR    : workloadrunners.run.ai/workspace-test
runs template   : batch/v1 Job
converted       : true

resource tree (by owner reference)
---------------------------------
  WorkloadRunner/workspace-test
    Job/workspace-test
      Pod/workspace-test-ldgs5
      Service/job-workspace-test-url   [owner ref, not controller]
      Ingress/job-workspace-test-url   [owner ref, not controller]
```

#### `workload/`

The top-level CR plus every resource discovered in its tree, one file per object named `<kind>_<name>.yaml`. Depending on the era and type this includes the `RunaiJob` or `batch/v1 Job`, kubeflow jobs, Knative Services/Configurations/Revisions, LeaderWorkerSets, NIMServices, Services, Ingresses, Routes, HTTPRoutes, ConfigMaps, PVCs and ComputeDomains. PodGroups are also collected by `workloadName` label, since the scheduler does not own them through the workload tree in every era.

Secrets found in the tree are captured as `secret_<name>_describe.txt` — `describe` lists the keys and their sizes without exporting the values, which keeps personal-credential tokens out of the archive.

#### `pods/`

Per pod, discovered from the resource tree unioned with a `run.ai/workload-id` label lookup:

- `<pod>.yaml` — manifest
- `<pod>_describe.txt` — describe output
- `<pod>_<container>.log` — logs for every container, including init containers
- `<pod>_<container>_previous.log` — pre-restart logs, only when the container has restarted
- `<pod>_<container>_nvidia-smi.txt` — only when the command succeeds in that container

#### `namespace/`

Surrounding context: `pod-list.txt`, `events.txt`, `configmaps.yaml`, `pvcs.yaml`, `services.yaml`, `ingresses.yaml`, and `routes.yaml` on OpenShift. Empty collections are skipped rather than written as an empty list.

**Features:**

- Resilient collection (continues on individual failures)
- No `jq` or `python` dependency
- Works unchanged across pre-2.26 and 2.26+ clusters, and on OpenShift via `oc`

---

## gpu.sh

Collects NVIDIA GPU Operator logs and cluster GPU information.

### Prerequisites

- `kubectl` with cluster access
- `helm` (optional, for values extraction)
- `jq` (optional, for Helm release detection)

### Usage

```bash
chmod +x ./gpu.sh
./gpu.sh                          # namespace detected from the cluster
./gpu.sh -n nvidia-gpu-operator   # or name it explicitly
```

| Option | Description |
|--------|-------------|
| `-n`, `--namespace <name>` | Namespace the GPU Operator is installed in. Detected from the cluster when omitted. Also settable via `GPU_OPERATOR_NAMESPACE`. |
| `-h`, `--help` | Show help and exit. |

### Namespace detection

The install namespace is not fixed — the Helm chart defaults to `gpu-operator`, the OpenShift/OLM bundle uses `nvidia-gpu-operator`, and either can be overridden at install time. The namespace is resolved before collection starts, in this order:

1. `-n/--namespace` or `GPU_OPERATOR_NAMESPACE`, if given. The namespace must exist or the script exits.
2. Pods and Deployments labelled `app.kubernetes.io/component=gpu-operator`, then `app=gpu-operator`, across all namespaces. Deployments are matched alongside pods so an operator scaled to zero or failing to schedule is still found.
3. A Deployment named `gpu-operator` in any namespace.
4. The namespace names the installers use — `gpu-operator`, `nvidia-gpu-operator`, `gpu-operator-resources` — probed one by one. This is the path taken when the credentials cannot list across all namespaces.

If the operator is found in more than one namespace, the first is used and a warning names the others so the run can be repeated with `-n`. The resolved namespace is recorded in `collection-summary.txt`.

### Output

Creates `gpu-operator-logs-<timestamp>.tar.gz` containing:

- Cluster and node information
- GPU Operator pod logs (current + previous)
- Pod descriptions
- ConfigMaps, DaemonSets, Secrets
- Helm values
- ClusterPolicies, NVIDIADrivers and NodeFeatures
- GPU-related events

Custom resources are requested by fully qualified name (`clusterpolicies.nvidia.com`), because `kubectl` resolves a bare plural to whichever API group sorts first — on a cluster running Kyverno, `clusterpolicies` returns Kyverno's objects instead of NVIDIA's. A CRD that is not installed is recorded as such, so an empty file is never mistaken for the operator having reported nothing.

---

## scheduler_snapshot.sh

Collects scheduler snapshots from all Run:AI scheduler deployments in the `runai` namespace. For each deployment, calls the `/get-snapshot` endpoint and saves the response.

### Usage

```bash
chmod +x ./scheduler_snapshot.sh
./scheduler_snapshot.sh
```

Optional: set `RUNAI_NAMESPACE` to use a different namespace (default: `runai`).

The scheduler is reached over a `kubectl port-forward`. The local end of that forward is a free port picked at runtime, so it does not collide with a service already bound to the scheduler's own port on the collecting host — BCM nodes, for instance, run `cmdaemon` on 8081. Set `RUNAI_SNAPSHOT_LOCAL_PORT` to pin a specific local port instead.

### What the snapshot contains

- **config** – Scheduler actions and plugin tiers
- **schedulerParams** – RunAI params (partition, fairness, schedule period, etc.)
- **rawObjects** – Cluster state the scheduler uses: pods, nodes, queues, podGroups, bindRequests, priorityClasses, configMaps, PVCs, storageClasses, csiDrivers, etc.

### Output

One gzip file per scheduler deployment: `<deployment-name>-snapshot.gzip` (e.g. `runai-scheduler-default-snapshot.gzip`).

---

## Contributing

This project is currently not accepting contributions.

## License

This project is licensed under the [Apache License 2.0](../LICENSE).

Copyright 2025-2026 NVIDIA CORPORATION & AFFILIATES. See [NOTICE](../NOTICE) for third-party attributions.
