// Handshake, login and option checks against the fake server.

import { strict as assert } from "node:assert";
import { after, before, describe, it } from "node:test";
import * as crypto from "node:crypto";
import { connect, SmartWireError } from "../src/index";
import { C, E, FakeNps, Z, target, type FakeSession } from "./fakenps";

const quiet = { warn: (): void => undefined };

describe("password authentication", () => {
  for (const [code, name] of [[5, "MD5"], [6, "SHA-256"], [3, "plaintext"]] as const) {
    it(`sends the ${name} answer that the server expects`, async () => {
      const f = await new FakeNps({ authCode: code, password: "s3crét'pw" }).start();
      try {
        const c = await connect({ ...target(f), logger: quiet });
        assert.deepEqual(f.authAnswer, f.expectedAnswer(code));
        await c.close();
      } finally {
        await f.stop();
      }
    });
  }

  it("MD5 is base64(md5(salt || password)) with the '=' padding removed", async () => {
    const f = await new FakeNps({ authCode: 5, password: "pw" }).start();
    try {
      const c = await connect({ ...target(f), logger: quiet });
      const want = crypto.createHash("md5").update(Buffer.from([0x12, 0x34, 0x70, 0x77])).digest("base64");
      assert.ok(want.endsWith("="), "the test value must have padding to prove the strip");
      assert.equal(f.authAnswer?.toString("latin1"), want.replace(/=+$/, "") + "\0");
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("a wrong password gives the server text and never the password", async () => {
    const f = await new FakeNps({ authCode: 6, password: "right" }).start();
    try {
      await assert.rejects(connect({ ...target(f), password: "WRONG-pw-123", logger: quiet }), (e: Error) => {
        assert.match(e.message, /password authentication failed/);
        assert.doesNotMatch(e.message, /WRONG-pw-123/);
        return true;
      });
    } finally {
      await f.stop();
    }
  });

  it("no password: a clear error, not a crash", async () => {
    const f = await new FakeNps({ authCode: 5 }).start();
    try {
      await assert.rejects(connect({ ...target(f), password: undefined, logger: quiet }), /no password was provided/);
    } finally {
      await f.stop();
    }
  });

  it("a Kerberos code is refused with the user-name hint", async () => {
    const f = await new FakeNps({ authCode: 2 }).start();
    try {
      await assert.rejects(connect({ ...target(f), logger: quiet }), /Kerberos login.*check the user name/);
    } finally {
      await f.stop();
    }
  });
});

describe("handshake", () => {
  it("announces client type ODBC (2) and protocol 3/5", async () => {
    const f = await new FakeNps().start();
    try {
      const c = await connect({ ...target(f), logger: quiet });
      assert.equal(f.sent(8)[0].readInt16BE(0), 2);
      assert.deepEqual([...f.sent(9)[0]], [0, 3, 0, 5]);
      assert.equal(f.sent(2)[0].toString(), "TESTDB\0");
      assert.equal(f.sent(3)[0].toString(), "tester\0");
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("walks the version down on 'M' and sends 64-bit varlena only at version 5", async () => {
    for (const [pushBack, varlena] of [[[5], true], [[5, 3], false], [[], false]] as const) {
      const f = await new FakeNps({ pushBack: [...pushBack] }).start();
      try {
        const c = await connect({ ...target(f), logger: quiet });
        const versions = f.sent(1).map((b) => b.readInt16BE(0));
        assert.deepEqual(versions, [6, ...pushBack]);
        assert.equal(f.sent(17).length > 0, varlena);
        await c.close();
      } finally {
        await f.stop();
      }
    }
  });

  it("runs the session bootstrap: the client version first, then UTF-8 and the ISO DateStyle", async () => {
    const f = await new FakeNps().start();
    try {
      const c = await connect({ ...target(f), logger: quiet });
      // The client version comes first: with an older one, NPS 11.2 refuses
      // JSON, JSONB and JSONPATH columns (#1024).
      assert.deepEqual(f.sessions[0].queries.slice(0, 3),
        ["SET CLIENT_VERSION = 'Release 12.0.5.0'", "set nz_encoding to 'utf8'", "set DateStyle to 'ISO'"]);
      await c.close();
    } finally {
      await f.stop();
    }
  });

  // S6: a session statement that hangs must end at connectTimeout, through
  // the cancel and the drain: a socket close in a running statement
  // restarts NPS 7.2.
  it("connectTimeout covers the session statements: cancel, drain, then close", async () => {
    let stalled: FakeSession | undefined;
    const closedAtAnswer: boolean[] = [];
    const f = new FakeNps({
      onQuery: (sql, s) => {
        if (sql.startsWith("SET CLIENT_APPLICATION_NAME")) {
          stalled = s;
          return;
        }
        s.write(Buffer.concat([C("SET VARIABLE"), Z()]));
      },
    });
    f.onCancel = () => {
      const s = stalled;
      stalled = undefined;
      if (s === undefined) return;
      setTimeout(() => {
        closedAtAnswer.push(s.closed);
        s.write(Buffer.concat([E("ERROR:  Query was cancelled."), Z()]));
      }, 20);
    };
    await f.start();
    try {
      const t0 = Date.now();
      const p = connect({ ...target(f), logger: quiet, connectTimeout: 400, session: { client_application_name: "x" } });
      const guard = new Promise((_r, rej) => setTimeout(() => rej(new Error("connect did not end: no deadline")), 4000));
      await assert.rejects(Promise.race([p, guard]), (e: SmartWireError) => {
        assert.match(e.message, /connectTimeout|within 400 ms/);
        assert.equal(e.sqlstate, "08001");
        return true;
      });
      assert.ok(Date.now() - t0 < 2000);
      assert.equal(f.cancels.length, 1, "the driver must cancel the session statement");
      assert.deepEqual(closedAtAnswer, [false], "the socket must be open when the server ends its answer");
    } finally {
      await f.stop();
    }
  });
});

describe("option checks before any network I/O", () => {
  let f: FakeNps;
  let accepted = 0;
  before(async () => {
    f = await new FakeNps().start();
    f.server.on("connection", () => accepted++);
  });
  after(() => f.stop());

  const bad: [string, Record<string, unknown>, RegExp][] = [
    ["securityLevel 4", { securityLevel: 4 }, /securityLevel must be/],
    ["securityLevel -1", { securityLevel: -1 }, /securityLevel must be/],
    ["securityLevel '2'", { securityLevel: "2" }, /securityLevel must be/],
    ["port 0", { port: 0 }, /port must be/],
    ["sslVerify ''", { sslVerify: "" }, /sslVerify must be/],
    ["sslVerify 'yes'", { sslVerify: "yes" }, /sslVerify must be/],
    ["sslRootCert ''", { sslRootCert: "" }, /sslRootCert must be/],
    ["verify at level 1", { securityLevel: 1, sslVerify: "ca" }, /securityLevel 1 allows only cleartext/],
    ["forward secrecy at level 1", { securityLevel: 1, requireForwardSecrecy: true }, /securityLevel 1/],
    ["encoding", { charVarcharEncoding: "cp1252" }, /charVarcharEncoding must be/],
    ["rowMode", { rowMode: "map" }, /rowMode must be/],
  ];
  for (const [name, extra, re] of bad) {
    it(`refuses ${name}`, async () => {
      const before = accepted;
      await assert.rejects(connect({ ...target(f), ...extra, logger: quiet } as never), (e: Error) => {
        assert.ok(e instanceof SmartWireError);
        assert.match(e.message, re);
        assert.match(e.message, /no connection was opened|No connection was opened/);
        return true;
      });
      assert.equal(accepted, before, "no connection may reach the server");
    });
  }
});

describe("security level", () => {
  it("level 3: 'N' from the server is refused before the login", async () => {
    const f = await new FakeNps({ security: "N" }).start();
    try {
      await assert.rejects(connect({ ...target(f), securityLevel: 3, logger: quiet }), /securityLevel 3 requires a secured session/);
      assert.equal(f.sent(3).length, 0, "no USER may be sent in cleartext");
    } finally {
      await f.stop();
    }
  });

  it("an explicit certificate check asks for TLS at level 0 and refuses 'N'", async () => {
    const f = await new FakeNps({ security: "N" }).start();
    try {
      await assert.rejects(connect({ ...target(f), sslVerify: "ca", logger: quiet }), /refused TLS/);
      assert.equal(f.sent(11)[0].readInt32BE(0), 2, "level 0 must ask for TLS as level 2 does");
      assert.equal(f.sent(3).length, 0);
    } finally {
      await f.stop();
    }
  });

  it("level 0 with no TLS options accepts 'N' (the default)", async () => {
    const f = await new FakeNps({ security: "N" }).start();
    try {
      const c = await connect({ ...target(f), logger: quiet });
      assert.equal(f.sent(11)[0].readInt32BE(0), 0);
      await c.close();
    } finally {
      await f.stop();
    }
  });

  it("requireForwardSecrecy refuses 'N' before the login", async () => {
    const f = await new FakeNps({ security: "N" }).start();
    try {
      await assert.rejects(connect({ ...target(f), requireForwardSecrecy: true, logger: quiet }), /requireForwardSecrecy needs a TLS session/);
      assert.equal(f.sent(3).length, 0);
    } finally {
      await f.stop();
    }
  });
});
