# Changelog

All notable changes to NVEX Log Collectors will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- Renamed the collection to NVEX Log Collectors. The Run:AI collectors and
  their documentation live under `runai/`.
- Consolidated `VERSION`, `CHANGELOG.md`, and `SECURITY.md` at the repository
  root. The repository carries a single version, previously the Run:AI
  component version.

## [1.3.0] - 2026-12-22

### Added

- **cluster.sh** – Jobs and CronJobs are collected for every namespace. The
  reconciler and migration Jobs the control plane runs leave no Deployment
  behind, so a Job that never completed was invisible in the archive and had to
  be requested from the customer by name.
- **cluster.sh** – `helm history` and `helm get manifest` are collected
  alongside the values for each release. The history dates the revision that
  changed behaviour and the manifest is what the release actually sent to the
  API, which is what a live object has to be compared against to tell a chart
  change from a manual edit. Both were requested by hand during a control-plane
  case. Secret data in the manifest is withheld by default, key names kept, the
  same as elsewhere.
- **cluster.sh** – A `*.patterns.txt` summary is written beside any container
  log of 500 lines or more: the distinct messages it contains, with counts,
  shares, first-seen and last-seen timestamps, and the first occurrence of the
  most frequent ones verbatim. Its header states the window the file actually
  covers. Reported from a case where a 19 MB identity-manager log was a single
  warning repeated end to end: the node had rotated everything else away, the
  file held five minutes and no startup sequence, and nothing in it said so.
  Logs where one pattern accounts for 80% or more of the lines are listed under
  "Flooded container logs" in `collection-summary.txt`.
- **cluster.sh** – `--log-since <duration>` bounds container log collection
  when a flooding container makes a full collection impractical. Logs are still
  collected in full by default, since a window narrowed at collection time
  cannot be widened afterwards, and previous (pre-restart) logs always are.
- **cluster.sh** – `collection-summary.txt` records the event horizon per
  namespace: how many events were retained and the timestamp of the oldest. The
  same note is appended to each `events_<namespace>.txt`. A file holding two
  events because the API server aged the rest out (one hour by default on
  Kubernetes, three on OpenShift) is indistinguishable from a quiet namespace
  otherwise, and the difference cannot be recovered after collection.
- **cluster.sh** – `--collect-db-snapshot` takes a read-only snapshot of
  `tenants_manager.tenants`, `identity_manager.realms` and `keycloak.realm`.
  When those three disagree the symptom appears in the UI and the API while
  every Kubernetes object looks healthy, so nothing else in the archive shows
  it; the query was the evidence that identified the root cause of a
  control-plane case and had to be requested from the customer. The statements
  run inside the backend Postgres pod in a session the server holds read-only,
  and credential-looking columns are excluded unless `--include-sensitive-data`
  is also given. Credentials are resolved inside the container, where the chart
  puts them — the Bitnami PostgreSQL the backend ships mounts the password as a
  file and passes `POSTGRES_PASSWORD_FILE` rather than exporting the value — so
  the password is not read out of the pod; the superuser is preferred because
  the three schemas are owned by different roles and a role that cannot read
  one of them reports it as absent. `db-snapshot/queries.sql` is written either
  way, so an external or unreachable database leaves the SQL ready to hand
  over.

### Changed

- **cluster.sh** – Every namespace is now collected with the same object set:
  pod listings and manifests, ConfigMaps, Secret metadata, Services,
  Deployments, StatefulSets, DaemonSets, Jobs, CronJobs, PVCs, bound PVs, and
  Ingresses or Routes.
  Previously `runai-reservation` was the only namespace with workload objects,
  Services and PVCs, and `runai-backend` had none of them — so a bundle from a
  control-plane case could not show the live Postgres StatefulSet at all.
  Namespace-specific resources are added on top of this set rather than in
  place of it.
- **cluster.sh** – Deployments and StatefulSets are collected with
  `--show-managed-fields`. The field manager on `spec.replicas` is often the
  only record that a workload was scaled by hand rather than by its operator. A
  client too old for the flag is detected at startup and the objects are
  collected without it.
- **cluster.sh** – PVCs are collected as YAML and the PVs they are bound to are
  collected alongside them, so `creationTimestamp` is preserved. An AGE column
  has to be back-computed against a "now" the reader of the archive does not
  have.
- **cluster.sh** – Workload kinds, Ingresses and Routes are requested by fully
  qualified name (`deployments.apps`, `jobs.batch`,
  `routes.route.openshift.io`, `ingresses.networking.k8s.io`). A bare plural
  resolves to whichever API group sorts first: now that every namespace is
  collected uniformly, `routes` in `knative-serving` would return
  `serving.knative.dev` rather than OpenShift's, and clusters running Volcano
  or Kruise register `jobs` and `statefulsets` of their own.
- **cluster.sh** – Pod manifests are collected as `pods_<namespace>.yaml` in
  addition to the `describe` output. `describe` renders the state a pod is in
  but drops the resource requests, volume definitions, node selectors and
  tolerations that explain how it got there.
- **cluster.sh** – `pvs_<namespace>.yaml` is written even when the namespace has
  no bound claims, stating so, instead of being left out. It was the only
  collection that could be absent on success, which is indistinguishable from
  one that failed.
- **cluster.sh** – Collected filenames follow one stated convention, documented
  under "Filename convention" in the README: underscores separate the fields of
  a name, hyphens separate words inside a field, and a resource name is plural
  when the file holds a collection and singular when it holds one object. The
  names that did not follow it were renamed:

  | Before | After |
  |--------|-------|
  | `ingress_<namespace>.yaml` | `ingresses_<namespace>.yaml` |
  | `script.log` | `collection-failures.txt` |
  | `helm_charts_list.txt` | `helm-releases-list.txt` |
  | `<resource>_list.txt` (scheduler) | `<resource>-list.txt` |
  | `knative-services.yaml` | `services.serving.knative.dev_knative-serving.yaml` |
  | `knative-revisions.yaml` | `revisions.serving.knative.dev_knative-serving.yaml` |
  | `knative-routes.yaml` | `routes.serving.knative.dev_knative-serving.yaml` |
  | `knative-configurations.yaml` | `configurations.serving.knative.dev_knative-serving.yaml` |
  | `knative-domainmappings.yaml` | `domainmappings.serving.knative.dev_knative-serving.yaml` |
  | `mutatingwebhooks_knative.yaml` | `mutatingwebhookconfigurations_knative.yaml` |
  | `validatingwebhooks_knative.yaml` | `validatingwebhookconfigurations_knative.yaml` |
  | `runaiconfig.yaml` | `runaiconfigs_runai.yaml` |
  | `engine-config.yaml` | `configs.engine.run.ai_runai.yaml` |
  | `idp-settings.json` | `api-idp-settings.json` |
  | `clusters.json` | `api-clusters.json` |
  | `tenants.json` | `api-tenants.json` |
  | `k8s-settings.json` | `api-k8s-settings.json` |

  The Knative CRs are qualified by API group because the common object set puts
  core Services and OpenShift Routes in the same folder, where
  `knative-services.yaml` beside `services_knative-serving.yaml` invites reading
  one for the other. `helm ls` lists releases, not charts. `script.log` named
  the producer rather than the contents, and `collection-failures.txt` pairs
  with the `collection-summary.txt` at the root of the archive. The four Run:AI
  API responses are the only files in the archive that do not come from
  `kubectl`, `helm` or `psql`, and an `api-` prefix says so and groups them
  together in a directory listing.
- **cluster.sh** – The `KnativeServing`, `RunaiConfig` and engine `Config` CRs
  are collected as every object of their kind in the namespace rather than the
  one expected name. A cluster whose object is named something else now appears
  in the file instead of as a failed lookup, and the KnativeServing failure path
  no longer leaves an empty `knativeserving.yaml` beside its
  `knativeserving_all.yaml` fallback.
- **cluster.sh** – When control-plane API collection is skipped, the warning
  names the specific lookup that came up empty (admin username, auth service
  URL, or password) instead of reporting all three together.
- **scheduler_snapshot.sh** – The script waits for the forward to report itself
  ready rather than sleeping a fixed two seconds, and a forward that never comes
  up is reported with kubectl's own error instead of appearing as a `curl`
  failure against someone else's service.

### Removed

- **cluster.sh** – `cm_runai-public.yaml`. Now that every namespace has its
  ConfigMaps collected, the file was a second copy of an object already in
  `configmaps_runai.yaml` — the only object in the archive collected twice.

### Fixed

- **cluster.sh** – Scheduler resources and the scheduler config were missing
  from archives taken on Run:AI 3.0, which moved projects, departments and node
  pools to `kai.resources` and replaced `configs.engine.run.ai` with
  `configs.kai.scheduler`. Projects, departments and the engine config failed
  with `the server doesn't have a resource type`, and node pools failed
  silently: 3.0 still installs the `nodepools.run.ai` CRD but leaves it empty,
  so the step reported success with no node pools collected. The 3.0 resources
  are now collected when served, the 2.x ones otherwise. Scheduling shards
  (`schedulingshards.kai.scheduler`, or `schedulingshards.engine.run.ai` on 2.x)
  and topologies are collected too. Verified on 2.26.77 and 3.0.21.
- **workload.sh** – The project namespace is resolved from
  `projects.kai.resources` on Run:AI 3.0. It previously resolved only through
  the `runai/queue` namespace label fallback there.
- **cluster.sh** – Control-plane API collection was skipped on current Run:AI
  self-hosted backends, so `idp-settings.json`, `clusters.json`, `tenants.json`,
  and `k8s-settings.json` were never written. The admin password was read from
  the `runai-backend-tenants-manager` Secret, which on these versions holds only
  `DB_USER`; the empty password failed the credential guard and the run reported
  `Could not retrieve RunAI credentials or control plane URL` and moved on. The
  archive was otherwise complete and the run exited as a success, so an
  SSO-integrated environment looked like one with no IDP configured. The
  password is now resolved from `runai-backend-credentials` (keys
  `ADMIN_PASSWORD` then `admin-password`), falling back to
  `runai-backend-tenants-manager` for older backends.
- **scheduler_snapshot.sh** – Collection failed on any host already listening on
  8081, because the port-forward asked for the scheduler's port number on the
  local end too. Reported from BCM clusters, where `cmdaemon` holds 8081 on every
  node: `kubectl port-forward` exited with `bind: address already in use`, `curl`
  then reached whatever else owned the port, and the run still reported
  `Done. Collected 1 snapshot(s).` and exited as a success without writing a
  snapshot. The local end is now an ephemeral port that kubectl picks and the
  script reads back from its output, so it cannot collide. Set
  `RUNAI_SNAPSHOT_LOCAL_PORT` to pin it where a fixed port is required.
- **scheduler_snapshot.sh** – A run that collected nothing finished with
  `Done. Collected 1 snapshot(s).` and exited as a success. The closing count was
  the number of scheduler deployments found, not the number of snapshots written,
  so the port-forward failure above looked like a completed collection and the
  missing snapshot was only noticed once the bundle reached support. The count is
  now the snapshots actually saved, reported as `Collected N of M`, and a run that
  fails to collect any of them names how many and exits non-zero. A snapshot
  `curl` left half-written is deleted rather than kept as a truncated archive.

## [1.2.1] - 2026-09-06

### Fixed

- **cluster.sh** – Collection wrote each namespace into a folder named after the
  namespace in the current working directory, so a file or directory that
  already carried one of those names took its place. Reported from the field
  with a `runai` CLI binary sitting in the directory the script was run from:
  `mkdir -p ./runai` failed against the existing file, every write into
  `./runai/...` failed after it, and `tar` archived the binary in place of the
  logs — the summary still reported the namespace as collected (56 pods) and the
  run still exited as a success. The cleanup step then deleted the binary. Each
  run now collects into its own directory, named after the archive and created
  by the script, and only that directory is archived and removed. A run that
  cannot create it stops instead of producing an archive of nothing.
- **cluster.sh** – A failed `tar` was not detected, and cleanup deleted the
  collected logs regardless. The logs are now kept and the run exits non-zero.

### Changed

- **cluster.sh** – The archive unpacks into a single top-level folder rather
  than scattering namespace folders into the current directory. This is the
  layout the README already described.

## [1.2.0] - 2026-09-02

### Changed

- **gpu.sh** – The GPU Operator namespace is detected from the cluster instead of
  being hardcoded to `gpu-operator`, which collected nothing on installs that use
  another name (the OpenShift/OLM bundle uses `nvidia-gpu-operator`). Detection
  matches the operator's own labels on pods and Deployments, then a Deployment
  named `gpu-operator`, then the namespace names the installers use — the last
  step covering credentials that cannot list across all namespaces. `-n/--namespace`
  and `GPU_OPERATOR_NAMESPACE` override detection, and the resolved namespace is
  recorded in `collection-summary.txt`.
- **gpu.sh** – Helm values are read from the release whose chart is the GPU
  Operator rather than the first release in the namespace, so a namespace hosting
  more than one release no longer yields the wrong values.

### Added

- **gpu.sh** – `nvidiadrivers.yaml`, the NVIDIADriver CRs used by installs that
  manage the driver through its own resource rather than the ClusterPolicy.

### Fixed

- **gpu.sh** – `clusterpolicies.yaml` could contain Kyverno's ClusterPolicy
  objects instead of NVIDIA's. `kubectl` resolves a bare plural to whichever API
  group sorts first, and `kyverno.io` precedes `nvidia.com`, so a cluster running
  both silently returned the wrong resource. ClusterPolicy is now requested as
  `clusterpolicies.nvidia.com`. A CRD that is not installed is recorded as such,
  so an empty collection can no longer be mistaken for the operator reporting
  nothing.
- **gpu.sh** – `nodefeatures.yaml` was always empty. NodeFeature is namespaced
  and no namespace was passed, so the collection ran against whichever namespace
  the kubeconfig pointed at and returned an empty list with a success exit code.
  Every namespace is now searched, and the API group is resolved from discovery
  because it has changed between NFD releases.
- **gpu.sh**, **cluster.sh** – Every cluster with `oc` installed locally was
  reported as OpenShift. `oc api-resources --api-group=<group>` exits 0 and prints
  only a header for a group the server does not serve, so testing its exit code
  detected the local binary rather than the cluster. Both scripts now test the
  command's output, matching the check `workload.sh` already used; cluster-type
  detection and CLI selection are also separated, so an OpenShift cluster reached
  with only `kubectl` installed is still identified as OpenShift.

## [1.1.1] - 2026-07-26

### Security

- **cluster.sh** – Kubernetes Secret values are excluded from archives by
  default (metadata remains). Helm values are always collected; credential-looking
  keys (`password`, `token`, `clientSecret`, …) are replaced with `"<REDACTED>"`.
  Secret *references* and key-name fields (`existingSecret`, `extraEnvVarsSecret`,
  `passwordKey`, `adminPasswordKey`, …) are left intact. `--include-sensitive-data`
  opts into full Secret data and unredacted Helm values.
- **workload.sh** – Project and workload arguments are validated before they are
  used to construct local output paths.

## [1.1.0] - 2026-07-26

### Changed

- **workload.sh** – `--project` and `--workload` are now the only arguments. `--type` has been removed.
  - The workload type is detected from the cluster instead of being supplied by the caller.
  - The CR architecture is detected: native Run:AI workload CRDs, the `WorkloadRunner` introduced in 2.26 for the any-workload controller, or an `ExternalWorkload` wrapping a third-party resource. Both shapes can coexist on a 2.26 cluster, so `workloadrunners.run.ai` is probed before the native CRDs.
  - Child resources are discovered by walking owner references from the workload's UID rather than assuming a fixed layout, which covers the 2.26 relocation of networking resources under the `Job` and the replacement of `RunaiJob` with a `batch/v1 Job`.
  - Output is now a single folder inside the archive (`detection.txt`, `workload/`, `pods/`, `namespace/`) and includes a detection report with the resolved type, architecture and resource tree.
  - Secrets in the workload tree are captured with `describe` so credential values stay out of the archive.
  - Added namespace events and previous-instance container logs; dropped the `jq` dependency.
  - Every resource fetch retries once, so a transient API error no longer drops a resource from an archive that still looks complete.
  - Container logs are kept even when empty: a running container that has never logged is a real signal, and a missing file cannot be told apart from a failed collection.

## [1.0.0] - 2025-04-28

Initial versioned release of the Run:AI Log Collector.

### Included

- **cluster.sh** – Cluster-wide log collection from Run:AI namespaces, scheduler resources, and optional backend API data
- **workload.sh** (v2.5.1) – Per-workload diagnostics with OpenShift support and external workload types
- **gpu.sh** (v1.1.0) – GPU Operator log and configuration collection
- **scheduler_snapshot.sh** – Scheduler debug snapshot collection via port-forward
