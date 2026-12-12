# Machine Accounts

Bitwarden's Secrets Manager machine-account help page, verified 2026-08-06, documents creating non-human identities and granting them project-level read or read/write access.
Canonical source: [Machine Accounts](https://bitwarden.com/help/machine-accounts/)

## Supported claims

Machine accounts authenticate automated workloads rather than people. A machine account receives access to selected projects through the project's or machine account's access configuration. Permissions can allow reading secrets or reading and writing secrets.

## Project relevance

Grant the dotfiles machine account read access to the one project. A human creates and rotates the Secret objects in the web application. `vault-provision` cannot create missing records.

Project-scoped least privilege limits the access token to the one Secrets Manager project used by the local credential brokers.

_Source: <https://bitwarden.com/help/machine-accounts/> and `bin/vault-provision` · Updated: 2026-12-11 · Supersedes: optional provisioning write access_
