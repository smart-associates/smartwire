// Kerberos login (Issue #970) against the fake server, with a fake GSSAPI
// module in place of the optional npm package "kerberos".

import { strict as assert } from "node:assert";
import type * as net from "node:net";
import { afterEach, describe, it } from "node:test";
import { connect } from "../src/index";
import { kerberosLoader, servicePrincipal, stripGss, wrapGss, type GssClient, type KerberosModule } from "../src/kerberos";
import type { WireReader } from "../src/wire";
import { FakeNps, target } from "./fakenps";

const quiet = { warn: (): void => undefined };
const OID = Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02]);
const AP_REQ = Buffer.concat([Buffer.from([0x6e, 0x82, 0x01, 0x00]), Buffer.alloc(256, 0xab)]);
const AP_REP = Buffer.from([0x6f, 0x10, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]);

/** A GSS InitialContextToken around the AP-REQ (long-form length). */
function initialToken(apReq: Buffer): Buffer {
  const inner = Buffer.concat([Buffer.from([0x06, OID.length]), OID, Buffer.from([0x01, 0x00]), apReq]);
  return Buffer.concat([Buffer.from([0x60, 0x82, inner.length >> 8, inner.length & 0xff]), inner]);
}

interface FakeGss {
  mod: KerberosModule;
  service?: string;
  options?: { flags?: number; mechOID?: number };
  steps: Buffer[];
}

/**
 * A fake "kerberos" module. `verify` decides the second step: "ok"
 * completes the context, "throw" fails as GSSAPI does for a forged AP-REP,
 * "incomplete" returns with the context still open.
 */
function fakeGss(o: { verify?: "ok" | "throw" | "incomplete"; completeAtFirst?: boolean; replyToken?: boolean } = {}): FakeGss {
  const f: FakeGss = { steps: [], mod: undefined as unknown as KerberosModule };
  f.mod = {
    GSS_C_MUTUAL_FLAG: 2,
    GSS_MECH_OID_KRB5: 9,
    async initializeClient(service, options): Promise<GssClient> {
      f.service = service;
      f.options = options;
      const c = {
        contextComplete: false,
        async step(challenge: string): Promise<string | null> {
          f.steps.push(Buffer.from(challenge, "base64"));
          if (challenge === "") {
            if (o.completeAtFirst) c.contextComplete = true;
            return initialToken(AP_REQ).toString("base64");
          }
          if (o.verify === "throw") throw new Error("GSS major: Miscellaneous failure; minor: Bad integrity check");
          if (o.verify !== "incomplete") c.contextComplete = true;
          // The real package (7.1.0) gives null, not "", when GSSAPI has no token.
          return o.replyToken ? Buffer.from([0x60, 1, 0]).toString("base64") : null;
        },
      };
      return c;
    },
  };
  return f;
}

async function readLp(r: WireReader): Promise<Buffer> {
  const n = await r.int32();
  return Buffer.from(await r.read(n));
}

function lp(b: Buffer): Buffer {
  const h = Buffer.alloc(4);
  h.writeInt32BE(b.length, 0);
  return Buffer.concat([h, b]);
}

function authFrame(code: number): Buffer {
  const b = Buffer.alloc(5);
  b[0] = 0x52;
  b.writeInt32BE(code, 1);
  return b;
}

/** The server side of the krb5_sendauth exchange (code 2). */
function sendauthServer(seen: { fields: Buffer[]; apReq?: Buffer }, apRep: Buffer = AP_REP) {
  return async (r: WireReader, sock: net.Socket): Promise<boolean> => {
    sock.write(authFrame(2));
    try {
      seen.fields.push(await readLp(r), await readLp(r));
      sock.write(Buffer.from([0]));
      seen.apReq = await readLp(r);
      sock.write(Buffer.concat([Buffer.alloc(4), lp(apRep)]));
    } catch {
      return false;
    }
    // The client must check the AP-REP before it reads on; it reads AUTH_OK next.
    sock.write(authFrame(0));
    return true;
  };
}

const realLoad = kerberosLoader.load;
const realPlatform = kerberosLoader.platform;
const realRequire = kerberosLoader.require;
let servers: FakeNps[] = [];
afterEach(async () => {
  kerberosLoader.load = realLoad;
  kerberosLoader.platform = realPlatform;
  kerberosLoader.require = realRequire;
  for (const s of servers) await s.stop();
  servers = [];
});

async function server(opts: ConstructorParameters<typeof FakeNps>[0]): Promise<FakeNps> {
  const f = await new FakeNps(opts).start();
  servers.push(f);
  return f;
}

describe("Kerberos sendauth (code 2)", () => {
  it("logs in: the bare AP-REQ goes out, the AP-REP is checked, no password is sent", async () => {
    const g = fakeGss();
    kerberosLoader.load = () => g.mod;
    const seen: { fields: Buffer[]; apReq?: Buffer } = { fields: [] };
    const f = await server({ onAuth: sendauthServer(seen) });
    const c = await connect({ ...target(f), kerberos: true, logger: quiet });
    assert.deepEqual(seen.fields.map((b) => b.toString("latin1")), ["KRB5_SENDAUTH_V1.0\0", "netezza\0"]);
    assert.deepEqual(seen.apReq, AP_REQ);
    assert.equal(g.service, "netezza@127.0.0.1");
    assert.equal(g.options?.flags, 2, "mutual authentication is requested");
    assert.equal(g.options?.mechOID, 9, "the Kerberos 5 mechanism, not SPNEGO");
    assert.deepEqual(g.steps[1], wrapGss(AP_REP), "the AP-REP went back to GSSAPI in a GSS token");
    assert.equal(f.authAnswer, undefined, "no password answer");
    assert.equal(f.sessions[0].queries[0], "SET CLIENT_VERSION = 'Release 12.0.5.0'");
    await c.close();
  });

  it("refuses a server whose AP-REP fails the GSSAPI check", async () => {
    const g = fakeGss({ verify: "throw" });
    kerberosLoader.load = () => g.mod;
    const f = await server({ onAuth: sendauthServer({ fields: [] }) });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /check of the server reply \(AP-REP\) failed.*Bad integrity/);
    assert.equal(f.sessions.flatMap((x) => x.queries).length, 0, "no statement was sent");
  });

  it("refuses when the AP-REP step leaves the context incomplete", async () => {
    const g = fakeGss({ verify: "incomplete" });
    kerberosLoader.load = () => g.mod;
    const f = await server({ onAuth: sendauthServer({ fields: [] }) });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /did not complete mutual authentication/);
    assert.equal(f.sessions.flatMap((x) => x.queries).length, 0, "no statement was sent");
  });

  it("refuses a reply that is not an AP-REP (tag 0x6f)", async () => {
    const g = fakeGss();
    kerberosLoader.load = () => g.mod;
    const f = await server({ onAuth: sendauthServer({ fields: [] }, Buffer.from([0x30, 1, 2])) });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /expected the AP-REP of the server \(tag 0x6f\)/);
    assert.equal(g.steps.length, 1, "nothing went to GSSAPI");
  });

  it("refuses a context that is complete before the server replied (no mutual authentication)", async () => {
    kerberosLoader.platform = "linux";
    const g = fakeGss({ completeAtFirst: true });
    kerberosLoader.load = () => g.mod;
    const seen: { fields: Buffer[]; apReq?: Buffer } = { fields: [] };
    const f = await server({ onAuth: sendauthServer(seen) });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /mutual authentication is not in effect/);
    assert.equal(seen.apReq, undefined, "no AP-REQ was sent");
  });

  it("reports a refused sendauth handshake (ack byte)", async () => {
    kerberosLoader.load = () => fakeGss().mod;
    const f = await server({
      onAuth: async (r, sock) => {
        sock.write(authFrame(2));
        await readLp(r);
        await readLp(r);
        sock.write(Buffer.from([1]));
        await r.read(1).catch(() => undefined);
        return false;
      },
    });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /refused the sendauth handshake \(ack byte 0x01\)/);
  });
});

describe("Kerberos GSS (code 7)", () => {
  function gssServer(o: { token: boolean }) {
    return async (r: WireReader, sock: net.Socket): Promise<boolean> => {
      sock.write(authFrame(7));
      const l = await r.int32();
      await r.read(l - 4); // the client token, framed with a length that counts itself
      if (o.token) sock.write(Buffer.concat([authFrame(8), lp(wrapGss(AP_REP))]));
      sock.write(authFrame(0));
      return true;
    };
  }

  it("logs in after a server token completes the context", async () => {
    const g = fakeGss();
    kerberosLoader.load = () => g.mod;
    const f = await server({ onAuth: gssServer({ token: true }) });
    const c = await connect({ ...target(f), kerberos: true, logger: quiet });
    assert.deepEqual(g.steps[1], wrapGss(AP_REP));
    await c.close();
  });

  it("refuses AUTH_OK with no server token (the NPS 11.2 GSS path has no AP-REP)", async () => {
    const g = fakeGss();
    kerberosLoader.load = () => g.mod;
    const f = await server({ onAuth: gssServer({ token: false }) });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /AUTH_OK before mutual authentication was complete/);
    assert.equal(f.sessions.flatMap((x) => x.queries).length, 0, "no statement was sent");
  });

  it("refuses AUTH_OK when the last step still gave a token to send (the context is not done)", async () => {
    kerberosLoader.platform = "win32"; // SSPI: contextComplete is true after every step
    const g = fakeGss({ completeAtFirst: true, replyToken: true });
    kerberosLoader.load = () => g.mod;
    const f = await server({ onAuth: gssServer({ token: true }) });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /AUTH_OK before mutual authentication was complete/);
  });

  it("SSPI (Windows) marks every step complete: AUTH_OK with no server token is still refused", async () => {
    kerberosLoader.platform = "win32";
    const g = fakeGss({ completeAtFirst: true });
    kerberosLoader.load = () => g.mod;
    const f = await server({ onAuth: gssServer({ token: false }) });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /AUTH_OK before mutual authentication was complete/);
    assert.equal(g.service, "netezza/127.0.0.1", "the SSPI form of the principal");
  });
});

describe("Kerberos: no fallback to another login", () => {
  for (const code of [3, 5, 6]) {
    it(`kerberos: true and password code ${code}: refused, no password sent`, async () => {
      kerberosLoader.load = () => fakeGss().mod;
      const f = await server({ authCode: code, password: "secret" });
      await assert.rejects(connect({ ...target(f), password: "secret", kerberos: true, logger: quiet }),
        new RegExp(`offered authentication code ${code}.*sent no password`));
      assert.equal(f.authAnswer, undefined);
    });
  }

  it("kerberos: true and a bare AUTH_OK: refused", async () => {
    kerberosLoader.load = () => fakeGss().mod;
    const f = await server({ authCode: 0 });
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /AUTH_OK with no Kerberos exchange/);
  });

  it("without kerberos: true, code 2 is refused with the user-name hint", async () => {
    let loaded = false;
    kerberosLoader.load = () => {
      loaded = true;
      return fakeGss().mod;
    };
    const f = await server({ authCode: 2 });
    await assert.rejects(connect({ ...target(f), logger: quiet }), /Kerberos login.*check the user name, or connect with kerberos: true/);
    assert.equal(loaded, false, "the package is not loaded without kerberos: true");
  });

  it("crypt password authentication (code 4) is refused and no password is sent", async () => {
    const got: Buffer[] = [];
    const f = await server({
      onAuth: async (r, sock) => {
        sock.write(authFrame(4));
        sock.write(Buffer.from("ab")); // the salt of a crypt request
        try {
          for (;;) got.push(Buffer.from(await r.read(1)));
        } catch {
          return false;
        }
      },
    });
    await assert.rejects(connect({ ...target(f), password: "secret", logger: quiet }), /crypt password authentication \(code 4\).*refuses/);
    assert.equal(Buffer.concat(got).length, 0, "the client sent nothing after the crypt request");
  });
});

describe("the optional package", () => {
  it("a missing 'kerberos' package fails before any network I/O, with the install hint", async () => {
    kerberosLoader.require = () => {
      const e = new Error("Cannot find module 'kerberos'") as NodeJS.ErrnoException;
      e.code = "MODULE_NOT_FOUND";
      throw e;
    };
    const f = await server({});
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /npm install kerberos.*No connection was opened/s);
    assert.equal(f.handshake.length, 0, "no handshake byte reached the server");
  });

  it("a package that loads but has no binding gives its own error", async () => {
    kerberosLoader.require = () => {
      throw new Error("libgssapi_krb5.so.2: cannot open shared object file");
    };
    const f = await server({});
    await assert.rejects(connect({ ...target(f), kerberos: true, logger: quiet }), /did not load: libgssapi_krb5/);
  });

  it("kerberos must be a boolean", async () => {
    await assert.rejects(connect({ host: "h", database: "d", user: "u", kerberos: "yes" as unknown as boolean }), /kerberos must be true or false/);
  });
});

describe("GSS token surgery", () => {
  it("strips the GSS wrapper (long and short form lengths) and wraps an AP-REP", () => {
    assert.deepEqual(stripGss(initialToken(AP_REQ)), AP_REQ);
    const short = Buffer.from([0x6e, 0x02, 0x01, 0x02]);
    const inner = Buffer.concat([Buffer.from([0x06, OID.length]), OID, Buffer.from([0x01, 0x00]), short]);
    assert.deepEqual(stripGss(Buffer.concat([Buffer.from([0x60, inner.length]), inner])), short);
    const w = wrapGss(AP_REP);
    assert.equal(w[0], 0x60);
    assert.equal(w[1], w.length - 2);
    assert.deepEqual(w.subarray(w.length - AP_REP.length), AP_REP);
    assert.deepEqual(w.subarray(2, 2 + 2 + OID.length + 2), Buffer.concat([Buffer.from([0x06, 9]), OID, Buffer.from([0x02, 0x00])]));
  });

  it("refuses a token that is not an InitialContextToken or does not hold an AP-REQ", () => {
    assert.throws(() => stripGss(Buffer.from([0x30, 0x01, 0x00])), /not 0x60/);
    const bad = Buffer.concat([Buffer.from([0x06, OID.length]), OID, Buffer.from([0x01, 0x00, 0x30])]);
    assert.throws(() => stripGss(Buffer.concat([Buffer.from([0x60, bad.length]), bad])), /not the AP-REQ tag/);
    assert.throws(() => stripGss(Buffer.from([0x60, 0x85, 1, 1, 1, 1, 1])), /bad GSS token length/);
  });

  it("names the principal as GSSAPI and SSPI want it", () => {
    assert.equal(servicePrincipal("nps.example.com", "linux"), "netezza@nps.example.com");
    assert.equal(servicePrincipal("nps.example.com", "win32"), "netezza/nps.example.com");
  });
});
