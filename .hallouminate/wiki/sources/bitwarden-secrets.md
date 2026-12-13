# Secrets

Bitwarden's Secrets Manager help page, verified 2026-08-06, defines a secret as a key/value object assigned to projects and documents creating and editing those objects in the web application.
Canonical source: [Secrets](https://bitwarden.com/help/secrets/)

## Supported claims

The Bitwarden Secrets Manager web application creates a secret through **New → Secret**. A secret has a name, value, notes, and project assignment. Selecting an existing secret opens its edit surface, where the value and project assignments can be changed.

This supports the dotfiles runbook's preference for entering and rotating provider credentials in the web application. The repository uses three named Secret objects; it does not model them as Password Manager login items.

## Project relevance

Create the required records in the web application. `bin/vault-provision` reads them but never runs `bws secret create`, which would put a value in the process arguments.

_Source: <https://bitwarden.com/help/secrets/> and `bin/vault-provision` · Updated: 2026-12-11 · Supersedes: CLI creation on a missing record_
