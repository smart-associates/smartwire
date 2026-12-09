# CI runner setup: the on-prem self-hosted runner

Every job in `.github/workflows/ci.yml` runs on the self-hosted runner (labels `self-hosted`, `smartwire-lab`) for pushes and for PRs from this repository. Forks and Dependabot PRs run on `ubuntu-latest`. On the lab runner, the `apt-get` steps and the `setup-python`, `setup-julia` and `setup-beam` actions do not run. The jobs use the host tools below instead.

Host: AlmaLinux 9 (RHEL 9). Runner service user: `ghrunner`. Run every step as root.

## 1. Enable the repositories

1. Enable EPEL and CRB: `dnf install -y epel-release && dnf config-manager --set-enabled crb`

## 2. Install the dnf packages

1. Run this command:

```
dnf install -y git gcc make openssl-devel glibc-langpack-en \
  python3 python3.11 python3-pyyaml python3-rpm python3-pytest \
  perl perl-DBI perl-IO-Socket-SSL ruby php-cli php-ffi R-core \
  erlang cargo rust rpm rpm-build cpio msitools unzip
```

2. Check the result: `rpm -q` of each package must show a version.

Notes:

- `python3.11` gives the venv that the `gates` and `python` jobs create in `$RUNNER_TEMP/py311`. The jobs install their pip packages into that venv only.
- `erlang` from EPEL 9 is OTP 26. The job asks for OTP 26.
- `cargo` and `rust` come from AppStream (1.97 at setup time). This replaces rustup: the job uses stable Rust, and AppStream follows stable.
- `rpm2cpio` is part of the `rpm` package.
- Java (temurin 17), Go and .NET come from the `setup-java`, `setup-go` and `setup-dotnet` actions. Those actions work on RHEL.

## 3. Install Julia and Elixir from the official builds

1. Download Julia 1.12.2 and Elixir 1.16.3 (OTP 26 build):

```
curl -fsSLo /tmp/julia.tgz https://julialang-s3.julialang.org/bin/linux/x64/1.12/julia-1.12.2-linux-x86_64.tar.gz
curl -fsSLo /tmp/elixir.zip https://github.com/elixir-lang/elixir/releases/download/v1.16.3/elixir-otp-26.zip
```

2. Check the SHA-256 sums. They must be equal to these values:

```
a6d0c39ea57303ebcffa7a8d453429b86eb271e150c7cb0f5958fe65909b493a  /tmp/julia.tgz
55800d377acb78229e8611cd0cd7128a0ee9f7214989a0a2a6936461de9d8b89  /tmp/elixir.zip
```

3. Unpack them and link the commands into `/usr/local/bin`:

```
tar -C /opt -xzf /tmp/julia.tgz
mkdir -p /opt/elixir-1.16.3 && unzip -qo /tmp/elixir.zip -d /opt/elixir-1.16.3
ln -sfn /opt/julia-1.12.2/bin/julia /usr/local/bin/julia
for b in elixir elixirc iex mix; do ln -sfn /opt/elixir-1.16.3/bin/$b /usr/local/bin/$b; done
```

## 4. Put /usr/local/bin on the runner PATH

The runner service PATH comes from `/home/ghrunner/actions-runner/.path`. Each job also adds `/usr/local/bin` with `$GITHUB_PATH`, so this step is a second safeguard.

1. Write the file: `echo /usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin > /home/ghrunner/actions-runner/.path`
2. Restart the runner only when no job runs: `systemctl restart actions.runner.smart-associates-smartwire.smartwire-lab-160.service`

## 5. Verify as the runner user

1. Run: `sudo -u ghrunner bash -c 'export PATH=/usr/local/bin:$PATH; cd /tmp; python3.11 -V; julia -v; elixir -v; erl -noshell -eval "halt()."; Rscript --version; php -m | grep FFI; perl -MDBI -MIO::Socket::SSL -e1; ruby -v; cargo -V; msiextract --version; rpm2cpio --help >/dev/null'`
2. Every command must succeed.

WARNING: The runner user must never read the lab secrets file in `/root`. Check it: `sudo -u ghrunner test -r /root/.smf-trial-hosts && echo LEAK`. The command must print nothing.
