# Security policy

Hotcode loads code into running production nodes, so its security matters more than most
libraries'. The design is documented in the [security guide](docs/guides/security.md); this
page is about reporting problems and what to expect.

## Reporting a vulnerability

**Do not open a public issue for a security problem.**

Use GitHub's private vulnerability reporting:
<https://github.com/filipecabaco/hotcode/security/advisories/new>. Only the maintainers see
the report.

Please include what you found, how to reproduce it (a failing test is ideal: `test/support/fixtures.ex`
has helpers for building signed envelopes), and what you believe the impact is. We aim to
acknowledge within a few days and will credit reporters who want credit.

## Scope

In scope, and what we most want to hear about:

* any way to make a node load or run code **without** `threshold` trusted signatures;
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

Three independent adversarial reviews (two by Opus) have been run, a later multi-agent Opus review covered the CI tooling, Credo rules, ETS migration and cluster convergence, plus a hand-run end-to-end
against a real node. Their findings, and the fixes, are summarised in the
[changelog](CHANGELOG.md). They found no way to run code without a trusted key; they did find
real availability, consent and failure-path problems, all fixed.

That is evidence, not a guarantee. This is experimental software, not yet run against a
production fleet. Before using it where it matters, run your own review, use `threshold: 2`,
keep `allow_app_restart` empty, and read the [limits](https://github.com/filipecabaco/hotcode#limits).

## Supported versions

Only the latest commit on the default branch until a 1.0 release.
