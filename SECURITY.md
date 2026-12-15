# Security

Cairn handles personal notes, device keys and a self-hosted sync server, so please report security problems privately.

## Report a vulnerability

Open the repository's **Security** tab on GitHub and choose **Report a vulnerability**. The report is visible only to the maintainers. Do not open a public issue or pull request for a vulnerability.

Include the following where you can:

- The component (Apple app, sync server, web console, agent CLI or deployment files) and the commit or version you tested.
- Steps to reproduce the problem and what an attacker gains.
- Whether the problem is already public.

## What to expect

Cairn is a preview maintained in spare time. Reports are read as they arrive, but there is no guaranteed response time and no bounty. Fixes land on `main`, and the [changelog](CHANGELOG.md) notes security fixes.

## Supported versions

Only the latest commit on `main` receives security fixes. The sync server and the apps must be updated together when the changelog says so.
