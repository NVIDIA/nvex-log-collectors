# NMC Log Collection

A collection of diagnostic scripts maintained by the NVEX NMC team for support and troubleshooting. The scripts run in the user's environment with the user's existing credentials and generate local diagnostic archives.

## Collectors

| Component | Documentation |
| --- | --- |
| Run:AI, Kubernetes, and GPU diagnostics | [Run:AI Log Collector](runai/README.md) |

The Run:AI scripts, component version, changelog, and security documentation are under `runai/`. Additional collectors can be added in separate component directories.

## Getting started

Review the [Run:AI prerequisites and usage instructions](runai/README.md), then run the required collector from its directory. For example:

```bash
cd runai
bash cluster.sh
```

Diagnostic archives may contain confidential information. Review their contents before sharing, and consult the [Run:AI security documentation](runai/SECURITY.md).

## License

See [LICENSE](LICENSE) and [NOTICE](NOTICE).
