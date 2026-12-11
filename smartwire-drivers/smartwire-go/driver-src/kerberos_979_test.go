package smartwire

// Offline tests for the Kerberos login of #979. A fake NPS server on a
// net.Pipe plays the appliance side of the exchange with real Kerberos
// crypto: the test makes a service keytab and a service ticket with gokrb5,
// so no KDC and no appliance are needed.

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/jcmturner/gofork/encoding/asn1"
	"github.com/jcmturner/gokrb5/v8/asn1tools"
	"github.com/jcmturner/gokrb5/v8/crypto"
	"github.com/jcmturner/gokrb5/v8/iana/asnAppTag"
	"github.com/jcmturner/gokrb5/v8/iana/chksumtype"
	"github.com/jcmturner/gokrb5/v8/iana/etypeID"
	"github.com/jcmturner/gokrb5/v8/iana/flags"
	"github.com/jcmturner/gokrb5/v8/iana/keyusage"
	"github.com/jcmturner/gokrb5/v8/iana/msgtype"
	"github.com/jcmturner/gokrb5/v8/iana/nametype"
	"github.com/jcmturner/gokrb5/v8/keytab"
	"github.com/jcmturner/gokrb5/v8/messages"
	"github.com/jcmturner/gokrb5/v8/types"
)

const (
	krbTestHost  = "NPS.Example.Test"
	krbTestRealm = "EXAMPLE.TEST"
)

// krbFixture makes a service keytab and a ticket for netezza/<host>.
func krbFixture(t *testing.T) (*keytab.Keytab, *krbTicket) {
	t.Helper()
	kt := keytab.New()
	spn := krbSPN(krbTestHost)
	if err := kt.AddEntry(spn, krbTestRealm, "service-secret", time.Now(), 1, etypeID.AES256_CTS_HMAC_SHA1_96); err != nil {
		t.Fatal(err)
	}
	cname := types.NewPrincipalName(nametype.KRB_NT_PRINCIPAL, "adam")
	sname := types.NewPrincipalName(nametype.KRB_NT_SRV_HST, spn)
	now := time.Now().UTC()
	tkt, key, err := messages.NewTicket(cname, krbTestRealm, sname, krbTestRealm, types.NewKrbFlags(), kt,
		etypeID.AES256_CTS_HMAC_SHA1_96, 1, now, now, now.Add(time.Hour), now.Add(time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	return kt, &krbTicket{tkt: tkt, key: key, crealm: krbTestRealm, cname: cname}
}

// useTicket makes the driver use tk and records the SPN that it asked for.
func useTicket(t *testing.T, tk *krbTicket, err error) *string {
	old := krbTicketFor
	t.Cleanup(func() { krbTicketFor = old })
	var asked string
	krbTicketFor = func(_ values, spn string) (*krbTicket, error) {
		asked = spn
		return tk, err
	}
	return &asked
}

// serverAPRep checks the AP-REQ like the appliance and answers with an
// AP-REP. mutate may change the reply part before it is encrypted.
func serverAPRep(t *testing.T, kt *keytab.Keytab, raw []byte, mutate func(*messages.EncAPRepPart, *types.EncryptionKey)) ([]byte, *messages.APReq) {
	var req messages.APReq
	if err := req.Unmarshal(raw); err != nil {
		t.Errorf("server: AP-REQ: %v", err)
		return nil, nil
	}
	if err := req.Ticket.DecryptEncPart(kt, nil); err != nil {
		t.Errorf("server: ticket: %v", err)
		return nil, nil
	}
	key := req.Ticket.DecryptedEncPart.Key
	if err := req.DecryptAuthenticator(key); err != nil {
		t.Errorf("server: authenticator: %v", err)
		return nil, nil
	}
	part := messages.EncAPRepPart{CTime: req.Authenticator.CTime, Cusec: req.Authenticator.Cusec}
	if mutate != nil {
		mutate(&part, &key)
	}
	type encPart struct {
		CTime time.Time `asn1:"generalized,explicit,tag:0"`
		Cusec int       `asn1:"explicit,tag:1"`
	}
	pb, err := asn1.Marshal(encPart{part.CTime, part.Cusec})
	if err != nil {
		t.Fatal(err)
	}
	pb = asn1tools.AddASNAppTag(pb, asnAppTag.EncAPRepPart)
	ed, err := crypto.GetEncryptedData(pb, key, keyusage.AP_REP_ENCPART, 0)
	if err != nil {
		t.Fatal(err)
	}
	rb, err := asn1.Marshal(messages.APRep{PVNO: 5, MsgType: msgtype.KRB_AP_REP, EncPart: ed})
	if err != nil {
		t.Fatal(err)
	}
	return asn1tools.AddASNAppTag(rb, asnAppTag.APREP), &req
}

func readLPfrom(c net.Conn) ([]byte, error) {
	var n [4]byte
	if _, err := io.ReadFull(c, n[:]); err != nil {
		return nil, err
	}
	b := make([]byte, binary.BigEndian.Uint32(n[:]))
	_, err := io.ReadFull(c, b)
	return b, err
}

func lp(b []byte) []byte { return append(be32(len(b)), b...) }

// authEnd is 'R' + AUTH_OK, the BackendKeyData and ReadyForQuery as NPS
// sends them after a login.
func authEnd() []byte {
	k := append([]byte{'K'}, make([]byte, 8)...)
	k = append(k, 0, 0, 0, 7, 0, 0, 0, 9)
	z := append([]byte{'Z'}, make([]byte, 8)...)
	return wireJoin([]byte{'R', 0, 0, 0, 0}, k, z)
}

// krbAuth runs Conn_authenticate with kerberos=true against server.
func krbAuth(t *testing.T, extra values, server func(net.Conn)) (*conn, bool, error) {
	t.Helper()
	elog.Initialize("OFF", "", "")
	cli, srv := net.Pipe()
	go func() {
		defer srv.Close()
		server(srv)
	}()
	cn := &conn{c: cli}
	o := values{"host": krbTestHost, "user": "adam", "kerberos": "true", "password": "never-sent"}
	for k, v := range extra {
		o[k] = v
	}
	type result struct {
		ok  bool
		err error
	}
	done := make(chan result, 1)
	go func() {
		var r result
		r.err = func() (err error) {
			defer cn.errRecover(&err)
			r.ok, err = cn.Conn_authenticate(o)
			return err
		}()
		done <- r
	}()
	select {
	case r := <-done:
		cli.Close()
		return cn, r.ok, r.err
	case <-time.After(5 * time.Second):
		cli.Close()
		t.Fatalf("Conn_authenticate did not return within 5 s")
	}
	return nil, false, nil
}

// sendauthServer plays auth code 2. ack and status are the bytes the server
// sends; mutate changes the AP-REP.
func sendauthServer(t *testing.T, kt *keytab.Keytab, ack byte, status int, mutate func(*messages.EncAPRepPart, *types.EncryptionKey), gotReq **messages.APReq) func(net.Conn) {
	return func(s net.Conn) {
		s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_KRB5})
		v, err := readLPfrom(s)
		if err != nil || string(v) != "KRB5_SENDAUTH_V1.0\x00" || len(v) != 19 {
			t.Errorf("server: version string %q %v", v, err)
			return
		}
		svc, err := readLPfrom(s)
		if err != nil || string(svc) != "netezza\x00" || len(svc) != 8 {
			t.Errorf("server: service string %q %v", svc, err)
			return
		}
		s.Write([]byte{ack})
		if ack != 0 {
			return
		}
		raw, err := readLPfrom(s)
		if err != nil {
			t.Errorf("server: AP-REQ read: %v", err)
			return
		}
		rep, req := serverAPRep(t, kt, raw, mutate)
		if gotReq != nil {
			*gotReq = req
		}
		s.Write(be32(status))
		if status != 0 {
			return
		}
		s.Write(lp(rep))
		s.Write(authEnd())
	}
}

func TestKerberosSendauthLogin979(t *testing.T) {
	kt, tk := krbFixture(t)
	asked := useTicket(t, tk, nil)
	var req *messages.APReq
	cn, ok, err := krbAuth(t, nil, sendauthServer(t, kt, 0, 0, nil, &req))
	if !ok || err != nil || cn.bad {
		t.Fatalf("ok=%v err=%v bad=%v", ok, err, cn.bad)
	}
	if *asked != "netezza/nps.example.test" {
		t.Errorf("SPN %q, want netezza/nps.example.test", *asked)
	}
	if req == nil || !types.IsFlagSet(&req.APOptions, flags.APOptionMutualRequired) {
		t.Errorf("the AP-REQ does not ask for mutual authentication")
	}
	if !cn.haveCancelKey || cn.processID != 7 {
		t.Errorf("the session after the login was not read: key=%v pid=%d", cn.haveCancelKey, cn.processID)
	}
}

// A server that cannot decrypt the AP-REQ cannot make a valid AP-REP. Each
// forged answer must fail the login.
func TestKerberosForgedAPRepIsRefused979(t *testing.T) {
	kt, tk := krbFixture(t)
	useTicket(t, tk, nil)
	for name, mutate := range map[string]func(*messages.EncAPRepPart, *types.EncryptionKey){
		"other key": func(_ *messages.EncAPRepPart, k *types.EncryptionKey) {
			k.KeyValue = bytes.Repeat([]byte{7}, len(k.KeyValue))
		},
		"other time": func(p *messages.EncAPRepPart, _ *types.EncryptionKey) { p.CTime = p.CTime.Add(-time.Minute) },
		"other usec": func(p *messages.EncAPRepPart, _ *types.EncryptionKey) { p.Cusec = (p.Cusec + 1) % 1000000 },
	} {
		cn, ok, err := krbAuth(t, nil, sendauthServer(t, kt, 0, 0, mutate, nil))
		if ok || err == nil || !strings.Contains(err.Error(), "not authenticated") || !cn.bad {
			t.Errorf("%s: ok=%v err=%v bad=%v", name, ok, err, cn.bad)
		}
	}
	// Bytes tagged 0x6f that are no AP-REP.
	cn, ok, err := krbAuth(t, nil, func(s net.Conn) {
		s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_KRB5})
		readLPfrom(s)
		readLPfrom(s)
		s.Write([]byte{0})
		readLPfrom(s)
		s.Write(be32(0))
		s.Write(lp([]byte{0x6f, 0x03, 0x30, 0x01, 0x00}))
		s.Write(authEnd())
	})
	if ok || err == nil || !strings.Contains(err.Error(), "not authenticated") || !cn.bad {
		t.Errorf("junk AP-REP: ok=%v err=%v", ok, err)
	}
}

func TestKerberosAckAndStatusAreChecked979(t *testing.T) {
	kt, tk := krbFixture(t)
	useTicket(t, tk, nil)
	if _, ok, err := krbAuth(t, nil, sendauthServer(t, kt, 1, 0, nil, nil)); ok || err == nil || !strings.Contains(err.Error(), "ack byte") {
		t.Errorf("ack 1: ok=%v err=%v", ok, err)
	}
	if _, ok, err := krbAuth(t, nil, sendauthServer(t, kt, 0, 5, nil, nil)); ok || err == nil || !strings.Contains(err.Error(), "status 5") {
		t.Errorf("status 5: ok=%v err=%v", ok, err)
	}
}

// Auth code 7: NPS 7.2 and 11.2 send AUTH_OK with no AP-REP. The server did
// not prove its identity: refused.
func TestKerberosGSSWithoutAPRepIsRefused979(t *testing.T) {
	_, tk := krbFixture(t)
	useTicket(t, tk, nil)
	var tok []byte
	cn, ok, err := krbAuth(t, nil, func(s net.Conn) {
		s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_GSS})
		var n [4]byte
		io.ReadFull(s, n[:]) // handshake framing: the length counts itself
		tok = make([]byte, binary.BigEndian.Uint32(n[:])-4)
		io.ReadFull(s, tok)
		s.Write(authEnd())
	})
	if ok || err == nil || !strings.Contains(err.Error(), "without an AP-REP") || !cn.bad {
		t.Fatalf("ok=%v err=%v bad=%v", ok, err, cn.bad)
	}
	inner, uerr := gssUnwrap(tok, gssTokAPReq)
	if uerr != nil || inner[0] != 0x6e {
		t.Fatalf("the GSS token is not a wrapped AP-REQ: %v", uerr)
	}
}

// Auth code 7 with a GSS_CONTINUE round that carries a valid AP-REP: the
// login works, and the authenticator carries the GSS checksum.
func TestKerberosGSSWithAPRep979(t *testing.T) {
	kt, tk := krbFixture(t)
	useTicket(t, tk, nil)
	var cksum int32
	cn, ok, err := krbAuth(t, nil, func(s net.Conn) {
		s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_GSS})
		var n [4]byte
		io.ReadFull(s, n[:])
		tok := make([]byte, binary.BigEndian.Uint32(n[:])-4)
		io.ReadFull(s, tok)
		inner, err := gssUnwrap(tok, gssTokAPReq)
		if err != nil {
			t.Errorf("server: %v", err)
			return
		}
		rep, req := serverAPRep(t, kt, inner, nil)
		if req != nil {
			cksum = req.Authenticator.Cksum.CksumType
		}
		s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_GSS_CONT})
		s.Write(lp(gssWrap(gssTokAPRep, rep)))
		s.Write(authEnd())
	})
	if !ok || err != nil || cn.bad {
		t.Fatalf("ok=%v err=%v bad=%v", ok, err, cn.bad)
	}
	if cksum != chksumtype.GSSAPI {
		t.Errorf("checksum type %d, want the GSS checksum %d", cksum, chksumtype.GSSAPI)
	}
}

// With kerberos=true, a password code or a bare AUTH_OK is refused, and no
// password byte goes out.
func TestKerberosRequestedRefusesDowngrade979(t *testing.T) {
	_, tk := krbFixture(t)
	useTicket(t, tk, nil)
	// PR #1034 review N6: AUTH_REQ_CRYPT is a password code too.
	for _, code := range []byte{AUTH_REQ_PASSWORD, AUTH_REQ_CRYPT, AUTH_REQ_MD5, AUTH_REQ_SHA256, AUTH_REQ_OK} {
		got := make(chan []byte, 1)
		_, ok, err := krbAuth(t, nil, func(s net.Conn) {
			msg := []byte{'R', 0, 0, 0, code}
			if code == AUTH_REQ_CRYPT || code == AUTH_REQ_MD5 || code == AUTH_REQ_SHA256 {
				msg = append(msg, 's', 'a') // the salt
			}
			s.Write(msg)
			s.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
			b, _ := io.ReadAll(s)
			got <- b
		})
		if ok || err == nil || !strings.Contains(err.Error(), "kerberos=true") {
			t.Errorf("code %d: ok=%v err=%v", code, ok, err)
		}
		if b := <-got; len(b) != 0 {
			t.Errorf("code %d: the driver sent %d bytes (a password?)", code, len(b))
		}
	}
}

// A ticket that cannot be had fails before any byte goes to the server.
func TestKerberosNoTicketSendsNothing979(t *testing.T) {
	useTicket(t, nil, errors.New("no Kerberos ticket: the ticket cache /x does not exist; run kinit and retry"))
	got := make(chan []byte, 1)
	_, ok, err := krbAuth(t, nil, func(s net.Conn) {
		s.Write([]byte{'R', 0, 0, 0, AUTH_REQ_KRB5})
		s.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
		b, _ := io.ReadAll(s)
		got <- b
	})
	if ok || err == nil || !strings.Contains(err.Error(), "kinit") {
		t.Fatalf("ok=%v err=%v", ok, err)
	}
	if b := <-got; len(b) != 0 {
		t.Fatalf("the driver sent %q before it had a ticket", b)
	}
}

func TestKerberosKeysCheckedBeforeDial979(t *testing.T) {
	for dsn, want := range map[string]string{
		"host=h kerberos=maybe":                                              "kerberos must be true or false",
		"host=h kerberos=true krb5keytab=/k":                                 "needs krb5principal",
		"host=h krb5ccache=/tmp/x":                                           "need kerberos=true",
		"host=h kerberos=true krb5ccache=/a krb5keytab=/k krb5principal=u@R": "not both",
	} {
		if _, err := NewConnector(dsn); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%q: err=%v, want %q", dsn, err, want)
		}
	}
	for _, ok := range []string{"host=h kerberos=true", "host=h kerberos=false", "host=h kerberos=true krb5ccache=/tmp/c"} {
		if _, err := NewConnector(ok); err != nil {
			t.Errorf("%q: %v", ok, err)
		}
	}
	for _, k := range []string{"kerberos", "krb5ccache", "krb5keytab", "krb5principal"} {
		if !isDriverSetting(k) {
			t.Errorf("%s would go to the server", k)
		}
	}
}

func TestKerberosCCachePath979(t *testing.T) {
	t.Setenv("KRB5CCNAME", "FILE:/tmp/krb5cc_x")
	if p, err := ccachePath(values{}); err != nil || p != "/tmp/krb5cc_x" {
		t.Errorf("FILE: got %q %v", p, err)
	}
	if p, err := ccachePath(values{"krb5ccache": "/tmp/own"}); err != nil || p != "/tmp/own" {
		t.Errorf("key: got %q %v", p, err)
	}
	for _, v := range []string{"KEYRING:persistent:0", "KCM:", "API:x", "MEMORY:x"} {
		t.Setenv("KRB5CCNAME", v)
		if _, err := ccachePath(values{}); err == nil || !strings.Contains(err.Error(), "FILE cache") {
			t.Errorf("%s: err=%v", v, err)
		}
	}
}

func TestGSSWrapRoundTrip979(t *testing.T) {
	for _, n := range []int{1, 100, 300, 70000} {
		in := bytes.Repeat([]byte{0x6e}, n)
		out, err := gssUnwrap(gssWrap(gssTokAPReq, in), gssTokAPReq)
		if err != nil || !bytes.Equal(out, in) {
			t.Errorf("%d bytes: %v", n, err)
		}
	}
	if _, err := gssUnwrap(gssWrap(gssTokAPRep, []byte{1}), gssTokAPReq); err == nil {
		t.Errorf("a wrong token id was accepted")
	}
	for _, bad := range [][]byte{nil, {0x61, 0}, {0x60, 0x85, 1}, {0x60, 3, 0x07, 0, 0}} {
		if _, err := gssUnwrap(bad, gssTokAPReq); err == nil {
			t.Errorf("% x was accepted", bad)
		}
	}
}

// PR #1034 review N3: the Windows defaults. Windows has no uid and no
// /etc/krb5.conf; its default caches are not files.
func TestKerberosWindowsDefaults1034(t *testing.T) {
	old := krbGOOS
	defer func() { krbGOOS = old }()
	krbGOOS = "windows"
	t.Setenv("KRB5CCNAME", "")
	if p, err := ccachePath(values{}); err == nil || strings.Contains(p, "krb5cc_-1") || !strings.Contains(err.Error(), "no default ticket cache") {
		t.Errorf("no cache named: got %q %v", p, err)
	}
	t.Setenv("KRB5CCNAME", `FILE:C:\Users\a\krb5cc`)
	if p, err := ccachePath(values{}); err != nil || p != `C:\Users\a\krb5cc` {
		t.Errorf("FILE: got %q %v", p, err)
	}
	if p, err := ccachePath(values{"krb5ccache": `C:\k\cc`}); err != nil || p != `C:\k\cc` {
		t.Errorf("drive path: got %q %v", p, err)
	}
	t.Setenv("KRB5CCNAME", "MSLSA:")
	if _, err := ccachePath(values{}); err == nil || !strings.Contains(err.Error(), "FILE cache") {
		t.Errorf("MSLSA: err=%v", err)
	}
	t.Setenv("KRB5_CONFIG", "")
	t.Setenv("ProgramData", `C:\ProgramData`)
	if p := krbConfigPath(); p != `C:\ProgramData\MIT\Kerberos5\krb5.ini` {
		t.Errorf("default config: %q", p)
	}
	t.Setenv("KRB5_CONFIG", `C:\a\krb5.ini;C:\b\krb5.ini`)
	if p := krbConfigPath(); p != `C:\a\krb5.ini` {
		t.Errorf("config list: %q", p)
	}
	krbGOOS = "linux"
	t.Setenv("KRB5_CONFIG", "")
	if p := krbConfigPath(); p != "/etc/krb5.conf" {
		t.Errorf("linux default: %q", p)
	}
	t.Setenv("KRB5_CONFIG", "/a/krb5.conf:/b/krb5.conf")
	if p := krbConfigPath(); p != "/a/krb5.conf" {
		t.Errorf("linux list: %q", p)
	}
}
