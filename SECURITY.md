# Security Policy: NVEX Log Collectors

This policy applies to all diagnostic collectors in this repository.

## Reporting a Vulnerability

If you discover a potential security vulnerability, please **do not open a public issue, pull request, merge request, or discussion thread**, and do not include credentials or customer diagnostic data in any public channel. Public reports can expose affected users before NVIDIA has validated and remediated the issue.

Report potential vulnerabilities through one of these private channels:

- **NVIDIA Vulnerability Disclosure Program** (preferred): https://www.nvidia.com/en-us/security/report-vulnerability/
- **Email**: [psirt@nvidia.com](mailto:psirt@nvidia.com)
  - We encourage encrypted email using the [NVIDIA public PGP key](https://www.nvidia.com/en-us/security/pgp-key/)
- **GitHub/GitLab Private Vulnerability Reporting**: use this repository's **Security** tab and select **Report a vulnerability** when available

Please include the following information, using sanitized examples rather than live credentials or customer data:

- Project name: NVEX Log Collectors
- Version, branch, or commit affected
- Affected script or component, such as `cluster.sh`, `workload.sh`, `gpu.sh`, or `scheduler_snapshot.sh`
- Type of vulnerability, such as credential disclosure, command injection, unsafe archive generation, over-collection of sensitive data, or privilege misuse
- Step-by-step reproduction instructions
- Proof-of-concept code or command sequence, if available
- Expected and actual behavior
- Impact assessment, including whether Kubernetes Secrets, tokens, logs, tenant data, scheduler state, workload manifests, or control-plane API data can be exposed

Detailed reports help NVIDIA evaluate and address issues faster. NVIDIA PSIRT will acknowledge receipt, validate severity, coordinate remediation with maintainers, and publish security bulletins or other advisories as appropriate.

## Handling Diagnostic Data

Collectors run using the operator's existing environment and permissions. Diagnostic output may contain confidential or personal information even when credential redaction is enabled.

- Collect only the data needed for the support case.
- Use an appropriately restricted environment and access credentials.
- Review archives before sharing them through approved support channels.
- Keep credentials and generated diagnostic archives out of source control.

## Run:AI Log Collector

### Security Architecture & Context

Run:AI Log Collector is a set of Bash-based diagnostic utilities for Run:AI and Kubernetes environments, located under `runai/`. It contains four primary scripts:

- `cluster.sh` collects cluster-wide diagnostics from Run:AI namespaces, Knative namespaces, scheduler resources, Helm values, Kubernetes metadata, events, logs, and selected Run:AI control-plane API data.
- `workload.sh` collects diagnostics for a specific Run:AI workload by resolving the project namespace, detecting the workload CRD architecture, walking child resources, collecting pod logs, and archiving workload and namespace context.
- `gpu.sh` collects NVIDIA GPU Operator logs, GPU node data, ClusterPolicy and NodeFeature resources, ConfigMaps, Secret metadata, DaemonSets, events, and Helm values.
- `scheduler_snapshot.sh` discovers Run:AI scheduler deployments, starts a local `kubectl port-forward`, calls each scheduler's `/get-snapshot` endpoint with `curl`, and stores compressed scheduler snapshots.

This software operates at the **CLI tool / diagnostic automation** level. Its primary security responsibility is to collect troubleshooting data without unintentionally disclosing credentials, Kubernetes Secret values, personal credentials, tenant information, cluster topology, scheduler state, control-plane configuration, or other sensitive operational data.

**Repository Exposure Classification:** Internal.
Basis: origin remote is `gitlab-master.nvidia.com`, an internal/self-managed GitLab host; full internal detail is permitted.

**Service Exposure Classification:** Internal-Sensitive (medium confidence, inferred/unconfirmed).
Basis: internal diagnostic tooling for Run:AI and Kubernetes environments; handles cluster-admin context, logs, Helm values, Secret metadata, optional Secret values, bearer tokens, tenant/control-plane API data, scheduler snapshots, and GPU Operator configuration; no internet-facing service is implemented by this repository.

Key security boundaries and interfaces:

- **Operator workstation boundary:** Scripts run locally with the operator's shell privileges and inherit access to local tools, environment, kubeconfig, and filesystem permissions.
- **Kubernetes API boundary:** `cluster.sh`, `workload.sh`, `gpu.sh`, and `scheduler_snapshot.sh` issue `kubectl` or `oc` commands against the currently configured cluster. The scripts rely on existing Kubernetes RBAC and kubeconfig authentication.
- **Run:AI control-plane boundary:** `cluster.sh` reads admin credentials from the `runai-backend-tenants-manager` ConfigMap/Secret and exchanges them for a bearer token with `curl` to collect IDP, cluster, tenant, and Kubernetes settings.
- **Control-plane database boundary:** `cluster.sh --collect-db-snapshot` execs into the backend Postgres pod and runs `SELECT`s against `tenants_manager.tenants`, `identity_manager.realms`, and `keycloak.realm`. This is application data rather than Kubernetes object data, which is why it is opt-in. The session is held to `default_transaction_read_only=on` by the server. Credentials are resolved inside the container — from the password file the chart mounts (`POSTGRES_PASSWORD_FILE`, `POSTGRES_POSTGRES_PASSWORD_FILE`) or its environment — so the password is not read out of the pod at all; a password resolved outside the pod from the referenced Secret is used only as a fallback and is piped to `psql` over stdin rather than passed as a command argument. Columns whose names look like credentials are excluded from the projection unless `--include-sensitive-data` is also given.
- **Archive boundary:** The scripts write diagnostic files locally and package them into `.tar.gz` archives. Those archives are intended for troubleshooting and may contain sensitive operational data even when Secret values are withheld.
- **Sensitive-data opt-in boundary:** `cluster.sh` excludes Kubernetes Secret values by default, withholds the Secret data in the rendered Helm manifest (`helm get manifest`) while keeping key names, and redacts credential-looking Helm values. The `--include-sensitive-data` flag changes this behavior and writes full Secret data, unredacted Helm values, the unredacted rendered manifest, and credential-looking database columns into the archive.
- **Scheduler debug boundary:** `scheduler_snapshot.sh` uses `kubectl port-forward` to access scheduler debug snapshots over a local port forwarded to the scheduler's port 8081; the snapshot contains scheduler parameters and raw cluster objects used by scheduling decisions.
- **Input boundary:** `workload.sh` validates `--project` and `--workload` before using them in local paths and Kubernetes lookups. `cluster.sh`, `gpu.sh`, and `scheduler_snapshot.sh` primarily derive names from Kubernetes resources and local command output.

#### Threat Model

The following scenarios represent the primary security concerns for this collector:

1. **Sensitive Kubernetes Data Disclosure Through Diagnostic Archives:** `cluster.sh`, `workload.sh`, and `gpu.sh` collect pod logs, pod descriptions, ConfigMaps, events, Helm values and rendered Helm manifests, workload manifests, Jobs and CronJobs, PVCs and the PersistentVolumes they bind, ingress/route data, scheduler resources, and Secret metadata. If generated archives are shared broadly or stored without controls, they can disclose cluster topology, image names, namespaces, workload names, tenant information, operational errors, configuration values, storage backends and their server addresses, and references to Secrets. `cluster.sh --include-sensitive-data` further includes full Kubernetes Secret manifests, unredacted Helm values, and the rendered manifest with Secret data intact.

2. **Control-Plane Tenant and Realm Data Disclosure:** `cluster.sh --collect-db-snapshot` reads rows out of the control-plane database and writes them into the archive. Even with credential-looking columns withheld, the output describes tenant identities, realm names, and identity-provider configuration. The flag is opt-in for this reason, and the resulting `db-snapshot/` directory should be reviewed before an archive leaves the immediate debugging workflow.

3. **Credential Exposure During Run:AI Control-Plane API Collection:** `cluster.sh` reads `ADMIN_USERNAME`, decodes `ADMIN_PASSWORD` from the `runai-backend-tenants-manager` Secret, requests a bearer token from `$RUNAI_CTRL_PLANE/api/v1/token`, and uses that token for IDP, cluster, tenant, and Kubernetes settings requests. A bug, shell tracing, process inspection, terminal capture, or archive/log change around this code path could expose admin credentials or bearer tokens.

4. **Over-Collection of Scheduler and Workload State:** `scheduler_snapshot.sh` saves `/get-snapshot` output from every Run:AI scheduler deployment, and `workload.sh` walks owner references and labels to collect workload children such as Jobs, Services, Ingresses, Routes, HTTPRoutes, Knative resources, PVCs, ConfigMaps, and Secret descriptions. These outputs can reveal scheduling policy, queue structure, priority classes, tenant/workload relationships, network exposure, and operational state beyond what a support case may require.

5. **Command and Path Injection From Cluster-Derived Names:** Several scripts use names returned by Kubernetes or Helm in output filenames and command arguments. `workload.sh` validates user-supplied `--project` and `--workload`, but `cluster.sh`, `gpu.sh`, and `scheduler_snapshot.sh` also process pod names, container names, release names, scheduler deployment names, and namespace names derived from the cluster. Kubernetes naming constraints reduce but do not eliminate risk from unusual resource names, shell word splitting, pathname expansion, or archive path manipulation if future code adds less constrained inputs.

6. **Unsafe Local Archive Handling:** The scripts create local directories and archives, then remove temporary directories. `gpu.sh` asks interactively whether to remove the uncompressed directory, while `cluster.sh` and `workload.sh` clean up collected directories automatically after archiving. If the scripts are run from a shared or untrusted working directory, archive names, generated files, symlinks, or concurrent local filesystem changes could lead to data exposure or unintended file operations.

7. **Privilege Amplification Through Operator Context:** The scripts do not implement their own authorization. They perform whatever `kubectl`, `oc`, `helm`, and `curl` operations are allowed by the operator's current environment. Running these scripts with cluster-admin credentials allows broad collection across Run:AI, Knative, GPU Operator, scheduler, and workload resources; compromise of the script execution environment can therefore expose privileged cluster data.

8. **Unprotected Local Scheduler Snapshot Access During Port-Forward:** `scheduler_snapshot.sh` forwards each scheduler deployment to a local port on `127.0.0.1` and calls `/get-snapshot`. While intended to be local and short-lived, the forwarded endpoint temporarily exposes scheduler debug data to processes that can reach the local port on the operator workstation.

#### Critical Security Assumptions

- **Trusted operator environment:** The scripts assume the operator workstation, shell history configuration, terminal, process table visibility, and current working directory are trusted while collection is running.
- **Kubernetes RBAC enforces authorization:** The scripts assume Kubernetes, OpenShift, and Helm permissions correctly restrict what the current kubeconfig can read. The scripts do not add a separate authorization layer.
- **Collected archives are handled as sensitive artifacts:** Even default-mode archives may contain logs, metadata, object names, URLs, tenant data, scheduler state, and Secret references. Operators are expected to review archives before sharing and store/transmit them through approved channels.
- **Default redaction is not a complete data-loss-prevention mechanism:** `cluster.sh` redacts credential-looking Helm value keys and withholds Secret values by default, but application logs, ConfigMaps, pod descriptions, events, and custom resources may still contain sensitive values if workloads or charts place secrets outside Kubernetes Secret data fields.
- **`--include-sensitive-data` is restricted to approved workflows:** Full Secret data, unredacted Helm values and rendered manifests, and credential-looking database columns collected by `cluster.sh --include-sensitive-data` are assumed to be used only when necessary, with explicit review before transfer.
- **Database collection is deliberate and read-only:** `--collect-db-snapshot` is assumed to be chosen for a case that needs tenant or realm state. Read-only enforcement relies on the Postgres server honoring `default_transaction_read_only`; the script issues no statement that writes.
- **Cluster resource names are mostly constrained by Kubernetes:** The scripts rely on Kubernetes object naming rules for many cluster-derived filenames and command arguments. Future additions that consume less constrained annotations, labels, or arbitrary file paths must validate or quote those values carefully.
- **External command behavior is trusted:** The scripts assume installed `kubectl`, `oc`, `helm`, `curl`, `jq`, `tar`, `awk`, `sed`, `grep`, `base64`, and shell builtins are authentic and not replaced by malicious binaries in `PATH`.
- **Localhost port-forward access is local and temporary:** `scheduler_snapshot.sh` assumes the forwarded scheduler endpoint on its local port is reachable only by trusted local processes during the short collection window.
- **No network service is exposed by this collector:** The collector contains CLI scripts, not a long-running service. Network access occurs through Kubernetes APIs, Helm, Run:AI control-plane API calls, and temporary local port-forwarding.
- **Callers select the correct scope:** The scripts assume operators intentionally choose the cluster, project, workload, namespace, and collection mode appropriate for the support case, and avoid collecting unrelated tenant or workload data where possible.

### Dependency Security

Run:AI Log Collector does not use a package manager manifest or vendored third-party libraries. Its runtime dependencies are external command-line tools and platform APIs:

- Bash
- `kubectl` or `oc`
- `helm`
- `curl`
- `jq` for selected JSON parsing in `cluster.sh` and `gpu.sh`
- `psql`, inside the backend Postgres container, for `cluster.sh --collect-db-snapshot`
- Standard Unix utilities such as `tar`, `awk`, `sed`, `sort`, `grep`, `base64`, `du`, `ls`, and `date`

Operators should install these dependencies from approved sources and keep them patched. The scripts inherit the behavior, authentication context, and security posture of those tools.

### Deployment and Operational Guidance

- Run the scripts from a trusted local directory with restrictive filesystem permissions.
- Use the least-privileged kubeconfig that can collect the data required for the support case.
- Prefer default collection mode in `cluster.sh`; use `--include-sensitive-data` and `--collect-db-snapshot` only when specifically required, and review `db-snapshot/` before sharing an archive that contains it.
- Treat all generated `.tar.gz`, `.gzip`, `.yaml`, `.json`, `.txt`, and log files as sensitive support artifacts.
- Review archives before sending them outside the immediate debugging workflow.
- Avoid enabling shell tracing (`set -x`) or terminal recording while collecting control-plane API data.
- Remove local archives when no longer needed according to the applicable data-retention policy.
- Do not run these scripts from untrusted automation or shared workstations where other users can observe local files, process arguments, terminal output, or forwarded ports.
