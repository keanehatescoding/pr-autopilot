# Security Policy

pr-autopilot runs coding agents unattended on a personal machine, with GitHub write access. Reports about
that boundary are especially welcome.

## Supported versions

Only the latest commit on the default branch.

## Reporting a vulnerability

Please don't open a public issue. Use **Security > Report a vulnerability** on this repository to send a
private report. Include the commit, what an attacker has to control (for example a PR comment, CI log or
repository file), what happens, and steps to reproduce. Remove real tokens and other secrets first.

This is a personal project: there is no guaranteed response time and no bug bounty.

## In scope

- An agent, or code it runs, reading or changing files outside what the sandbox exposes
- Reaching a host that is not on the egress allowlist
- A credential getting into a push, comment, issue or notification
- Untrusted GitHub text making the bot push protected files or merge a PR that fails its merge rules

## Known limits

- Agents can read the repository they work on, and their model provider receives what they read. Free
  providers may log or train on it.
- An agent can read the login it needs to run (for example opencode's or kilo's `auth.json`).
- The secret scan only catches known token formats and the exact values of logins it knows about.
