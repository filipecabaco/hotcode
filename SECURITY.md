# Security policy

Hotcode loads code into running nodes. The [security guide](docs/guides/security.md) describes the
design. This page is about reporting problems.

## Reporting a vulnerability

Do not open a public issue for a security problem.

Use GitHub's private vulnerability reporting:
<https://github.com/filipecabaco/hotcode/security/advisories/new>. Only the maintainers see
the report.

Please include what you found, how to reproduce it (a failing test is ideal: `test/support/fixtures.ex`
has helpers for building signed envelopes), and what you believe the impact is. We aim to
acknowledge within a few days and will credit reporters who want credit.

## Scope

In scope, in order of interest:

* any way to make a node load or run code without `threshold` trusted signatures;
* bypassing the audience, expiry, replay, `base`, `force`, `restart_apps` or module-policy
  checks;
* making a node crash, lock out its operators, or exhaust memory or CPU cheaply, without a
  trusted key;
* anything that leaves a node half-upgraded, or an application stopped, after a failure;
* parsing of untrusted archives, JSON or beams before authentication.

Out of scope, by design (see the threat model): the Erlang distribution cookie, a compromised
signer's machine, a malicious patch its signers approved, and write access to `store_dir`
beyond what the guide describes.

## What has been reviewed

Several adversarial reviews have been run, at least three of them by an AI model (Claude
Opus), along with a hand-run end-to-end test against a real node. They covered
signing and trust, the HTTP endpoint, archive and beam parsing, boot replay, in-place application
restarts, the CI tooling, ETS migration and cluster convergence.

They found no way to run code without a trusted key. They did find real problems: a second signer who
could be tricked into signing different code, anonymous clients able to exhaust memory, a rolled-back
patch returning from the store, and failure paths that left an application stopped. All were fixed,
with regression tests.

This is experimental software, not yet run against a production fleet. Before using it where it
matters, run your own review, use `threshold: 2`, keep `allow_app_restart` empty, and read the
[limits](docs/guides/limits.md).

## Supported versions

Only the latest release, until 1.0.
