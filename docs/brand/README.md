# Package metadata and logo files

This folder holds the logo files, the banners and the metadata text for SmartWire packages (package registries, tool driver lists, the GitHub repository). Use these files as they are. The masters are in the Smart Associates brand assets and on https://smart-associates.biz.

## Files

| File | Use |
|---|---|
| `wordmark.svg`, `wordmark.png` | Full Smart Associates logo, for light backgrounds |
| `wordmark-white.svg`, `wordmark-white.png` | Full logo, for dark backgrounds |
| `mark.svg`, `mark.png`, `mark-white.svg` | The five-petal mark alone (square icon) |
| `favicon-512.png` | Square package icon (NuGet, DBeaver big icon, registry avatars) |
| `banners/smart-associates.jpg` | Company banner, 1200x628 (the website's social card) |
| `banners/<module>.png` | Driver banner, 1200x628, from the driver's page on the website. `<module>` is the driver folder name (`jdbc`, `python`, `go`, ...). pyida has no banner yet: use `python.png` or the company banner |

The DBeaver icons (16, 32, 64 px) are in `docs/dbeaver/icons/`.

## Description text

Short (one line, for registry descriptions and summaries):

> SmartWire &lt;language&gt; driver for IBM® Netezza®, built and supported by Smart Associates, Netezza specialists since 2003.

Long (README "About" section, registry long description):

> SmartWire is built and supported by [Smart Associates](https://smart-associates.biz), the independent IBM® Netezza® specialists. We founded the company in 2003 around Netezza, and we have focused on it for more than twenty years. Our team includes former IBM Netezza support engineers, some of whom supported the platform before IBM acquired it. We provide break/fix support, migration and long-term continuity for Netezza systems, including systems past IBM End of Support, with teams in the United Kingdom, Europe and New Zealand.

Every statement above is on https://smart-associates.biz (home page and https://smart-associates.biz/company/about-us/).

## Supported platforms

SmartWire uses the native Netezza (NPS) protocol, so it works with every system that runs Netezza Performance Server (NPS) software:

| Platform | Also known as | NPS software |
|---|---|---|
| IBM Netezza (TwinFin), IBM Netezza 1000 / N1001, IBM Netezza 100 (Skimmer), IBM Netezza High Capacity (C1000) | Netezza, TwinFin | NPS 6.x and 7.x |
| IBM PureData System for Analytics N1001, N2001, N2002 | PDA, Striper | NPS 7.x |
| IBM PureData System for Analytics N3001 | PDA, Mako | NPS 7.x |
| IBM Netezza Performance Server for IBM Cloud Pak for Data System 1.x and 2.x | CP4DS, Hammerhead | NPS 11.x |
| IBM Netezza Performance Server on IBM Cloud Pak for Data | CP4D, NPS for Cloud Pak for Data | NPS 11.x |
| IBM N4001 | the Hammerhead successor | NPS 11.x |
| IBM Netezza Performance Server as a Service on AWS and Azure | NPSaaS, Netezza SaaS | NPS 11.x |

Tested live by us: NPS 7.2 and NPS 11.2. The other platforms run the same NPS software releases; say "works with" for them, and say "tested on" only for NPS 7.2 and NPS 11.2. Do not claim NPS 6.x or the SaaS service as tested until a live run proves it.

Package keywords: `netezza`, `ibm-netezza`, `nps`, `netezza-performance-server`, `puredata`, `puredata-system-for-analytics`, `pda`, `twinfin`, `striper`, `mako`, `hammerhead`, `cloud-pak-for-data`, `cp4d`, `cp4ds`, `n1001`, `n2001`, `n2002`, `n3001`, `n4001`, `npsaas` (as many as the registry allows, in this order).

Short platform line for descriptions: "Works with IBM Netezza, PureData System for Analytics (N1001, N2001, N2002, N3001), Netezza Performance Server on Cloud Pak for Data and Cloud Pak for Data System, IBM N4001 and NPS as a Service."

## Homepage of each driver

| Module | Page |
|---|---|
| python | https://smart-associates.biz/netezza-python-driver-corrupting-data/ |
| python-async | https://smart-associates.biz/async-python-netezza-aionetezza/ |
| sqlalchemy | https://smart-associates.biz/netezza-sqlalchemy-fixed/ |
| jdbc | https://smart-associates.biz/netezza-jdbc-driver-java/ |
| go | https://smart-associates.biz/netezza-go-driver-fixed/ |
| dotnet | https://smart-associates.biz/netezza-csharp-dotnet-driver/ |
| rust | https://smart-associates.biz/netezza-rust-driver/ |
| c | https://smart-associates.biz/libnz-c-library-netezza/ |
| ruby | https://smart-associates.biz/netezza-ruby-driver/ |
| perl | https://smart-associates.biz/netezza-perl-driver/ |
| php | https://smart-associates.biz/netezza-php-driver/ |
| julia | https://smart-associates.biz/netezza-julia-driver/ |
| elixir | https://smart-associates.biz/netezza-elixir-driver/ |
| r | https://smart-associates.biz/netezza-r-driver-base-r/ |
| singer | https://smart-associates.biz/netezza-singer-meltano/ |
| airbyte | https://smart-associates.biz/netezza-airbyte-source-destination/ |
| arrow | https://smart-associates.biz/netezza-arrow-columnar/ |

## Package metadata

1. Author, maintainer or organisation: **Smart Associates Limited**. Contact and account e-mail: smartwire-support@smart.associates.
2. Homepage: the driver page above. Repository: the public GitHub repository. Support: https://smart-associates.biz/company/contact-us/.
3. Short description: the one-line text above, with the language filled in.
4. Long description or README: the driver banner at the top, then the install command, then the "About" text, then the trademark notice.
5. Icon: `favicon-512.png` or `mark.png` where the registry takes one (NuGet `PackageIcon`, DBeaver, conda-forge, Meltano Hub).
6. Keywords: the platform keywords from "Supported platforms", plus `database`, `driver`, the language and the API (`jdbc`, `dbapi`, `sqlalchemy`, `ado-net`, ...). The description also carries the short platform line.
7. Images in a README use absolute URLs (`https://raw.githubusercontent.com/...` of the public repository) because registries do not resolve relative paths.
8. Trademark notice (below) wherever the name IBM or Netezza appears.

*IBM®, Netezza® and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
