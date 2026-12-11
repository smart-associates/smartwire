package smartwire

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"runtime"
	"strconv"
	"strings"

	krbclient "github.com/jcmturner/gokrb5/v8/client"
	krbconfig "github.com/jcmturner/gokrb5/v8/config"
	"github.com/jcmturner/gokrb5/v8/credentials"
	"github.com/jcmturner/gokrb5/v8/crypto"
	"github.com/jcmturner/gokrb5/v8/iana/chksumtype"
	"github.com/jcmturner/gokrb5/v8/iana/flags"
	"github.com/jcmturner/gokrb5/v8/iana/keyusage"
	"github.com/jcmturner/gokrb5/v8/keytab"
	"github.com/jcmturner/gokrb5/v8/messages"
	"github.com/jcmturner/gokrb5/v8/types"
)

// #979: Kerberos login, with no cgo. The driver builds the Kerberos AP-REQ
// with the pure-Go library gokrb5 (Apache-2.0) from the caller's ticket
// cache or keytab. The wire rules are those of the C, Python and JDBC
// drivers and of smartwire-drivers-program/PROTOCOL.md section 4:
//
//   - Auth code 2 (KRB5 sendauth): two length-prefixed strings, ONE ack
//     byte, the bare AP-REQ, an int32 status, then the bare AP-REP. Each
//     length counts only the bytes after it (not the HSV2 framing).
//   - Auth code 7 (GSS): a GSS InitialContextToken in normal handshake
//     framing, then 'R' + 8 (GSS_CONTINUE) rounds, then 'R' + 0.
//
// The driver announces ODBC (2), so NPS offers code 2, and its AP-REP lets
// the driver check the server. NPS 7.2 and 11.2 end a code 7 exchange with
// AUTH_OK and no AP-REP (#107). The driver needs mutual authentication, so it
// refuses that: the server did not prove its identity. Kerberos is opt in:
// the connection key kerberos=true. Then a password code or a bare AUTH_OK
// from the server is refused too, before any password is sent.

// krbService is the service part of the NPS principal, netezza/<host>. The
// sendauth exchange sends the same constant in plain text.
const krbService = "netezza"

// krbMaxField limits one length-prefixed field from the server.
const krbMaxField = 1 << 20

// krbOID is the DER body of the Kerberos 5 mechanism OID.
var krbOID = []byte{0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x02}

// krbTicket is a service ticket and what the driver needs to use it.
type krbTicket struct {
	tkt    messages.Ticket
	key    types.EncryptionKey
	crealm string
	cname  types.PrincipalName
}

// krbTicketFor gets a service ticket for spn. Tests replace it.
var krbTicketFor = defaultKrbTicket

// kerberosRequested reports the value of the connection key kerberos. The
// key was checked when the DSN was parsed.
func kerberosRequested(o values) bool {
	b, _ := strconv.ParseBool(o["kerberos"])
	return b
}

// checkKerberosConfig checks the Kerberos keys before any network I/O.
func checkKerberosConfig(o values) error {
	if v, ok := o["kerberos"]; ok {
		if _, err := strconv.ParseBool(v); err != nil {
			return fmterrorf("kerberos must be true or false, got %s", shownValue(v))
		}
	}
	kt, pr := o["krb5keytab"], o["krb5principal"]
	if kt != "" && pr == "" {
		return fmterrorf("krb5keytab needs krb5principal (the principal of the keytab entry, user@REALM)")
	}
	if (kt != "" || pr != "" || o["krb5ccache"] != "") && !kerberosRequested(o) {
		return fmterrorf("krb5ccache, krb5keytab and krb5principal need kerberos=true")
	}
	if kt != "" && o["krb5ccache"] != "" {
		return fmterrorf("give krb5ccache or krb5keytab, not both")
	}
	return nil
}

// krbGOOS is runtime.GOOS; tests replace it to check the Windows defaults.
var krbGOOS = runtime.GOOS

// krbConfigPath is the krb5.conf file: KRB5_CONFIG (the first file of a
// list), else the system default. PR #1034 review N3: Windows has no
// /etc/krb5.conf. There MIT Kerberos for Windows reads
// %ProgramData%\MIT\Kerberos5\krb5.ini, and a list uses ';' because ':'
// follows the drive letter.
func krbConfigPath() string {
	path := os.Getenv("KRB5_CONFIG")
	if krbGOOS == "windows" {
		if i := strings.IndexByte(path, ';'); i >= 0 {
			path = path[:i]
		}
		if path == "" {
			if base := os.Getenv("ProgramData"); base != "" {
				path = base + `\MIT\Kerberos5\krb5.ini`
			}
		}
		return path
	}
	if path == "" {
		path = "/etc/krb5.conf"
	}
	if i := strings.IndexByte(path, ':'); i > 1 { // a list: use the first file
		path = path[:i]
	}
	return path
}

// krbConfig loads krb5.conf from krbConfigPath. A missing file gives the
// defaults: a ticket in the cache still works with no KDC.
func krbConfig() (*krbconfig.Config, error) {
	path := krbConfigPath()
	if path == "" {
		elog.Debugf(chopPath(funName()), "no Kerberos configuration (KRB5_CONFIG and ProgramData are not set); the defaults apply")
		return krbconfig.New(), nil
	}
	if _, err := os.Stat(path); err != nil {
		elog.Debugf(chopPath(funName()), "no Kerberos configuration at %s (%v); the defaults apply", path, err)
		return krbconfig.New(), nil
	}
	cfg, err := krbconfig.Load(path)
	if err != nil {
		var ud krbconfig.UnsupportedDirective
		if errors.As(err, &ud) && cfg != nil {
			elog.Debugf(chopPath(funName()), "Kerberos configuration %s: %v (ignored)", path, err)
			return cfg, nil
		}
		return nil, fmt.Errorf("cannot read the Kerberos configuration %s: %v", path, err)
	}
	return cfg, nil
}

// ccachePath returns the file of the ticket cache: the key krb5ccache, else
// KRB5CCNAME, else /tmp/krb5cc_<uid>. Only a FILE cache can be read without
// the system Kerberos library.
func ccachePath(o values) (string, error) {
	name := o["krb5ccache"]
	from := "krb5ccache"
	if name == "" {
		name, from = os.Getenv("KRB5CCNAME"), "KRB5CCNAME"
	}
	if name == "" {
		// PR #1034 review N3: Windows has no uid (os.Getuid gives -1),
		// and its default caches (the LSA cache, the MIT API: cache) are
		// not files. Before, the driver looked for /tmp/krb5cc_-1.
		if krbGOOS == "windows" {
			return "", fmt.Errorf("on Windows the driver has no default ticket cache: it cannot read the Windows logon (LSA) cache or the MIT API: cache. Run kinit -c FILE:C:\\path\\krb5cc and set krb5ccache or KRB5CCNAME to that file")
		}
		return "/tmp/krb5cc_" + strconv.Itoa(os.Getuid()), nil
	}
	if i := strings.IndexByte(name, ':'); i > 1 {
		typ := strings.ToUpper(name[:i])
		if typ != "FILE" {
			return "", fmt.Errorf("the ticket cache %s (from %s) has type %s; the Go driver reads only a FILE cache: run kinit -c FILE:/path and set krb5ccache or KRB5CCNAME to that path", name, from, typ)
		}
		name = name[i+1:]
	}
	return name, nil
}

func defaultKrbTicket(o values, spn string) (*krbTicket, error) {
	cfg, err := krbConfig()
	if err != nil {
		return nil, err
	}
	var cl *krbclient.Client
	if ktPath := o["krb5keytab"]; ktPath != "" {
		kt, err := keytab.Load(ktPath)
		if err != nil {
			return nil, fmt.Errorf("cannot read the keytab %s: %v", ktPath, err)
		}
		user, realm := types.ParseSPNString(o["krb5principal"])
		if realm == "" {
			realm = cfg.LibDefaults.DefaultRealm
		}
		if realm == "" {
			return nil, fmt.Errorf("krb5principal %s has no realm, and krb5.conf has no default_realm", o["krb5principal"])
		}
		cl = krbclient.NewWithKeytab(user.PrincipalNameString(), realm, kt, cfg, krbclient.DisablePAFXFAST(true))
		if err := cl.Login(); err != nil {
			return nil, fmt.Errorf("Kerberos login with the keytab %s failed: %v", ktPath, err)
		}
	} else {
		path, err := ccachePath(o)
		if err != nil {
			return nil, err
		}
		cc, err := credentials.LoadCCache(path)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				return nil, fmt.Errorf("no Kerberos ticket: the ticket cache %s does not exist; run kinit and retry", path)
			}
			return nil, fmt.Errorf("cannot read the Kerberos ticket cache %s: %v", path, err)
		}
		if cl, err = krbclient.NewFromCCache(cc, cfg, krbclient.DisablePAFXFAST(true)); err != nil {
			return nil, fmt.Errorf("no usable Kerberos ticket in %s (%v); run kinit and retry", path, err)
		}
	}
	defer cl.Destroy()
	tkt, key, err := cl.GetServiceTicket(spn)
	if err != nil {
		hint := ""
		if strings.Contains(err.Error(), "expired") {
			hint = "; the ticket expired: run kinit and retry"
		}
		return nil, fmt.Errorf("cannot get a Kerberos service ticket for %s: %v%s; the host must be the appliance name that its keytab holds", spn, err, hint)
	}
	return &krbTicket{tkt: tkt, key: key, crealm: cl.Credentials.Domain(), cname: cl.Credentials.CName()}, nil
}

// krbSPN is the service principal of the appliance: netezza/<host>.
func krbSPN(host string) string {
	return krbService + "/" + strings.ToLower(strings.TrimSuffix(host, "."))
}

// krbAPReq is a built AP-REQ and the authenticator that the AP-REP must
// answer.
type krbAPReq struct {
	raw  []byte // the bare AP-REQ, [APPLICATION 14]
	auth types.Authenticator
	key  types.EncryptionKey
}

// gssFlagMutual is GSS_C_MUTUAL_FLAG in the RFC 4121 checksum.
const gssFlagMutual = 2

// buildAPReq builds the AP-REQ with ap-options mutual-required. With gss,
// the authenticator carries the RFC 4121 GSS checksum, as a GSS-API
// initiator sends it.
func buildAPReq(t *krbTicket, gss bool) (*krbAPReq, error) {
	auth, err := types.NewAuthenticator(t.crealm, t.cname)
	if err != nil {
		return nil, err
	}
	if gss {
		ck := make([]byte, 24)
		binary.LittleEndian.PutUint32(ck[:4], 16) // channel bindings: none
		binary.LittleEndian.PutUint32(ck[20:24], gssFlagMutual)
		auth.Cksum = types.Checksum{CksumType: chksumtype.GSSAPI, Checksum: ck}
	}
	req, err := messages.NewAPReq(t.tkt, t.key, auth)
	if err != nil {
		return nil, err
	}
	types.SetFlag(&req.APOptions, flags.APOptionMutualRequired)
	raw, err := req.Marshal()
	if err != nil {
		return nil, err
	}
	if len(raw) == 0 || raw[0] != 0x6e {
		return nil, fmt.Errorf("Kerberos: the built AP-REQ does not start with 0x6e")
	}
	return &krbAPReq{raw: raw, auth: auth, key: t.key}, nil
}

// verifyAPRep checks the server's bare AP-REP: it must decrypt with the
// session key and echo the time of our authenticator (RFC 4120 3.2.5).
// Only the holder of the service key can make it, so this is the proof of
// the server's identity. Any failure is fatal: a rogue server can send any
// bytes tagged 0x6f.
func verifyAPRep(req *krbAPReq, rep []byte) error {
	if len(rep) == 0 || rep[0] != 0x6f {
		first := -1
		if len(rep) > 0 {
			first = int(rep[0])
		}
		if first == 0x7e {
			return fmt.Errorf("Kerberos: the server sent a KRB-ERROR where the AP-REP must be; the server is not authenticated")
		}
		return fmt.Errorf("Kerberos: expected a bare AP-REP (tag 0x6f), got %d bytes starting 0x%02x; the server is not authenticated", len(rep), first&0xff)
	}
	var ap messages.APRep
	if err := ap.Unmarshal(rep); err != nil {
		return fmt.Errorf("Kerberos: the AP-REP does not parse (%v); the server is not authenticated", err)
	}
	plain, err := crypto.DecryptEncPart(ap.EncPart, req.key, keyusage.AP_REP_ENCPART)
	if err != nil {
		return fmt.Errorf("Kerberos: the AP-REP does not decrypt with the session key (%v); the server is not authenticated", err)
	}
	var part messages.EncAPRepPart
	if err := part.Unmarshal(plain); err != nil {
		return fmt.Errorf("Kerberos: the AP-REP content does not parse (%v); the server is not authenticated", err)
	}
	if part.CTime.Unix() != req.auth.CTime.Unix() || part.Cusec != req.auth.Cusec {
		return fmt.Errorf("Kerberos: the AP-REP does not answer this AP-REQ (time %v.%06d, want %v.%06d); the server is not authenticated",
			part.CTime.Unix(), part.Cusec, req.auth.CTime.Unix(), req.auth.Cusec)
	}
	return nil
}

// gssWrap puts a bare Kerberos token in a GSS token (RFC 2743 3.1):
// 0x60, the length, the mechanism OID, the 2-byte token id, the token.
func gssWrap(tokID [2]byte, inner []byte) []byte {
	body := append([]byte{0x06, byte(len(krbOID))}, krbOID...)
	body = append(body, tokID[0], tokID[1])
	body = append(body, inner...)
	return append(append([]byte{0x60}, derLen(len(body))...), body...)
}

func derLen(n int) []byte {
	switch {
	case n < 0x80:
		return []byte{byte(n)}
	case n <= 0xff:
		return []byte{0x81, byte(n)}
	case n <= 0xffff:
		return []byte{0x82, byte(n >> 8), byte(n)}
	default:
		return []byte{0x83, byte(n >> 16), byte(n >> 8), byte(n)}
	}
}

// gssUnwrap returns the bare token inside a GSS token with the token id
// want. It parses the BER lengths; it never skips a fixed offset.
func gssUnwrap(tok []byte, want [2]byte) ([]byte, error) {
	if len(tok) < 2 || tok[0] != 0x60 {
		return nil, fmt.Errorf("Kerberos: the GSS token does not start with 0x60")
	}
	_, pos, err := berLen(tok, 1)
	if err != nil {
		return nil, err
	}
	if pos >= len(tok) || tok[pos] != 0x06 {
		return nil, fmt.Errorf("Kerberos: the GSS token has no mechanism OID")
	}
	oidLen, pos, err := berLen(tok, pos+1)
	if err != nil {
		return nil, err
	}
	if pos+oidLen+2 > len(tok) || !bytes.Equal(tok[pos:pos+oidLen], krbOID) {
		return nil, fmt.Errorf("Kerberos: the GSS token is not a Kerberos 5 token")
	}
	pos += oidLen
	if tok[pos] != want[0] || tok[pos+1] != want[1] {
		return nil, fmt.Errorf("Kerberos: GSS token id %02x%02x, want %02x%02x", tok[pos], tok[pos+1], want[0], want[1])
	}
	return tok[pos+2:], nil
}

func berLen(b []byte, pos int) (int, int, error) {
	if pos >= len(b) {
		return 0, pos, fmt.Errorf("Kerberos: truncated GSS token")
	}
	first := b[pos]
	pos++
	if first&0x80 == 0 {
		return int(first), pos, nil
	}
	n := int(first & 0x7f)
	if n == 0 || n > 4 || pos+n > len(b) {
		return 0, pos, fmt.Errorf("Kerberos: bad length in the GSS token")
	}
	l := 0
	for i := 0; i < n; i++ {
		l = l<<8 | int(b[pos+i])
	}
	return l, pos + n, nil
}

var (
	gssTokAPReq = [2]byte{0x01, 0x00}
	gssTokAPRep = [2]byte{0x02, 0x00}
)

// writeLP writes a field whose int32 length counts only the bytes after it
// (the sendauth convention; the HSV2 framing counts the length too).
func (cn *conn) writeLP(payload []byte) error {
	b := make([]byte, 4, 4+len(payload))
	binary.BigEndian.PutUint32(b, uint32(len(payload)))
	_, err := cn.c.Write(append(b, payload...))
	return err
}

// readLP reads one field in the sendauth convention.
func (cn *conn) readLP() ([]byte, error) {
	x, err := cn.recv_n_bytes(4)
	if err != nil {
		return nil, err
	}
	n := int(int32(binary.BigEndian.Uint32(x)))
	if n < 0 || n > krbMaxField {
		return nil, fmt.Errorf("Kerberos: implausible field length %d from the server", n)
	}
	if n == 0 {
		return nil, nil
	}
	return cn.recv_n_bytes(n)
}

// krbLogin runs the exchange for auth code 2 or 7, then reads the server's
// 'R' + AUTH_OK. The caller reads the rest (K, Z).
func (cn *conn) krbLogin(o values, code int) error {
	host := o["host"]
	spn := krbSPN(host)
	// Every Kerberos step that can fail runs before the first byte goes
	// out, so the server never gets a part of a token.
	t, err := krbTicketFor(o, spn)
	if err != nil {
		return err
	}
	req, err := buildAPReq(t, code == AUTH_REQ_GSS)
	if err != nil {
		return fmt.Errorf("Kerberos: cannot build the AP-REQ for %s: %v", spn, err)
	}
	if code == AUTH_REQ_KRB5 {
		err = cn.krbSendauth(req)
	} else {
		err = cn.krbGSS(req)
	}
	if err != nil {
		return err
	}
	elog.Infoln(chopPath(funName()), "Kerberos login done; the AP-REP of", spn, "is verified")
	return nil
}

// krbSendauth is auth code 2 (PROTOCOL.md "KRB5 (auth code 2)").
func (cn *conn) krbSendauth(req *krbAPReq) error {
	if err := cn.writeLP([]byte("KRB5_SENDAUTH_V1.0\x00")); err != nil {
		return err
	}
	if err := cn.writeLP([]byte(krbService + "\x00")); err != nil {
		return err
	}
	// ONE ack byte comes before the server reads the AP-REQ. A client that
	// skips it is one byte out of step and then waits forever.
	ack, err := cn.recvSingleByte()
	if err != nil {
		return err
	}
	if ack != 0 {
		return fmt.Errorf("Kerberos: the server refused the sendauth strings (ack byte 0x%02x); Kerberos may be off for this user or database", ack)
	}
	if err := cn.writeLP(req.raw); err != nil {
		return err
	}
	x, err := cn.recv_n_bytes(4)
	if err != nil {
		return err
	}
	if status := int32(binary.BigEndian.Uint32(x)); status != 0 {
		return fmt.Errorf("Kerberos: the server refused the AP-REQ (status %d); the ticket is for the wrong principal, or the appliance keytab does not match the KDC", status)
	}
	rep, err := cn.readLP()
	if err != nil {
		return err
	}
	if err := verifyAPRep(req, rep); err != nil {
		return err
	}
	return cn.krbExpectAuthOK()
}

// krbGSS is auth code 7. AUTH_OK counts only after a verified AP-REP.
func (cn *conn) krbGSS(req *krbAPReq) error {
	w := cn.writeBuf(0)
	w.bytes(gssWrap(gssTokAPReq, req.raw))
	if err := cn.sendSecret(w); err != nil {
		return err
	}
	verified := false
	for round := 0; ; round++ {
		code, err := cn.krbReadAuthCode()
		if err != nil {
			return err
		}
		switch code {
		case AUTH_REQ_OK:
			if !verified {
				// Measured on NPS 7.2 and 11.2 (#107): the GSS exchange ends
				// with AUTH_OK and no AP-REP. The server did not prove its
				// identity, and kerberos=true asks for that proof.
				cn.bad = true
				return fmt.Errorf("Kerberos (GSS, auth code 7): the server sent AUTH_OK without an AP-REP, so it did not prove its identity; the driver refuses the connection. The driver announces ODBC, which gets auth code 2: check NZGO_CLIENT_TYPE")
			}
			return nil
		case AUTH_REQ_GSS_CONT:
			if round > 4 || verified {
				return fmt.Errorf("Kerberos (GSS): unexpected extra GSS_CONTINUE round")
			}
			tok, err := cn.readLP()
			if err != nil {
				return err
			}
			rep, err := gssUnwrap(tok, gssTokAPRep)
			if err != nil {
				return err
			}
			if err := verifyAPRep(req, rep); err != nil {
				return err
			}
			verified = true
		default:
			return fmt.Errorf("Kerberos (GSS): unexpected auth code %d (want 8 or 0)", code)
		}
	}
}

// krbReadAuthCode reads 'R' + int32. An 'E' gives the server text.
func (cn *conn) krbReadAuthCode() (int, error) {
	t, err := cn.recvSingleByte()
	if err != nil {
		return 0, err
	}
	if t == 'E' {
		msg, rerr := cn.recvHandshakeError(nil)
		if msg == "" && rerr != nil {
			return 0, rerr
		}
		cn.bad = true
		return 0, fmt.Errorf("Kerberos: the server refused the login: %s", msg)
	}
	if t != 'R' {
		return 0, fmt.Errorf("Kerberos: the server sent %q where 'R' must come", t)
	}
	x, err := cn.recv_n_bytes(4)
	if err != nil {
		return 0, err
	}
	return int(int32(binary.BigEndian.Uint32(x))), nil
}

// krbExpectAuthOK reads the 'R' + AUTH_OK that ends the exchange.
func (cn *conn) krbExpectAuthOK() error {
	code, err := cn.krbReadAuthCode()
	if err != nil {
		return err
	}
	if code != AUTH_REQ_OK {
		return fmt.Errorf("Kerberos: the server sent auth code %d after the AP-REP, want 0 (AUTH_OK)", code)
	}
	return nil
}
