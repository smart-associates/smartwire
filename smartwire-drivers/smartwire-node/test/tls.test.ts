// TLS against a fake server with a self-signed certificate that the test
// makes with the openssl command (no key is stored in the repository).

import { strict as assert } from "node:assert";
import { execFileSync } from "node:child_process";
import * as fs from "node:fs";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";
import { after, before, describe, it } from "node:test";
import { connect } from "../src/index";
import { checkTlsOptions, tlsConnectOptions } from "../src/tlsopts";
import { FakeNps, target } from "./fakenps";

let dir: string;
let key: Buffer;
let cert: Buffer;
let otherCert: Buffer;

function makeCert(name: string, cn: string, san?: string): void {
  // A missing openssl must fail the suite, never skip it.
  execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", `/CN=${cn}`,
    ...(san ? ["-addext", `subjectAltName=${san}`] : []),
    "-keyout", path.join(dir, `${name}.key`), "-out", path.join(dir, `${name}.pem`)], { stdio: "ignore" });
}

before(() => {
  dir = fs.mkdtempSync(path.join(os.tmpdir(), "smartwire-node-tls-"));
  makeCert("server", "appliance.example");
  makeCert("other", "other.example");
  makeCert("ip", "appliance.example", "IP:127.0.0.1");
  makeCert("ip2", "appliance.example", "IP:127.0.0.2");
  makeCert("lh", "localhost", "DNS:localhost");
  key = fs.readFileSync(path.join(dir, "server.key"));
  cert = fs.readFileSync(path.join(dir, "server.pem"));
  otherCert = fs.readFileSync(path.join(dir, "other.pem"));
});
after(() => fs.rmSync(dir, { recursive: true, force: true }));

function server(extra: Record<string, unknown> = {}): Promise<FakeNps> {
  return new FakeNps({ security: "S", tlsOptions: { key, cert, ...extra } }).start();
}

describe("certificate check", () => {
  it("is on by default: a self-signed certificate is refused before the login", async () => {
    const f = await server();
    try {
      await assert.rejects(connect({ ...target(f), securityLevel: 2, logger: { warn: () => undefined } }),
        /TLS certificate check failed.*sslRootCert/s);
      assert.equal(f.sent(3).length, 0, "no USER may reach a server that failed the check");
    } finally {
      await f.stop();
    }
  });

  it("a pinned certificate (sslRootCert) passes with the chain check only", async () => {
    const f = await server();
    try {
      const c = await connect({ ...target(f), sslRootCert: path.join(dir, "server.pem"), logger: { warn: () => undefined } });
      assert.equal(f.sent(11)[0].readInt32BE(0), 2, "sslRootCert must ask for TLS");
      assert.ok(f.sent(3).length > 0);
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("sslRootCert also takes PEM text", async () => {
    const f = await server();
    try {
      const c = await connect({ ...target(f), sslRootCert: cert.toString(), logger: { warn: () => undefined } });
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("a different pinned certificate is refused", async () => {
    const f = await server();
    try {
      await assert.rejects(connect({ ...target(f), sslRootCert: otherCert, logger: { warn: () => undefined } }), /certificate check failed/);
      assert.equal(f.sent(3).length, 0);
    } finally {
      await f.stop();
    }
  });

  it("\"full\" also checks the host name", async () => {
    const f = await server();
    try {
      await assert.rejects(connect({ ...target(f), sslRootCert: cert, sslVerify: "full", logger: { warn: () => undefined } }),
        /certificate check failed/);
    } finally {
      await f.stop();
    }
  });

  // M2: with an IP host, Node had no host name to check and compared the
  // certificate against "localhost". The check must use the real IP address.
  for (const [name, ok, why] of [
    ["ip", true, "an IP SAN equal to the host passes"],
    ["ip2", false, "an IP SAN of another address is refused"],
    ["lh", false, "a DNS SAN \"localhost\" does not match the IP host"],
  ] as const) {
    it(`"full" with an IP host: ${why}`, async () => {
      const k = fs.readFileSync(path.join(dir, `${name}.key`));
      const crt = fs.readFileSync(path.join(dir, `${name}.pem`));
      const f = await new FakeNps({ security: "S", tlsOptions: { key: k, cert: crt } }).start();
      try {
        const opts = { ...target(f), sslRootCert: crt, sslVerify: "full" as const, logger: { warn: () => undefined } };
        if (ok) {
          const c = await connect(opts);
          await c.close();
        } else {
          let c;
          try {
            c = await connect(opts);
          } catch (e) {
            assert.match((e as Error).message, /certificate check failed/);
            assert.equal(f.sent(3).length, 0, "no USER may reach a server that failed the check");
            return;
          }
          await c.close(); // a test that fails must not leave a socket open
          assert.fail("the certificate check passed a certificate for another host");
        }
      } finally {
        await f.stop();
      }
    });
  }

  it("\"none\" encrypts with no check and warns", async () => {
    const f = await server();
    const warns: string[] = [];
    try {
      const c = await connect({ ...target(f), securityLevel: 3, sslVerify: "none", logger: { warn: (m) => warns.push(m) } });
      assert.ok(warns.some((w) => /does NOT check the server certificate/.test(w)), warns.join("|"));
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("sslRootCert with sslVerify none is refused before I/O", async () => {
    await assert.rejects(connect({ host: "127.0.0.1", port: 1, database: "d", user: "u", sslRootCert: cert, sslVerify: "none" }),
      /contradiction/);
  });
});

describe("protocol floor and forward secrecy", () => {
  it("a server with only TLS 1.1 is refused", async () => {
    const f = await server({ minVersion: "TLSv1", maxVersion: "TLSv1.1", ciphers: "DEFAULT:@SECLEVEL=0" });
    try {
      await assert.rejects(connect({ ...target(f), sslRootCert: cert, logger: { warn: () => undefined } }), /TLS/);
      assert.equal(f.sent(3).length, 0);
    } finally {
      await f.stop();
    }
  });

  it("a static-RSA session warns, and requireForwardSecrecy refuses it before the login", async () => {
    const opts = { maxVersion: "TLSv1.2", ciphers: "AES256-SHA256" };
    let f = await server(opts);
    const warns: string[] = [];
    try {
      const c = await connect({ ...target(f), sslRootCert: cert, logger: { warn: (m) => warns.push(m) } });
      assert.ok(warns.some((w) => /without forward secrecy \(TLSv1.2 AES256-SHA256\)/.test(w)), warns.join("|"));
      await c.close();
    } finally {
      await f.stop();
    }
    f = await server(opts);
    try {
      await assert.rejects(connect({ ...target(f), sslRootCert: cert, requireForwardSecrecy: true, logger: { warn: () => undefined } }),
        /without forward secrecy .* refused/);
      assert.equal(f.sent(3).length, 0, "nothing of the login may be sent");
    } finally {
      await f.stop();
    }
  });

  it("queries run over the TLS session", async () => {
    const f = await server();
    try {
      const c = await connect({ ...target(f), sslRootCert: cert, logger: { warn: () => undefined } });
      const r = await c.query("set x to 1");
      assert.equal(r.command, "SET VARIABLE");
      await c.close();
    } finally {
      await f.stop();
    }
  });
});

describe("TLS options (unit)", () => {
  // Node's own default floor is TLS 1.2 too, so a fake server cannot show
  // that the driver sets it; the options can. A process that starts Node
  // with --tls-min-v1.0 must still get TLS 1.2 from the driver.
  const quiet = { warn: (): void => undefined };

  it("sets TLS 1.2 as the floor and checks the certificate by default", () => {
    const o = tlsConnectOptions(new net.Socket(), "appliance.example", checkTlsOptions(undefined, undefined), quiet);
    assert.equal(o.minVersion, "TLSv1.2");
    assert.equal(o.rejectUnauthorized, true);
    // "full": the check uses the host that the caller gave, never "localhost".
    const check = o.checkServerIdentity as (n: string, c: unknown) => Error | undefined;
    const peer = (san: string) => ({ subject: { CN: "x" }, subjectaltname: san }) as never;
    assert.equal(check("localhost", peer("DNS:appliance.example")), undefined);
    assert.ok(check("appliance.example", peer("DNS:localhost")) instanceof Error);
  });

  it("\"ca\" checks the chain but not the host name; a pinned certificate is a trust anchor", () => {
    const o = tlsConnectOptions(new net.Socket(), "h", checkTlsOptions(undefined, cert), quiet) as Record<string, unknown>;
    assert.equal(o.rejectUnauthorized, true);
    assert.equal(typeof o.checkServerIdentity, "function");
    assert.equal(o.allowPartialTrustChain, true);
    assert.deepEqual(o.ca, cert);
  });

  it("the default is not explicit, so a cleartext 'N' at level 0 stays allowed", () => {
    assert.deepEqual(checkTlsOptions(undefined, undefined), { mode: "full", explicit: false, ca: undefined });
    assert.equal(checkTlsOptions("ca", undefined).explicit, true);
    assert.equal(checkTlsOptions("none", undefined).explicit, false);
  });
});
