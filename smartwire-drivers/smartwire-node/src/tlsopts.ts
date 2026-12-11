// TLS of the session socket: the options, the certificate check and the
// error texts. TLS 1.2 is the floor; the OpenSSL security level is 1.

import * as fs from "node:fs";
import * as net from "node:net";
import * as tls from "node:tls";
import { SmartWireError } from "./errors";
import type { Logger, SslVerify } from "./types";

export interface TlsChoice {
  /** The check of a TLS session. */
  mode: SslVerify;
  /** True when the caller asked for a check: TLS is then demanded. */
  explicit: boolean;
  /** PEM bytes of the trust anchors, or undefined for the system store. */
  ca: Buffer | undefined;
}

/**
 * Check sslVerify and sslRootCert before any network I/O. An empty or a
 * wrong value fails; it never weakens the check. The default is "full"
 * (Node's normal check), or "ca" when sslRootCert names the appliance
 * certificate (a stock appliance certificate has no host name to match).
 */
export function checkTlsOptions(sslVerify: unknown, sslRootCert: unknown): TlsChoice {
  let mode: SslVerify | undefined;
  if (sslVerify !== undefined) {
    const v = typeof sslVerify === "string" ? sslVerify.trim().toLowerCase() : undefined;
    if (v !== "none" && v !== "ca" && v !== "full") {
      throw new SmartWireError('sslVerify must be "full", "ca" or "none"; no connection was opened');
    }
    mode = v;
  }
  let ca: Buffer | undefined;
  if (sslRootCert !== undefined) {
    if (Buffer.isBuffer(sslRootCert)) {
      ca = sslRootCert;
    } else if (typeof sslRootCert === "string" && sslRootCert.trim() !== "") {
      if (sslRootCert.includes("-----BEGIN")) {
        ca = Buffer.from(sslRootCert, "utf8");
      } else {
        try {
          ca = fs.readFileSync(sslRootCert);
        } catch (e) {
          throw new SmartWireError(`sslRootCert ${JSON.stringify(sslRootCert)} could not be read: ${(e as Error).message}; ` +
            "no connection was opened");
        }
      }
    } else {
      throw new SmartWireError("sslRootCert must be PEM text, a Buffer or the path of a PEM file; no connection was opened");
    }
    if (!ca.toString("latin1").includes("-----BEGIN CERTIFICATE-----")) {
      throw new SmartWireError("sslRootCert holds no PEM certificate; no connection was opened");
    }
    // Naming a certificate to trust and then not checking against it is
    // never what anyone means.
    if (mode === "none") {
      throw new SmartWireError('sslRootCert with sslVerify "none" is a contradiction; no connection was opened');
    }
  }
  const explicit = (mode !== undefined && mode !== "none") || ca !== undefined;
  return { mode: mode ?? (ca !== undefined ? "ca" : "full"), explicit, ca };
}

let unverifiedWarned = false;

/** The options of tls.connect on the session socket. */
export function tlsConnectOptions(raw: net.Socket, host: string, choice: TlsChoice, log: Logger): tls.ConnectionOptions {
  const opts: tls.ConnectionOptions & { allowPartialTrustChain?: boolean } = {
    socket: raw,
    minVersion: "TLSv1.2",
    // NPS 7.2 negotiates the static-RSA suite AES256-SHA256, which some
    // system policies leave out of DEFAULT; name it. The forward-secrecy
    // check below warns about it.
    ciphers: `${tls.DEFAULT_CIPHERS}:AES256-SHA256:@SECLEVEL=1`,
  };
  if (!net.isIP(host)) opts.servername = host;
  if (choice.mode === "none") {
    opts.rejectUnauthorized = false;
    if (!unverifiedWarned) {
      // Once per process: a pool must not bury the log.
      unverifiedWarned = true;
      log.warn("smartwire: TLS encrypts this connection but does NOT check the server certificate, so it is " +
        "not protected against an active attacker. Set sslRootCert to the appliance certificate.");
    }
    return opts;
  }
  opts.rejectUnauthorized = true;
  if (choice.ca !== undefined) {
    opts.ca = choice.ca;
    // The pinned certificate is a trust anchor in its own right: an
    // appliance leaf can come from a CA that the appliance does not send.
    // (Node 22.9 and later; an older Node fails closed on such a chain.)
    opts.allowPartialTrustChain = true;
  }
  if (choice.mode === "ca") {
    opts.checkServerIdentity = () => undefined;
  } else {
    // "full": check the name against the host that the caller gave. With an
    // IP host there is no servername (SNI takes no IP), and Node then checks
    // against "localhost": a certificate for "localhost" passed for any IP.
    opts.checkServerIdentity = (_name, cert) => tls.checkServerIdentity(host, cert);
  }
  return opts;
}

/** True when the session has forward secrecy (TLS 1.3, or an ephemeral DH exchange). */
export function forwardSecret(protocol: string | null, cipher: string | undefined): boolean {
  if (protocol === "TLSv1.3") return true;
  const c = (cipher ?? "").toUpperCase();
  return c.startsWith("ECDHE-") || c.startsWith("DHE-") || c.startsWith("EDH-");
}

const VERSION_CODES = new Set(["ERR_SSL_UNSUPPORTED_PROTOCOL", "ERR_SSL_TLSV1_ALERT_PROTOCOL_VERSION",
  "ERR_SSL_NO_PROTOCOLS_AVAILABLE"]);
const NOT_TLS_CODES = new Set(["ERR_SSL_WRONG_VERSION_NUMBER", "ERR_SSL_PACKET_LENGTH_TOO_LONG",
  "ERR_SSL_HTTP_REQUEST", "ERR_SSL_UNKNOWN_PROTOCOL", "ERR_SSL_RECORD_LAYER_FAILURE"]);
const CERT_CODES = new Set(["DEPTH_ZERO_SELF_SIGNED_CERT", "SELF_SIGNED_CERT_IN_CHAIN",
  "UNABLE_TO_VERIFY_LEAF_SIGNATURE", "UNABLE_TO_GET_ISSUER_CERT_LOCALLY", "CERT_HAS_EXPIRED",
  "ERR_TLS_CERT_ALTNAME_INVALID", "CERT_NOT_YET_VALID", "CERT_SIGNATURE_FAILURE"]);

/** The driver error of a failed TLS handshake. The connection never goes on in cleartext. */
export function tlsError(e: NodeJS.ErrnoException): SmartWireError {
  const code = e.code ?? "";
  if (VERSION_CODES.has(code)) {
    return new SmartWireError(`TLS handshake failed: the server offers no TLS 1.2 or newer (${e.message}); ` +
      "set enable_tls_v12 = true in postgresql.conf (NPS 7.x) and restart", { cause: e });
  }
  if (NOT_TLS_CODES.has(code)) {
    return new SmartWireError(`TLS handshake failed: the server answered with non-TLS bytes after accepting TLS ` +
      `(${e.message}); check the host and port`, { cause: e });
  }
  if (CERT_CODES.has(code)) {
    return new SmartWireError(`TLS certificate check failed: ${e.message} (${code}). Set sslRootCert to the ` +
      "appliance certificate (<data-dir>/security/server-cert.pem); a stock appliance certificate needs " +
      'sslVerify "ca", because it has no host name that a check can match', { cause: e });
  }
  return new SmartWireError(`TLS handshake failed: ${e.message}`, { cause: e });
}
