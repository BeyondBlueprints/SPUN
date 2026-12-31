# Security Policy

## Reporting a vulnerability

If you identify a security vulnerability in SPUN, please report it privately through GitHub.

1. Navigate to the **Security** tab.
2. Select **Report a vulnerability**.
3. Provide a description of the vulnerability, its potential impact and steps to reproduce it.

Do not disclose vulnerabilities through public issues, discussions or pull requests.

Never include credentials, access tokens, subscription IDs or confidential environment information in your report.

## Security scope

Security concerns may include:

- Unauthorised execution of maintenance activities.
- Exposure of credentials or sensitive configuration.
- Bypassing approvals or maintenance windows.
- Tampering with deployment artifacts or Test evidence.
- Unintended access to Azure or Kubernetes resources.
- Vulnerabilities in third-party dependencies.

## Deployment responsibilities

SPUN performs privileged maintenance operations against Azure Kubernetes Service. Organisations adopting SPUN are responsible for:

- Reviewing and validating the source code before deployment.
- Applying least-privilege permissions to service connections.
- Protecting pipeline configuration, deployment agents and artifacts.
- Configuring appropriate approvals and maintenance windows.
- Keeping credentials and environment-specific information outside public repositories.
- Validating the solution in a non-production environment before Production use.

## Security updates

Security fixes will be published through this repository. Users are responsible for reviewing and adopting applicable updates.

## Project status

SPUN is published as a proof of concept for educational and reference purposes. It has not undergone an independent security audit.
