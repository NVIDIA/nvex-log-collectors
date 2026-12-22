# NVEX Log Collectors

A collection of diagnostic scripts maintained by the NVEX team for support and troubleshooting. The scripts run in the user's environment with the user's existing credentials and generate local diagnostic archives.

## Version

The current version is **1.3.0**, recorded in [VERSION](VERSION). See the [changelog](CHANGELOG.md) for change history.

## Collectors

| Component | Documentation |
| --- | --- |
| Run:AI, Kubernetes, and GPU diagnostics | [Run:AI Log Collector](runai/README.md) |

The Run:AI scripts and documentation are under `runai/`. Additional collectors can be added in separate component directories.

## Getting started

Review the [Run:AI prerequisites and usage instructions](runai/README.md), then run the required collector from its directory. For example:

```bash
cd runai
bash cluster.sh
```

Diagnostic archives may contain confidential information. Review their contents before sharing, and consult the [security policy](SECURITY.md).

## Security

See the [security policy](SECURITY.md) for private vulnerability reporting, diagnostic-data handling, and Run:AI threat model guidance.

## Contributing

This project is currently not accepting contributions.

## License

See [LICENSE](LICENSE) and [NOTICE](NOTICE).
