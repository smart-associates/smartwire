// Kerberos login (Issue #970). NPS offers one of two Kerberos exchanges,
// chosen by the client type of the handshake. The driver announces ODBC
// (2), so NPS 7.2 and 11.2 offer AUTH_REQ_KRB5 (code 2): the krb5_sendauth
// exchange. Code 7 (the GSS exchange) is also implemented, for an appliance
// that offers it.
//
// The GSSAPI calls come from the npm package "kerberos" (MongoDB, Apache-2.0,
// prebuilt binaries for Linux, macOS and Windows; MIT krb5 or Heimdal GSSAPI
// on POSIX, SSPI on Windows). It is an OPTIONAL peer dependency: the driver
// installs and runs without it. Only a connect with `kerberos: true` loads
// it, before any network I/O, and fails with a clear message when it is
// not installed.
//
// This module holds the GSS plumbing and the token surgery. The bytes on the
// wire are in Connection (connection.ts), next to the rest of the login.

import { SmartWireError } from "./errors";

/** The part of a KerberosClient of the "kerberos" package that the driver uses. */
export interface GssClient {
  /**
   * One init_sec_context step. The input is base64 ("" for none). The
   * output is base64, or null (version 7.1.0) when GSSAPI has no token to send.
   */
  step(challenge: string): Promise<string | null>;
  /** True when the security context is complete. */
  readonly contextComplete: boolean;
}

/** The part of the "kerberos" package that the driver uses. */
export interface KerberosModule {
  initializeClient(service: string, options?: { flags?: number; mechOID?: number }): Promise<GssClient>;
  GSS_C_MUTUAL_FLAG: number;
  GSS_MECH_OID_KRB5: number;
}

const INSTALL_HINT = "kerberos: true needs the optional npm package 'kerberos' (npm install kerberos). " +
  "On Linux it also needs the system GSSAPI library (RHEL: krb5-libs; Debian and Ubuntu: libgssapi-krb5-2). " +
  "No connection was opened";

/**
 * Where the driver gets the GSSAPI binding. Tests replace `require` or
 * `load`; the default loads the "kerberos" package of the application.
 */
export const kerberosLoader: { require: (name: string) => unknown; load: () => KerberosModule; platform: string } = {
  /** The platform rules of the GSSAPI binding (SSPI on "win32"). */
  platform: process.platform,
  // A plain require of a computed name: the package is optional, so the
  // compiler must not resolve it, and a bundler must not pull it in.
  // eslint-disable-next-line @typescript-eslint/no-require-imports
  require: (name: string): unknown => require(name),
  load(): KerberosModule {
    let mod: unknown;
    try {
      mod = kerberosLoader.require("kerberos");
    } catch (e) {
      const code = (e as NodeJS.ErrnoException).code;
      if (code === "MODULE_NOT_FOUND" && /'kerberos'/.test((e as Error).message)) {
        throw new SmartWireError(INSTALL_HINT, { cause: e });
      }
      // The package is there, but its native binding did not load.
      throw new SmartWireError(`the npm package 'kerberos' did not load: ${(e as Error).message}. No connection was opened`,
        { cause: e });
    }
    const m = mod as Partial<KerberosModule>;
    if (typeof m.initializeClient !== "function" || typeof m.GSS_C_MUTUAL_FLAG !== "number" ||
      typeof m.GSS_MECH_OID_KRB5 !== "number") {
      throw new SmartWireError("the npm package 'kerberos' has no initializeClient(), GSS_C_MUTUAL_FLAG or " +
        "GSS_MECH_OID_KRB5: use version 2.2 or later. No connection was opened");
    }
    return m as KerberosModule;
  },
};

/**
 * The service principal of the appliance: "netezza" on the host name. The
 * GSSAPI form is service@host; SSPI on Windows wants service/host.
 */
export function servicePrincipal(host: string, platform: string = kerberosLoader.platform): string {
  return platform === "win32" ? `netezza/${host}` : `netezza@${host}`;
}

/**
 * Make the common Kerberos failures clear. The most frequent one is a
 * missing or expired ticket: name kinit. Keep the GSSAPI text always.
 */
export function kerberosError(what: string, e: unknown): SmartWireError {
  const text = e instanceof Error ? e.message : String(e);
  let hint = "";
  if (/credentials cache|No credentials|not found in cache|credentials available|No Kerberos credentials/i.test(text)) {
    hint = "no Kerberos ticket: run kinit and try again. ";
  } else if (/expired/i.test(text)) {
    hint = "the Kerberos ticket has expired: run kinit and try again. ";
  } else if (/Server not found/i.test(text)) {
    hint = "the KDC does not know the principal netezza/<host>: connect with the appliance host name as its keytab " +
      "has it, never an IP address. ";
  } else if (/Clock skew/i.test(text)) {
    hint = "the clocks of this host and the KDC differ too much. ";
  }
  return new SmartWireError(`Kerberos ${what} failed: ${hint}${text}`, { cause: e });
}

// ---- GSS token surgery for the sendauth exchange ------------------------------
// gss_init_sec_context gives a GSS InitialContextToken:
//   0x60 <BER length> 0x06 <OID length> <mech OID> <2-byte token id> <AP-REQ>
// krb5_sendauth sends the bare AP-REQ. The server answers with a bare
// AP-REP, which goes back into a GSS token for the second step.

const OID_KRB5 = Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02]);

function berLength(buf: Buffer, pos: number): [number, number] {
  if (pos >= buf.length) throw new SmartWireError("Kerberos: truncated GSS token");
  const first = buf[pos++];
  if (!(first & 0x80)) return [first, pos];
  const count = first & 0x7f;
  if (count === 0 || count > 4 || pos + count > buf.length) throw new SmartWireError("Kerberos: bad GSS token length");
  let length = 0;
  for (let i = 0; i < count; i++) length = length * 256 + buf[pos++];
  return [length, pos];
}

/** The bare AP-REQ inside a GSS InitialContextToken. */
export function stripGss(token: Buffer): Buffer {
  if (token.length < 2 || token[0] !== 0x60) {
    throw new SmartWireError(`Kerberos: the GSS token starts with 0x${(token[0] ?? 0).toString(16).padStart(2, "0")}, ` +
      "not 0x60 (InitialContextToken)");
  }
  const [, afterLen] = berLength(token, 1);
  if (afterLen >= token.length || token[afterLen] !== 0x06) throw new SmartWireError("Kerberos: the GSS token has no mech OID");
  const [oidLen, afterOidLen] = berLength(token, afterLen + 1);
  const pos = afterOidLen + oidLen + 2; // the OID and the 2-byte token id
  if (pos >= token.length) throw new SmartWireError("Kerberos: truncated GSS token");
  // The AP-REQ tag check proves that the parse landed where it must.
  if (token[pos] !== 0x6e) {
    throw new SmartWireError(`Kerberos: the stripped token starts with 0x${token[pos].toString(16).padStart(2, "0")}, ` +
      "not the AP-REQ tag 0x6e");
  }
  return token.subarray(pos);
}

/** Put the bare AP-REP of the server back into a GSS token (RFC 1964). */
export function wrapGss(apRep: Buffer): Buffer {
  const inner = Buffer.concat([Buffer.from([0x06, OID_KRB5.length]), OID_KRB5, Buffer.from([0x02, 0x00]), apRep]);
  const n = inner.length;
  let len: Buffer;
  if (n < 0x80) len = Buffer.from([n]);
  else if (n <= 0xff) len = Buffer.from([0x81, n]);
  else if (n <= 0xffff) len = Buffer.from([0x82, n >> 8, n & 0xff]);
  else throw new SmartWireError(`Kerberos: the AP-REP of ${apRep.length} bytes is too long`);
  return Buffer.concat([Buffer.from([0x60]), len, inner]);
}
