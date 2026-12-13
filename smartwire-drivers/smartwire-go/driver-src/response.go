package smartwire

// The response reader of a simple query (GH #152).
//
// NPS frames every message of a query response the same way: the type byte, a
// 4-byte marker (the command number), an int32 length and the body. This is
// true for ReadyForQuery 'Z' (length 0) and EmptyQueryResponse 'I' (length 1,
// a NUL body) too; the bytes were captured live from NPS 7.2 and NPS 11.2. The
// external-table messages ('l', 'u', 'U', 'e', 'x') are the only exception;
// their handlers read their own layout.
//
// Before #152 each caller read a different part of the frame and left the
// rest on the socket, and the next statement threw away "up to 100 bytes"
// before it sent its query. That hid the desync for the common paths only:
// comment-only SQL panicked, Exec of a SELECT killed the connection, and the
// tags and notices that tell the driver about a failed transaction were lost.
// Now one reader walks every frame exactly, and the driver reads each
// response to its 'Z' before the next statement goes out.

import (
	"database/sql/driver"
	"errors"
	"fmt"
	"os"
	"strings"
)

// maxNotices is the number of notices that one statement keeps. When more
// arrive, the oldest go first.
const maxNotices = 100

// maxNoticeBytes caps the total text of the notices that one statement keeps
// (GH #152, coordinator rule F): a large EXPLAIN or GROOM output must not grow
// the client without bound. The oldest notices go first.
const maxNoticeBytes = 1 << 20

// NoticeReader gives the server notices (NoticeResponse messages) of the last
// statement on a connection: EXPLAIN plans, SHOW answers, GROOM progress,
// "already a transaction in progress", and so on. Each text is the server
// text without the trailing newline, for example
// "NOTICE:  Output style is ISO, substyle is US". The driver keeps at most 100
// notices per statement. Use it through database/sql with sql.Conn.Raw:
//
//	err := conn.Raw(func(dc any) error {
//		notices = dc.(smartwire.NoticeReader).Notices()
//		return nil
//	})
//
// For a callback on each notice, see Connector.SetNoticeHandler.
type NoticeReader interface {
	Notices() []string
}

// Notices returns a copy of the notices of the last statement.
func (cn *conn) Notices() []string {
	return append([]string(nil), cn.notices...)
}

func (cn *conn) addNotice(text string) {
	text = strings.TrimRight(text, "\r\n\t ")
	elog.Infoln("notice:", text)
	// #282: kept apart from the notice list, which drops the oldest
	// notices, so that the check at the next command tag always sees it.
	if strings.Contains(strings.ToLower(text), "commit ignored") {
		cn.commitIgnored = text
	}
	if len(text) > maxNoticeBytes {
		text = text[:maxNoticeBytes]
	}
	cn.notices = append(cn.notices, text)
	cn.noticeBytes += len(text)
	for len(cn.notices) > maxNotices || cn.noticeBytes > maxNoticeBytes {
		cn.noticeBytes -= len(cn.notices[0])
		cn.notices = cn.notices[1:]
	}
}

// dispatchNotices gives the notices of the statement to the handler. It runs
// only after the response is read to its 'Z' and the transaction state is
// updated, so a handler that panics or blocks cannot change what the driver
// knows or returns (coordinator rule G). A panic in the handler is logged and
// does not reach the caller.
func (cn *conn) dispatchNotices() {
	h := cn.noticeHandler
	if h == nil {
		return
	}
	for _, text := range cn.Notices() {
		func() {
			defer func() {
				if r := recover(); r != nil {
					elog.Fatalf(chopPath(funName()), "the notice handler panicked: %v", r)
				}
			}()
			h(text)
		}()
	}
}

// errTxAborted is the error for a statement in a failed transaction. NPS
// does not refuse such a statement: it ignores it and answers with the tag
// "*ABORT STATE*" and no error, so the driver refuses it itself and sends
// nothing.
func errTxAborted() error {
	return &Error{Severity: "ERROR", Code: "25P02",
		Message: "the transaction is aborted because an earlier statement failed; roll back"}
}

// errTxRolledBack is the error for COMMIT of a failed transaction. NPS
// answers such a COMMIT with the tag "COMMIT" but rolls back, so the driver
// sends ROLLBACK and reports that nothing was committed.
func errTxRolledBack() error {
	return &Error{Severity: "ERROR", Code: "40000",
		Message: "the transaction was rolled back because an earlier statement failed; nothing was committed"}
}

// errCommitRolledBack is the error for a COMMIT that the server answered
// with the tag ROLLBACK (#250): the server rolled the transaction back, for
// example after an abort that the driver did not see. Before, Tx.Commit
// returned a generic error and closed the connection, and COMMIT as SQL
// text returned success, so the application believed that the data was
// committed.
func errCommitRolledBack() error {
	return &Error{Severity: "ERROR", Code: "40000",
		Message: "the server answered COMMIT with ROLLBACK: the transaction was rolled back, not committed"}
}

// errCommitIgnored is the error for a COMMIT whose answer has the tag COMMIT
// and the notice "transaction is aborted, COMMIT ignored; now accepting
// queries" (#282). NPS 7.2 and 11.2 answer so when the server aborted the
// transaction and rolled it back; they never send the tag ROLLBACK there.
// Before, the driver returned success when it had not seen the failure.
func errCommitIgnored(notice string) error {
	return &Error{Severity: "ERROR", Code: "40000",
		Message: "the transaction was rolled back, not committed: the server answered COMMIT with the notice: " + notice}
}

// errTxRolledBackRest is errTxRolledBack for COMMIT followed by more SQL
// in one text: the driver sends only ROLLBACK.
func errTxRolledBackRest() error {
	return &Error{Severity: "ERROR", Code: "40000",
		Message: "the transaction was rolled back because an earlier statement failed; nothing was committed, and the SQL after COMMIT was not run"}
}

// errConnBusy is the error for a statement on a connection whose rows are
// still open.
var errConnBusy = errors.New("pq: connection busy: close the open rows first")

// Is makes errors.Is(err, ErrInFailedTransaction) true for the two errors of
// a failed transaction (SQLSTATE 25P02 and 40000).
func (err *Error) Is(target error) bool {
	// A server error (#817) never is a driver-made failed-transaction error,
	// even if a rule row maps its text to 40000.
	return target == ErrInFailedTransaction && !err.hasRaw && (err.Code == "25P02" || err.Code == "40000")
}

// firstKeyword returns the first SQL word of q in upper case. It skips white
// space, semicolons and comments.
func firstKeyword(q string) string {
	w, _ := nextWord(q, 0)
	return w
}

// skipComment returns the index after the comment that starts at q[i]. An
// unterminated comment runs to the end of q. q[i] must start a comment
// ("--" or "/*"); for any other text it returns i.
//
// NPS ends a -- comment at '\r' too (see scanSQLOutside), and its block
// comments nest: "/* a /* b */ c */" is one comment.
func skipComment(q string, i int) int {
	switch {
	case strings.HasPrefix(q[i:], "--"):
		j := strings.IndexAny(q[i:], "\r\n")
		if j < 0 {
			return len(q)
		}
		return i + j + 1
	case strings.HasPrefix(q[i:], "/*"):
		depth := 0
		for {
			if i >= len(q) {
				return len(q)
			}
			if strings.HasPrefix(q[i:], "/*") {
				depth++
				i += 2
			} else if strings.HasPrefix(q[i:], "*/") {
				depth--
				i += 2
				if depth == 0 {
					return i
				}
			} else {
				i++
			}
		}
	}
	return i
}

// skipSpace returns the index of the first character at or after i that is
// not white space, a semicolon or part of a comment. An unterminated
// comment runs to the end of q.
func skipSpace(q string, i int) int {
	for i < len(q) {
		switch c := q[i]; {
		case c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == ';':
			i++
		case strings.HasPrefix(q[i:], "--"), strings.HasPrefix(q[i:], "/*"):
			i = skipComment(q, i)
		default:
			return i
		}
	}
	return i
}

// nextWord returns the SQL word at or after i in upper case, and the index
// after it.
func nextWord(q string, i int) (string, int) {
	i = skipSpace(q, i)
	j := i
	for j < len(q) && (q[j] == '_' || q[j] >= 'a' && q[j] <= 'z' || q[j] >= 'A' && q[j] <= 'Z') {
		j++
	}
	return strings.ToUpper(q[i:j]), j
}

// hasMoreSQLAfterCommit reports whether q has SQL after its first statement
// "COMMIT [WORK | TRANSACTION]".
func hasMoreSQLAfterCommit(q string) bool {
	_, i := nextWord(q, 0)
	if w, j := nextWord(q, i); w == "WORK" || w == "TRANSACTION" {
		i = j
	}
	return skipSpace(q, i) < len(q)
}

// startStatement makes the connection ready for a new statement. It reads
// the rest of an earlier response that the caller did not read (rows that
// were not closed), so that the new statement starts on a frame boundary.
// In a failed transaction it refuses every statement except ROLLBACK, and it
// turns COMMIT into ROLLBACK: then send is "ROLLBACK" and after is the error
// to return when the rollback is done.
func (cn *conn) startStatement(query string) (send string, after error, err error) {
	// GH #152 review: a statement while rows of this connection are open
	// fails before anything is sent. Draining would cut the open rows
	// without a sign, and they stay readable this way. The busy refusal
	// leaves the notices of the open rows alone.
	if cn.respOpen && cn.openRows != nil && cn.openRows.gen == cn.respGen {
		return "", nil, errConnBusy
	}
	if cn.txBlock {
		if w := txControlIn(query); w != "" {
			return "", nil, fmt.Errorf("%w (the statement starts with %s)", ErrTransactionControl, w)
		}
	}
	cn.openRows = nil
	// The notices belong to this call, also when the driver refuses it
	// before the send.
	cn.notices = nil
	cn.noticeBytes = 0
	// The command tag belongs to this call too: a first statement that
	// fails leaves no tag (CommandTagReader).
	cn.lastTag = ""
	if cn.respOpen {
		// Only a response that no rows own can be open here (an internal
		// statement that stopped early). Its error is lost to the caller,
		// so it goes to the log at the error level (the logger has no
		// warning level).
		if derr := cn.drainResponse(); derr != nil {
			elog.Fatalf(chopPath(funName()), "an unread earlier response ended with: %v", derr)
		}
		if cn.bad {
			return "", nil, driver.ErrBadConn
		}
	}
	// Review 3 of PR #1034: a cancel that reached the server after the
	// answer of the last statement aborted the transaction. Its 'E' and
	// 'Z' come before the answer of this statement, so read them first.
	// lateErr is never lost: this statement fails with it, and COMMIT
	// rolls back with it. Only ROLLBACK goes on.
	lateErr := cn.readLateAnswers()
	if cn.bad {
		return "", nil, driver.ErrBadConn
	}
	cn.respGen++
	cn.respErr = nil
	cn.respAbort = false
	cn.commitIgnored = ""
	kw := firstKeyword(query)
	// #250: END (and END WORK, END TRANSACTION) is a COMMIT. The first
	// command tag of the answer tells whether the server committed.
	cn.respCommit = kw == "COMMIT" || kw == "END"
	if lateErr != nil && kw != "ROLLBACK" && cn.txnStatus != txnStatusInFailedTransaction {
		// The late answer had an 'E' but the transaction is not marked
		// failed: never send the statement as if nothing happened.
		return "", nil, lateErr
	}
	if cn.txnStatus == txnStatusInFailedTransaction {
		cn.respCommit = false
		switch kw {
		case "ROLLBACK":
		case "COMMIT", "END":
			after := errTxRolledBack()
			if hasMoreSQLAfterCommit(query) {
				after = errTxRolledBackRest()
			}
			if lateErr != nil {
				// Section 9.10.1 rule 3: a COMMIT after a late abort is
				// "rolled back" (40000) first, so errors.As gives 40000.
				// The late cancel is the cause and stays in the chain.
				after = fmt.Errorf("%w; %w", after, lateErr)
			}
			return "ROLLBACK", after, nil
		default:
			if lateErr != nil {
				return "", nil, lateErr
			}
			return "", nil, errTxAborted()
		}
	}
	return query, nil, nil
}

// sendQuery sends a simple query ('P' message) and opens its response.
func (cn *conn) sendQuery(query string) error {
	// Smart Associates fork: adapt REMOTESOURCE 'golang' to what this NPS
	// generation accepts ('odbc' on NPS < 11) so external tables work on 7.x.
	query = cn.adaptRemoteSource(query)
	elog.Infoln("Processing query:", query)

	buffer := &writeBuf{
		buf: []byte{'P', '\xFF', '\xFF', '\xFF', '\xFF'},
		pos: 1,
	}
	if cn.commandNumber != -1 {
		cn.commandNumber++
		buffer = &writeBuf{
			buf: []byte{'P', '\x00', '\x00', '\x00', byte(cn.commandNumber)},
			pos: 1,
		}
		if cn.commandNumber > 100000 {
			cn.commandNumber = 1
		}
	}
	buffer.string(query)
	elog.Debugln(chopPath(funName()), "Buffer sent to nps: ", buffer.buf)
	if _, err := cn.c.Write(buffer.buf); err != nil {
		cn.bad = true
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	cn.setRespOpen(true)
	return nil
}

// setRespOpen sets respOpen and its copy for the watchCancel goroutine. It
// returns the number of cancel requests of the statement that ends.
func (cn *conn) setRespOpen(open bool) (cancels int) {
	if open {
		// #292: the connection stays open after a failed load, so the
		// reason of an earlier statement never fails this one.
		cn.extLoadErr, cn.extRefused, cn.respAborted = "", "", false
	}
	cn.respOpen = open
	// PR #1034 review M1: the lock orders this change against the
	// watchCancel goroutine. When the answer reached 'Z', a cancel that
	// waits for the next socket read is void: the statement has ended.
	cn.cancelMu.Lock()
	cn.stmtRunning.Store(open)
	// A new statement, or the end of one, starts with no cancel sent and
	// none waiting.
	cn.cancelWake = nil
	cn.cancelSent = false
	// Review 3: the count, the drain-pending state and the statement
	// number belong to one statement.
	cancels = cn.cancelsSent
	cn.cancelsSent = 0
	cn.drainPending = false
	if open {
		cn.cancelGen++
	}
	cn.cancelMu.Unlock()
	return cancels
}

// recvBody reads the int32 length and the body of a framed message.
func (cn *conn) recvBody() readBuf {
	l := cn.recvN(4)
	return cn.recvN(l.int32())
}

// applyCommandTag keeps the transaction state from the command tags, because
// the NPS ReadyForQuery has no transaction status byte.
func (cn *conn) applyCommandTag(tag string) {
	if tag == "*ABORT STATE*" {
		cn.respAbort = true
		cn.txnStatus = txnStatusInFailedTransaction
		return
	}
	head := tag
	if i := strings.IndexByte(tag, ' '); i >= 0 {
		head = tag[:i]
	}
	switch strings.ToUpper(head) {
	case "BEGIN":
		cn.txnStatus = txnStatusIdleInTransaction
	case "COMMIT", "ROLLBACK":
		cn.txnStatus = txnStatusIdle
	}
}

// nextRespMsg reads the messages of the open response up to the next one
// that the caller must see: 'T', 'D', 'X', 'Y' (with the body), 'C' (with the
// tag), 'I' or 'Z'. It keeps notices, applies command tags to the transaction
// state and runs the external-table data channel. An 'E' does not end the
// read: the server still sends 'Z', so the reader keeps the first error and
// returns it with the 'Z'. A failed external-table transfer marks the
// connection bad and returns at once.
func (cn *conn) nextRespMsg() (typ byte, body readBuf, tag string, err error) {
	returned := false
	defer func() {
		// #292: the guard of a failed load belongs to the open response. Stop
		// it at 'Z', at an error, and when a read panics (the guard closed
		// the socket, or the server closed it).
		if returned && typ != 'Z' && err == nil {
			return
		}
		if cn.stopLoadGuard() {
			cn.bad = true
			reason := cn.extLoadErr
			if reason == "" {
				reason = cn.extRefused
			}
			cn.extLoadErr = ""
			gerr := fmterrorf("external table load failed: %s; the server did not end the failed load within %v after two cancels, so the connection is closed",
				reason, cancelDrainTimeout)
			if r := recover(); r != nil {
				panic(gerr)
			}
			if err != nil || typ != 'Z' {
				err = gerr
			}
		}
	}()
	defer func() {
		// #862: a failed statement removes the unload files that it
		// created; 'Z' with no error ends the statement and keeps them.
		// Registered after the #292 guard, so it runs first.
		if r := recover(); r != nil {
			cn.removeFailedUnloads(nil)
			panic(r)
		}
		if err != nil {
			err = cn.removeFailedUnloads(err)
		} else if typ == 'Z' || (typ == 'C' && cn.extRefused == "" && cn.extLoadErr == "") {
			// #862 review: a command tag ends this statement of the SQL
			// text well, so its unload file is a good result; an error of
			// a LATER statement must not remove it. A recorded local file
			// error keeps the file listed.
			cn.forgetUnloads()
		}
	}()
	typ, body, tag, err = cn.nextRespMsg1()
	returned = true
	return
}

func (cn *conn) nextRespMsg1() (typ byte, body readBuf, tag string, err error) {
	for {
		typ = cn.recvByte()
		cn.recvN(4) // the marker: the command number
		elog.Debugf(chopPath(funName()), "Backend response  %c \n", typ)
		switch typ {
		case 'T', 'D', 'X', 'Y':
			return typ, cn.recvBody(), "", nil
		case 'I':
			cn.recvBody()
			return typ, nil, "", nil
		case 'C':
			b := cn.recvBody()
			tag = b.string()
			// #250: the server answers a COMMIT with ROLLBACK when it rolled
			// the transaction back. That is an error, never a success. Only
			// the first tag answers the COMMIT: "COMMIT; ROLLBACK" is fine.
			// #282: a COMMIT tag with a "COMMIT ignored" notice of the same
			// statement is a rollback. Each COMMIT of a multi-statement text
			// gets the check, with the notices of its own statement.
			ignored := cn.commitIgnored
			cn.commitIgnored = ""
			if head, _, _ := strings.Cut(tag, " "); ignored != "" && strings.EqualFold(head, "COMMIT") && cn.respErr == nil {
				cn.respErr = errCommitIgnored(ignored)
			}
			if cn.respCommit {
				cn.respCommit = false
				if head, _, _ := strings.Cut(tag, " "); strings.EqualFold(head, "ROLLBACK") && cn.respErr == nil {
					cn.respErr = errCommitRolledBack()
				}
			}
			cn.applyCommandTag(tag)
			cn.lastTag = tag
			return typ, nil, tag, nil
		case 'Z':
			cn.recvBody()
			cancels := cn.setRespOpen(false)
			err = cn.respErr
			cn.respErr = nil
			// Review 3 of PR #1034: count the answers that late cancels of
			// this statement can still send (late_cancel.go).
			cn.noteLateAnswers(cancels, err)
			// GH #5, #292: the server is ready again, so the connection is back
			// in step and the local reason of a failed or refused load can be
			// surfaced as this statement's failure. The error holds the local
			// reason and the server text. The connection stays open.
			why := cn.extLoadErr
			if why == "" {
				why = cn.extRefused
			}
			cn.extLoadErr, cn.extRefused = "", ""
			if why != "" {
				server := "no server error"
				if err != nil {
					server = err.Error()
				}
				err = fmterrorf("external table load failed: %s; server: %s", why, server)
			}
			if err == nil && cn.respAborted {
				err = errors.New("Error operation cancel")
			}
			// An abort with no 'E' still fails the statement, so it must fail
			// the transaction too, as the 'E' handler does: a later COMMIT
			// must never report success for a transaction with a failed load.
			if cn.respAborted && cn.isInTransaction() {
				cn.txnStatus = txnStatusInFailedTransaction
			}
			cn.respAborted = false
			if err == nil && cn.respAbort {
				err = errTxAborted()
			}
			cn.dispatchNotices()
			return typ, nil, "", err
		case 'N':
			b := cn.recvBody()
			cn.addNotice(b.string())
		case 'P', 'L': // portal name, log: no use to the caller
			cn.recvBody()
		case 'E':
			b := cn.recvBody()
			msg := b.string()
			elog.Infoln(funName(), msg)
			if cn.isInTransaction() {
				cn.txnStatus = txnStatusInFailedTransaction
			}
			if cn.respErr == nil {
				cn.respErr = newServerError(msg)
			}
		case 'l':
			if err := cn.xferTable(); err != nil {
				cn.bad = true
				return 0, nil, "", err
			}
		case 'x': /* handle Ext Tbl parser abort */
			// #292: the server follows an abort with the log-file exchange
			// 'e', 'E' and 'Z', and the connection stays in step. The abort
			// is an error even when no 'E' comes: 'Z' checks respAborted.
			cn.recvN(4)
			cn.respAborted = true
		case 'e':
			logDir := cn.recvN(cn.recvExtLen())
			var filename readBuf
			filename = append(filename, cn.recvExtName()...)
			filename = append(filename, '\x00') /* null terminate it */
			logType := cn.recvN(4)
			if !(cn.getFileFromBE(logDir.string(), filename.string(), logType.int32())) {
				elog.Debugln(chopPath(funName()), "Error in writing file received from BE")
			}
		case 'u': /* unload - initialize application protocol */
			if err := cn.unloadInit(); err != nil {
				cn.bad = true
				return 0, nil, "", err
			}
		case 'U': /* handle unload data */
			fh := cn.unloadFile
			cn.unloadFile = nil
			if err := cn.receiveAndWriteDatatoExternal("", fh); err != nil {
				cn.bad = true
				return 0, nil, "", err
			}
		default:
			cn.bad = true
			return 0, nil, "", fmterrorf("unexpected message type %q in a query response", typ)
		}
	}
}

// unloadInit answers the server's 'u' message: it opens the client-side file
// that the unload writes and acknowledges it.
func (cn *conn) unloadInit() error {
	// in ODBC, the first 10 bytes are utilized to populate clientVersion, formatType and bufSize
	// these are not needed in go lang, hence ignoring 10 bytes
	cn.recvN(10)
	/* Next 16 bytes are Reserved Bytes for future extension*/
	cn.recvN(16)
	/* Get the filename (specified in dataobject)*/
	fileSpecSize := cn.recvN(4)
	fname := cn.recvN(fileSpecSize.int32())
	fname = append(fname, '\x00') /* null terminate it */
	// Refused: keep speaking the protocol -- ack and stream as usual -- but
	// send the bytes to the null device so nothing lands outside the
	// allowlist and no temp litter is left. The statement fails at 'Z'.
	var unloadTarget string
	if name := fname.string(); cn.loadFile != "" {
		// A load from the helper's own file writes no client file. A
		// server that asks for an unload in that statement gets nothing
		// written, and the error at 'Z' fails the load.
		cn.extRefuse(fmt.Sprintf("unload refused: the server asked to write %q during a load from the driver's own temporary file; that statement writes no client file", name))
		unloadTarget = os.DevNull
	} else if unloadTarget = cn.checkedExtTabPath(name); unloadTarget == "" {
		unloadTarget = os.DevNull
	}
	// #51: no-follow, link count 1. #656: never replace an existing file
	// unless the user set unloadoverwrite=true.
	exclusive := !cn.unloadOverwrite()
	fh, used, err := cn.openExtTabSink(unloadTarget, exclusive)
	if err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		return err
	}
	if exclusive && used != os.DevNull {
		// #862: this statement created a regular file here (an existing
		// FIFO is not regular). Remember its identity, so that a failed
		// statement removes it.
		if fi, serr := fh.Stat(); serr == nil && fi.Mode().IsRegular() {
			cn.unloadCreated = append(cn.unloadCreated, newUnloadCreated(used, fh, fi))
		}
	}
	elog.Debugln(chopPath(funName()), "Successfully opened file: ", fh.Name())
	cn.unloadFile = fh
	_, err = cn.c.Write([]byte{'\x00', '\x00', '\x00', '\x00'})
	return err
}

// drainResponse reads the open response to its 'Z' and returns its error.
func (cn *conn) drainResponse() (err error) {
	defer cn.errRecover(&err)
	for cn.respOpen && !cn.bad {
		typ, _, _, e := cn.nextRespMsg()
		if e != nil || typ == 'Z' {
			return e
		}
	}
	return nil
}
