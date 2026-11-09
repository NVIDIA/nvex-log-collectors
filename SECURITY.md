# Security Policy: NVEX Log Collectors

This policy applies to all diagnostic collectors in this repository.

## Reporting a vulnerability

Do not disclose potential vulnerabilities, credentials, or customer diagnostic data in public issues, pull requests, merge requests, or discussions.

Report potential vulnerabilities through the [NVIDIA Vulnerability Disclosure Program](https://www.nvidia.com/en-us/security/report-vulnerability/) or email [psirt@nvidia.com](mailto:psirt@nvidia.com). For email reports, use the [NVIDIA public PGP key](https://www.nvidia.com/en-us/security/pgp-key/) to encrypt the report, as requested in NVIDIA's reporting guidance.

Include the project name, collection version or commit, affected component and script, component version if known, reproduction instructions, and potential impact. Use sanitized examples rather than live credentials or customer data.

## Handling diagnostic data

Collectors run using the operator's existing environment and permissions. Diagnostic output may contain confidential or personal information even when credential redaction is enabled.

- Collect only the data needed for the support case.
- Use an appropriately restricted environment and access credentials.
- Review archives before sharing them through approved support channels.
- Keep credentials and generated diagnostic archives out of source control.

## Component-specific guidance

- [Run:AI security context and operational guidance](runai/SECURITY.md)
