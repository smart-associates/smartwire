# Security policy

## Report a vulnerability

Do not open a public issue for a security problem. Use one of these channels:

1. GitHub private vulnerability reporting: <https://github.com/smart-associates/smartwire/security/advisories/new>
2. Mail to <smartwire-support@smart.associates>.

Write the driver name, the driver version, the NPS version and the steps that show the problem. Do not send real passwords, keys or customer data.

## What happens next

- We answer within 5 working days.
- We aim to fix a confirmed vulnerability within 90 days.
- We tell you when the fix is released. We credit you in the advisory if you want that.

## Supported versions

We fix security problems in the latest release of each driver. Older releases get no fix. Update to the latest release first, then report again if the problem stays.

## Scope

In scope:

- Authentication: passwords, Kerberos and GSSAPI.
- TLS and certificate checks.
- SQL that a driver builds from bound values.
- External-table file access on the client.
- The installers and the release files.

Out of scope: a problem in the NPS appliance itself, and a problem that needs an attacker who already controls the client host.
