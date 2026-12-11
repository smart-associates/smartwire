# SmartWire brand kit

Every place where SmartWire is published (package registries, tool catalogues, the GitHub repository, articles) must present SmartWire as a Smart Associates product and Smart Associates as the Netezza specialists. This folder holds the exact files and the approved text. Do not design new logos or banners; do not change these files. The masters are in the `smart-associates-brand` skill (`assets/`) and on https://smart-associates.biz.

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

## About text (approved: compiled from smart-associates.biz, 2026-12-11)

Short (one line, for registry descriptions and summaries):

> SmartWire &lt;language&gt; driver for IBM® Netezza®, built and supported by Smart Associates, Netezza specialists since 2003.

Long (README "About" section, registry long description):

> SmartWire is built and supported by [Smart Associates](https://smart-associates.biz), the independent IBM® Netezza® specialists. We founded the company in 2003 around Netezza, and we have focused on it for more than twenty years. Our team includes former IBM Netezza support engineers, some of whom supported the platform before IBM acquired it. We provide break/fix support, migration and long-term continuity for Netezza systems, including systems past IBM End of Support, with teams in the United Kingdom, Europe and New Zealand.
>
> Need help with Netezza? [Talk to a Netezza expert](https://smart-associates.biz/company/contact-us/) · smartwire-support@smart.associates

Every claim above is on https://smart-associates.biz (home page and https://smart-associates.biz/company/about-us/). Do not add numbers or claims that the website does not make.

## Driver pages on the website (use as the homepage / documentation link)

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

## Checklist for every channel

1. Author, maintainer or organisation: **Smart Associates Limited**; contact and account e-mail smartwire-support@smart.associates (the only address for SmartWire: every registry account is registered with it).
2. Homepage: the driver page above. Repository: the public GitHub repository. Support: https://smart-associates.biz/company/contact-us/.
3. Short description: the one-line text above, with the language filled in.
4. Long description or README: the driver banner at the top, then the install command, then the "About" text, then the trademark notice.
5. Icon or logo: `favicon-512.png` or `mark.png` wherever the registry accepts one (NuGet `PackageIcon`, DBeaver, GitHub organisation avatar, conda-forge and Meltano Hub logos).
6. Keywords: `netezza`, `ibm-netezza`, `puredata`, `nps`, `database`, `driver`, plus the language and the API (`jdbc`, `dbapi`, `sqlalchemy`, `ado-net`, ...).
7. Images in a README use absolute URLs (`https://raw.githubusercontent.com/...` of the public repository) because registries do not resolve relative paths.
8. Trademark notice (below) wherever the name IBM or Netezza appears.

*IBM®, Netezza® and PureData® are trademarks or registered trademarks of International Business Machines Corporation in the United States, other countries, or both. Smart Associates Limited is not affiliated with, endorsed by, or sponsored by IBM. These marks are used only to describe compatibility.*
