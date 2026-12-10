# Publish smartwire-jdbc to Maven Central

Coordinates: `biz.smart-associates:smartwire-jdbc`. The Java packages stay
`biz.smartassociates.smartwire.jdbc`. Licence: MIT. Refs: Issue #222.

## 1. Verify the namespace (once)

1. Sign in at https://central.sonatype.com with the Smart Associates account.
2. Open "Namespaces" and register `biz.smart-associates`.
3. The Portal shows a verification key (a random string).
4. Add a DNS TXT record on `smart-associates.biz` (host `@`) with that key as the value.
5. Wait for DNS to propagate. Check with `dig +short TXT smart-associates.biz`.
6. Press "Verify Namespace" in the Portal. The status must read "Verified".

## 2. Create the credentials (once)

1. In the Portal, open "Account", then "Generate User Token". Save both parts.
2. Create a GPG signing key. Publish its public key to `keyserver.ubuntu.com`.
3. Add four repository secrets in GitHub (Settings, Secrets and variables, Actions):
   `CENTRAL_USERNAME`, `CENTRAL_TOKEN` (the two token parts),
   `GPG_PRIVATE_KEY` (`gpg --armor --export-secret-keys <key id>`), `GPG_PASSPHRASE`.
4. Create the GitHub environment `maven-central` (Settings, Environments). An
   admin must set "Required reviewers" on it. The deploy job then waits for an
   approval before it can use the secrets.
5. For a deploy from your own machine, put the token in `~/.m2/settings.xml`:
   `<server><id>central</id><username>...</username><password>...</password></server>`.
   Never put the token in `pom.xml`.

## 3. First deploy (autoPublish=false)

The `release` profile in `pom.xml` sets `autoPublish=false`. Maven uploads the
bundle and the Portal holds it. Nothing becomes public.

1. Set the release version in `pom.xml`. Commit it to `main`.
2. Tag and push: `git tag jdbc-v0.2.8 && git push origin jdbc-v0.2.8`.
   The tag version must equal the pom version. The workflow `jdbc-release.yml` checks it.
3. The workflow runs `mvn -Prelease deploy`. It builds the sources jar and the
   javadoc jar, signs each file and uploads the bundle.
   Local alternative: `cd smartwire-drivers/smartwire-jdbc && mvn -Prelease deploy`.

## 4. Portal validation, then publish

1. Open https://central.sonatype.com/publishing/deployments.
2. Wait until the deployment state is "VALIDATED". A "FAILED" state lists the
   rule that failed (missing licence, missing signature, bad POM field).
3. Check the file list: jar, sources, javadoc, pom, and a `.asc` file for each.
4. Press "Publish". Central makes the release public in about 15 minutes.
   A published release cannot be deleted or changed.
5. Check `https://repo1.maven.org/maven2/biz/smart-associates/smartwire-jdbc/`.
6. To drop a validated deployment instead, press "Drop".

## 5. After the release

Submit the DBeaver driver entry. See `docs/dbeaver/README.md`.
