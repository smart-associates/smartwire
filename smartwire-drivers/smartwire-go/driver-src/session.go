package smartwire

import (
	"archive/zip"
	"bytes"
	_ "embed"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// #979: session settings, as in the JDBC, .NET and Python drivers. The
// contract is docs/session-settings.md (#102). session-settings.json is an
// exact copy of smartwire-drivers/session-settings.json; a test fails when
// the copies differ. The catalog rows are data: a row, not code, decides
// which settings exist, their type and their SQL. A site adds or changes
// rows with the file that SMARTWIRE_SESSION_CATALOG names.
//
// Sources, from lowest to highest: the machine file, the user file, the
// environment (SMARTWIRE_SESSION_<NAME>) and the connection string
// (session.<name>=value). The driver checks every value against its row and
// builds the SQL literal from the checked value only. After the login it
// runs one SET statement for each "set" row, in rule_order. A failed SET
// fails the connection. query_timeout is a client setting: the driver
// cancels a statement that runs longer.

//go:embed session-settings.json
var sessionCatalogJSON []byte

const (
	envSessionCatalog = "SMARTWIRE_SESSION_CATALOG"
	envSessionMachine = "SMARTWIRE_SESSION_MACHINE_FILE"
	envSessionUser    = "SMARTWIRE_SESSION_USER_FILE"
	envSessionPrefix  = "SMARTWIRE_SESSION_"
	// dsnSessionPrefix starts a connection string key of a session setting.
	dsnSessionPrefix = "session."
)

// machineFileOwnerUID is the uid that must own the machine file and the
// site catalog on POSIX. Tests replace it.
var machineFileOwnerUID = 0

// sessionClientSettings are the client settings that this driver
// implements (docs section 9.1.2), with the catalog type that each must
// have. PR #1034 review S1: the driver reads query_timeout as whole
// seconds. A site catalog row with another type made applySession panic.
var sessionClientSettings = map[string]string{"query_timeout": "int"}

// sessionRow is one catalog row. The pointer fields are required.
type sessionRow struct {
	RuleOrder      *int          `json:"rule_order"`
	Name           *string       `json:"name"`
	Aliases        []string      `json:"aliases"`
	Apply          string        `json:"apply"`
	SQLTemplate    *string       `json:"sql_template"`
	Type           string        `json:"type"`
	Allowed        []interface{} `json:"allowed"`
	Min            *json.Number  `json:"min"`
	Max            *json.Number  `json:"max"`
	MaxLength      *int          `json:"max_length"`
	IsActive       *bool         `json:"is_active"`
	ReasonExcluded *string       `json:"reason_excluded"`
}

func (r *sessionRow) name() string { return *r.Name }

// normaliseSetting is the one name function (section 3): trim, lower case,
// and '-', '.' and spaces become '_'. Every lookup uses it on both sides.
func normaliseSetting(name string) string {
	t := strings.ToLower(strings.TrimSpace(name))
	return strings.NewReplacer("-", "_", ".", "_", " ", "_").Replace(t)
}

var (
	sessionTemplateStart = regexp.MustCompile(`(?i)^(SET |ALTER SESSION SET )`)
	sessionEnumWord      = regexp.MustCompile(`^[A-Za-z0-9_]+$`)
	sessionIntRE         = regexp.MustCompile(`^[+-]?[0-9]+$`)
	sessionNumberRE      = regexp.MustCompile(`^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$`)
	sessionOffsetRE      = regexp.MustCompile(`(?i)(^[+\-0-9])|((^|/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+]`)
	sessionSectionRE     = regexp.MustCompile(`^(.+):([0-9]+)/(.+)$`)
	sessionZoneNameRE    = regexp.MustCompile(`^[A-Za-z0-9_+/-]+$`)
)

// parseSessionCatalog reads a catalog file and applies the load-time rules
// of sections 2 and 9.1.2 to 9.1.4.
func parseSessionCatalog(src []byte, label string) ([]*sessionRow, error) {
	var doc struct {
		Settings []*sessionRow `json:"settings"`
	}
	dec := json.NewDecoder(bytes.NewReader(src))
	if err := dec.Decode(&doc); err != nil {
		return nil, fmterrorf("cannot read the session catalog %s: %v", label, err)
	}
	if doc.Settings == nil {
		return nil, fmterrorf("the session catalog %s has no 'settings' list", label)
	}
	for i, r := range doc.Settings {
		if r == nil || r.Name == nil || r.RuleOrder == nil || r.IsActive == nil || (r.Apply != "set" && r.Apply != "client") {
			return nil, fmterrorf("the session catalog %s: row %d needs name, rule_order, apply ('set' or 'client') and is_active", label, i)
		}
		bad := func(why string) error {
			return fmterrorf("the session catalog %s: row '%s': %s", label, r.name(), why)
		}
		if r.Apply == "client" {
			want, ok := sessionClientSettings[normaliseSetting(r.name())]
			if !ok {
				return nil, fmterrorf("session setting '%s': apply=client is not implemented by this driver (the session catalog %s)", r.name(), label)
			}
			if r.Type != want {
				return nil, bad(fmt.Sprintf("apply=client needs type '%s' for this setting, not '%s'", want, r.Type))
			}
		}
		if r.Apply == "set" && (r.SQLTemplate != nil || *r.IsActive) {
			if r.SQLTemplate == nil || strings.Count(*r.SQLTemplate, "{value}") != 1 {
				return nil, bad("sql_template must contain {value} exactly once")
			}
			tpl := *r.SQLTemplate
			if !sessionTemplateStart.MatchString(tpl) {
				return nil, bad("sql_template must start with SET or ALTER SESSION SET")
			}
			for _, banned := range []string{";", "'", "\"", "--", "/*"} {
				if strings.Contains(tpl, banned) {
					return nil, bad(fmt.Sprintf("sql_template must not contain %q", banned))
				}
			}
		}
		if r.Type == "enum" {
			for _, a := range r.Allowed {
				s, ok := a.(string)
				if !ok || !sessionEnumWord.MatchString(s) {
					return nil, bad(fmt.Sprintf("allowed value %v is not a plain word ([A-Za-z0-9_]+)", a))
				}
			}
		}
	}
	return doc.Settings, nil
}

// The shipped catalog is parsed once per process (section 9.8). A site
// catalog is parsed again only when its path, size, time, mode or owner
// changes; the trust check runs on every connect (section 9.9.1).
var (
	shippedOnce sync.Once
	shippedRows []*sessionRow
	shippedErr  error

	siteMu    sync.Mutex
	siteCache = map[string]siteEntry{}
)

type siteEntry struct {
	key  string
	rows []*sessionRow
}

func shippedSessionRows() ([]*sessionRow, error) {
	shippedOnce.Do(func() {
		shippedRows, shippedErr = parseSessionCatalog(sessionCatalogJSON, "shipped with the driver")
	})
	return shippedRows, shippedErr
}

func siteSessionRows(path string) ([]*sessionRow, error) {
	label := "named by " + envSessionCatalog + " " + path
	data, key, err := readTrustedFile(path, "site catalog", "machine")
	if err != nil {
		return nil, err
	}
	if data == nil {
		return nil, fmterrorf("cannot read the session catalog %s: the file does not exist", label)
	}
	siteMu.Lock()
	defer siteMu.Unlock()
	if e, ok := siteCache[path]; ok && e.key == key {
		return e.rows, nil
	}
	rows, err := parseSessionCatalog(data, label)
	if err != nil {
		return nil, err
	}
	siteCache[path] = siteEntry{key: key, rows: rows}
	return rows, nil
}

// loadSessionCatalog returns the shipped rows, then the site rows, as a map
// from every normalised name and alias to its row. A site row replaces the
// shipped row with the same normalised name, or adds a row.
func loadSessionCatalog(getenv func(string) string) (map[string]*sessionRow, error) {
	shipped, err := shippedSessionRows()
	if err != nil {
		return nil, err
	}
	var site []*sessionRow
	if p := getenv(envSessionCatalog); p != "" {
		if site, err = siteSessionRows(p); err != nil {
			return nil, err
		}
	}
	byName := map[string]*sessionRow{}
	var order []string
	for _, rows := range [][]*sessionRow{shipped, site} {
		for _, r := range rows {
			k := normaliseSetting(r.name())
			if _, ok := byName[k]; !ok {
				order = append(order, k)
			}
			byName[k] = r
		}
	}
	index := map[string]*sessionRow{}
	for _, k := range order {
		r := byName[k]
		keys := []string{k}
		for _, a := range r.Aliases {
			keys = append(keys, normaliseSetting(a))
		}
		for _, key := range keys {
			if other, ok := index[key]; ok && other != r {
				return nil, fmterrorf("the session catalog: the name '%s' is used by both '%s' and '%s'", key, other.name(), r.name())
			}
			index[key] = r
		}
	}
	return index, nil
}

func lookupSetting(index map[string]*sessionRow, name, source string) (*sessionRow, error) {
	r, ok := index[normaliseSetting(name)]
	if !ok {
		return nil, fmterrorf("unknown session setting '%s' (from %s)", name, source)
	}
	if !*r.IsActive {
		reason := "None"
		if r.ReasonExcluded != nil {
			reason = *r.ReasonExcluded
		}
		return nil, fmterrorf("session setting '%s' is not enabled: %s (from %s)", name, reason, source)
	}
	return r, nil
}

// ---------------------------------------------------------------- values

// sessionLiteral checks value against the row and returns the checked value
// and the SQL literal (section 5). The literal comes from the checked value
// only, never from the raw input.
func sessionLiteral(r *sessionRow, value, source string) (interface{}, string, error) {
	bad := func(why string) error {
		return fmterrorf("session setting '%s': %s (from %s)", r.name(), why, source)
	}
	text := value
	if r.Type != "string" {
		text = strings.TrimSpace(value)
	}
	switch r.Type {
	case "bool":
		switch strings.ToLower(text) {
		case "true", "on", "1", "yes":
			return true, "TRUE", nil
		case "false", "off", "0", "no":
			return false, "FALSE", nil
		}
		return nil, "", bad(fmt.Sprintf("%q is not true/false/on/off/1/0/yes/no", value))
	case "int", "number":
		if len(text) > 64 {
			return nil, "", bad(fmt.Sprintf("%d characters is too long for a number", len(text)))
		}
		if r.Type == "int" {
			if !sessionIntRE.MatchString(text) {
				return nil, "", bad(fmt.Sprintf("%q is not a decimal integer", value))
			}
			n, err := strconv.ParseInt(text, 10, 64)
			if err != nil {
				return nil, "", bad(fmt.Sprintf("%q does not fit in a 64-bit integer", value))
			}
			if err := sessionRange(r, float64(n), strconv.FormatInt(n, 10), bad); err != nil {
				return nil, "", err
			}
			return n, strconv.FormatInt(n, 10), nil
		}
		if !sessionNumberRE.MatchString(text) {
			return nil, "", bad(fmt.Sprintf("%q is not a decimal number", value))
		}
		f, err := strconv.ParseFloat(text, 64)
		if err != nil || math.IsInf(f, 0) || math.IsNaN(f) {
			return nil, "", bad(fmt.Sprintf("%q is not a finite number", value))
		}
		lit := sessionNumberLiteral(f)
		if err := sessionRange(r, f, lit, bad); err != nil {
			return nil, "", err
		}
		return f, lit, nil
	case "enum":
		for _, a := range r.Allowed {
			s, _ := a.(string)
			if strings.EqualFold(text, s) {
				return strings.ToUpper(s), strings.ToUpper(s), nil
			}
		}
		var names []string
		for _, a := range r.Allowed {
			names = append(names, fmt.Sprint(a))
		}
		return nil, "", bad(fmt.Sprintf("%q is not one of %s", value, strings.Join(names, ", ")))
	case "string":
		for _, ch := range text {
			if ch < 0x20 || ch > 0x7e {
				return nil, "", bad(fmt.Sprintf("only printable ASCII (0x20..0x7E) is accepted, not %q", ch))
			}
		}
		if r.MaxLength != nil && len(text) > *r.MaxLength {
			return nil, "", bad(fmt.Sprintf("%d characters is more than the maximum %d", len(text), *r.MaxLength))
		}
		return text, "'" + strings.ReplaceAll(text, "'", "''") + "'", nil
	case "timezone":
		canonical, err := sessionTimezone(text)
		if err != nil {
			return nil, "", bad(err.Error())
		}
		// PR #1034 review N2: the canonical name comes from a file name of
		// the zone database (ZONEINFO can name any folder), not from a
		// fixed list. Accept only the characters of IANA zone names, so
		// that the name can never end the SQL literal.
		if !sessionZoneNameRE.MatchString(canonical) {
			return nil, "", bad(fmt.Sprintf("the time zone name %q has characters outside [A-Za-z0-9_+/-]", canonical))
		}
		return canonical, "'" + canonical + "'", nil
	}
	return nil, "", bad(fmt.Sprintf("the catalog type %q is not supported by this driver", r.Type))
}

func sessionRange(r *sessionRow, v float64, shown string, bad func(string) error) error {
	if r.Min != nil {
		if low, err := r.Min.Float64(); err == nil && v < low {
			return bad(fmt.Sprintf("%s is less than the minimum %s", shown, r.Min.String()))
		}
	}
	if r.Max != nil {
		if high, err := r.Max.Float64(); err == nil && v > high {
			return bad(fmt.Sprintf("%s is more than the maximum %s", shown, r.Max.String()))
		}
	}
	return nil
}

// sessionNumberLiteral (section 9.9.5): the integer digits when the value is
// integral and below 1e15, else the shortest round-trip digits in
// scientific form (1e15, 1.5e20, 1e-7).
func sessionNumberLiteral(f float64) string {
	if f == math.Trunc(f) && math.Abs(f) < 1e15 {
		return strconv.FormatInt(int64(f), 10)
	}
	s := strconv.FormatFloat(f, 'e', -1, 64) // 1.5e+20, 1e-07
	mant, exp, _ := strings.Cut(s, "e")
	n, _ := strconv.Atoi(exp)
	return mant + "e" + strconv.Itoa(n)
}

// The time zones that the client knows: lower-case name -> canonical name,
// built once per process (section 9.8). Go has no list API, so the driver
// reads the zone database that time.LoadLocation reads. An empty map means
// that no list was found; then a name loads only in its exact spelling.
var (
	zoneOnce  sync.Once
	zoneIndex map[string]string
)

func sessionZoneIndex() map[string]string {
	zoneOnce.Do(func() {
		zoneIndex = map[string]string{}
		var dirs []string
		if z := os.Getenv("ZONEINFO"); z != "" {
			dirs = append(dirs, z)
		}
		dirs = append(dirs, "/usr/share/zoneinfo", "/usr/share/lib/zoneinfo", "/usr/lib/locale/TZ",
			filepath.Join(runtime.GOROOT(), "lib", "time", "zoneinfo.zip"))
		for _, d := range dirs {
			if n := addZones(d, zoneIndex); n > 0 {
				break
			}
		}
	})
	return zoneIndex
}

// addZones adds the zones of a zoneinfo folder or zip to idx.
func addZones(root string, idx map[string]string) int {
	if strings.HasSuffix(strings.ToLower(root), ".zip") {
		return addZipZones(root, idx)
	}
	n := 0
	_ = filepath.Walk(root, func(p string, fi os.FileInfo, err error) error {
		if err != nil || fi.IsDir() || !fi.Mode().IsRegular() {
			return nil
		}
		rel, rerr := filepath.Rel(root, p)
		if rerr != nil {
			return nil
		}
		name := filepath.ToSlash(rel)
		if !zoneNameUsable(name) {
			return nil
		}
		f, oerr := os.Open(p)
		if oerr != nil {
			return nil
		}
		head := make([]byte, 4)
		_, rerr = f.Read(head)
		f.Close()
		if rerr == nil && string(head) == "TZif" {
			idx[strings.ToLower(name)] = name
			n++
		}
		return nil
	})
	return n
}

func zoneNameUsable(name string) bool {
	if strings.HasPrefix(name, "posix/") || strings.HasPrefix(name, "right/") {
		return false
	}
	switch name {
	case "posixrules", "localtime", "Factory":
		return false
	}
	return !strings.Contains(name, ".")
}

// sessionTimezone checks a time zone name (sections 5 and 9.3). NPS takes
// any string and uses UTC in silence for a name that it does not know or
// for an offset, so the driver accepts only a zone name that the client
// knows, and sends its canonical spelling.
func sessionTimezone(text string) (string, error) {
	if sessionOffsetRE.MatchString(text) {
		return "", fmt.Errorf("%q is an offset; give an IANA zone name such as Europe/Warsaw", text)
	}
	switch strings.ToLower(text) {
	case "utc":
		return "UTC", nil
	case "etc/utc":
		return "Etc/UTC", nil
	case "", "local":
		return "", fmt.Errorf("%q is not a time zone name", text)
	}
	if canonical, ok := sessionZoneIndex()[strings.ToLower(text)]; ok {
		return canonical, nil
	}
	if zoneNameUsable(text) {
		if _, err := time.LoadLocation(text); err == nil {
			return text, nil
		}
	}
	hint := ""
	if len(sessionZoneIndex()) == 0 {
		hint = " (the client has no time zone database: install tzdata, or import time/tzdata in the program)"
	}
	return "", fmt.Errorf("%q is not a time zone name that this client knows%s", text, hint)
}

// ---------------------------------------------------------------- sources

// sessionDefaultPaths returns the machine file and the user file; "" for a
// file that is switched off or has no base folder (section 9.4).
func sessionDefaultPaths(getenv func(string) string, lookup func(string) (string, bool)) (machine, user string, err error) {
	if runtime.GOOS == "windows" {
		if base := getenv("ProgramData"); base != "" {
			machine = filepath.Join(base, "SmartWire", "session.conf")
		} else {
			elog.Debugln(chopPath(funName()), "session settings: ProgramData is not set, so there is no machine file")
		}
		if base := getenv("APPDATA"); base != "" {
			user = filepath.Join(base, "SmartWire", "session.conf")
		} else {
			elog.Debugln(chopPath(funName()), "session settings: APPDATA is not set, so there is no user file")
		}
	} else {
		machine = "/etc/smartwire/session.conf"
		if base := getenv("HOME"); base != "" {
			user = filepath.Join(base, ".smartwire", "session.conf")
		} else {
			elog.Debugln(chopPath(funName()), "session settings: HOME is not set, so there is no user file")
		}
	}
	if v, ok := lookup(envSessionMachine); ok {
		machine = v
	}
	if v, ok := lookup(envSessionUser); ok {
		user = v
	}
	for _, p := range []string{machine, user} {
		if p != "" && !filepath.IsAbs(p) {
			return "", "", fmterrorf("the session file path %q is not absolute", p)
		}
	}
	return machine, user, nil
}

type iniSection struct {
	name string
	line int
	keys []iniKV
}

type iniKV struct{ key, value string }

// parseSessionINI reads the INI format of section 4.1. Only '=' separates a
// key and its value, so ':' stays free for the [host:port/database] names.
func parseSessionINI(text, path, kind string) ([]*iniSection, error) {
	var out []*iniSection
	var cur *iniSection
	seen := map[string]int{}
	for i, raw := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		n := i + 1
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			name := line[1 : len(line)-1]
			if first, ok := seen[name]; ok {
				return nil, fmterrorf("cannot parse the %s session file %s: line %d: section [%s] is given again (first at line %d)", kind, path, n, name, first)
			}
			seen[name] = n
			cur = &iniSection{name: name, line: n}
			out = append(out, cur)
			continue
		}
		if cur == nil {
			return nil, fmterrorf("cannot parse the %s session file %s: line %d: no [section] header before it", kind, path, n)
		}
		k, v, ok := strings.Cut(line, "=")
		k = strings.ToLower(strings.TrimSpace(k))
		if !ok || k == "" {
			return nil, fmterrorf("cannot parse the %s session file %s: line %d: not 'key = value'", kind, path, n)
		}
		for _, kv := range cur.keys {
			if kv.key == k {
				return nil, fmterrorf("cannot parse the %s session file %s: line %d: key '%s' is given again in section [%s]", kind, path, n, k, cur.name)
			}
		}
		cur.keys = append(cur.keys, iniKV{k, strings.TrimSpace(v)})
	}
	return out, nil
}

func sectionMatches(section, host, port, database string) bool {
	m := sessionSectionRE.FindStringSubmatch(strings.TrimSpace(section))
	if m == nil {
		return false
	}
	p1, err1 := strconv.Atoi(m[2])
	p2, err2 := strconv.Atoi(port)
	return err1 == nil && err2 == nil && p1 == p2 && strings.EqualFold(m[1], host) && strings.EqualFold(m[3], database)
}

type sessionSource struct {
	label  string
	values []iniKV
}

// readSessionFile returns [default] first, then the section of this target.
// A missing file gives nothing.
func readSessionFile(path, kind, host, port, database string) ([]sessionSource, error) {
	data, _, err := readTrustedFile(path, kind, kind)
	if err != nil || data == nil {
		return nil, err
	}
	secs, err := parseSessionINI(string(data), path, kind)
	if err != nil {
		return nil, err
	}
	var out []sessionSource
	var targets []*iniSection
	for _, s := range secs {
		if strings.EqualFold(strings.TrimSpace(s.name), "default") {
			out = append(out, sessionSource{fmt.Sprintf("%s file %s [%s]", kind, path, s.name), s.keys})
		}
	}
	for _, s := range secs {
		if sectionMatches(s.name, host, port, database) {
			targets = append(targets, s)
		}
	}
	if len(targets) > 1 {
		return nil, fmterrorf("the %s session file %s: sections [%s] (line %d) and [%s] (line %d) both match this connection",
			kind, path, targets[0].name, targets[0].line, targets[1].name, targets[1].line)
	}
	for _, s := range targets {
		out = append(out, sessionSource{fmt.Sprintf("%s file %s [%s]", kind, path, s.name), s.keys})
	}
	return out, nil
}

// sessionSetting is one resolved setting.
type sessionSetting struct {
	row     *sessionRow
	checked interface{}
	literal string
	source  string
}

// sessionEnv is the process environment; tests replace it.
var sessionEnv = os.Environ

// resolveSession returns the settings of one connection after precedence
// (section 4), in rule_order.
func resolveSession(o values) ([]sessionSetting, error) {
	env := map[string]string{}
	for _, kv := range sessionEnv() {
		if k, v, ok := strings.Cut(kv, "="); ok {
			env[k] = v
		}
	}
	getenv := func(k string) string { return env[k] }
	lookup := func(k string) (string, bool) { v, ok := env[k]; return v, ok }
	index, err := loadSessionCatalog(getenv)
	if err != nil {
		return nil, err
	}
	machine, user, err := sessionDefaultPaths(getenv, lookup)
	if err != nil {
		return nil, err
	}
	var sources []sessionSource
	for _, f := range []struct{ path, kind string }{{machine, "machine"}, {user, "user"}} {
		if f.path == "" {
			continue
		}
		s, err := readSessionFile(f.path, f.kind, o["host"], o["port"], o["dbname"])
		if err != nil {
			return nil, err
		}
		sources = append(sources, s...)
	}
	var envVals, dsnVals []iniKV
	for k, v := range env {
		if strings.HasPrefix(k, envSessionPrefix) && k != envSessionCatalog && k != envSessionMachine && k != envSessionUser {
			envVals = append(envVals, iniKV{k[len(envSessionPrefix):], v})
		}
	}
	for k, v := range o {
		if strings.HasPrefix(k, dsnSessionPrefix) {
			dsnVals = append(dsnVals, iniKV{k[len(dsnSessionPrefix):], v})
		}
	}
	for _, vals := range [][]iniKV{envVals, dsnVals} {
		sort.Slice(vals, func(i, j int) bool { return vals[i].key < vals[j].key })
	}
	sources = append(sources, sessionSource{"environment " + envSessionPrefix + "*", envVals},
		sessionSource{"connection string session.*", dsnVals})

	type chosen struct {
		row        *sessionRow
		value, src string
	}
	pick := map[string]chosen{}
	for _, s := range sources {
		seen := map[string]string{}
		for _, kv := range s.values {
			r, err := lookupSetting(index, kv.key, s.label)
			if err != nil {
				return nil, err
			}
			k := normaliseSetting(r.name())
			if first, ok := seen[k]; ok {
				return nil, fmterrorf("session setting '%s' is given twice in %s (as '%s' and '%s')", r.name(), s.label, first, kv.key)
			}
			seen[k] = kv.key
			pick[k] = chosen{r, kv.value, s.label}
		}
	}
	out := make([]sessionSetting, 0, len(pick))
	for _, c := range pick {
		checked, lit, err := sessionLiteral(c.row, c.value, c.src)
		if err != nil {
			return nil, err
		}
		out = append(out, sessionSetting{c.row, checked, lit, c.src})
	}
	sort.SliceStable(out, func(i, j int) bool {
		if *out[i].row.RuleOrder != *out[j].row.RuleOrder {
			return *out[i].row.RuleOrder < *out[j].row.RuleOrder
		}
		return out[i].row.name() < out[j].row.name()
	})
	return out, nil
}

// sessionStatement is the SQL of a "set" row.
func (s sessionSetting) statement() string {
	return strings.Replace(*s.row.SQLTemplate, "{value}", s.literal, 1)
}

// applySession runs the SET statements after the login (section 6). A
// failed statement fails the connection with the setting, the server text
// and the source; it is never skipped. No setting means no round trip.
func (cn *conn) applySession(settings []sessionSetting) error {
	for _, s := range settings {
		switch s.row.Apply {
		case "client":
			if normaliseSetting(s.row.name()) == "query_timeout" {
				// The catalog load allows only type int here. Check again,
				// so that a bad value is an error and never a panic, a
				// negative duration (no limit) or an overflow.
				n, ok := s.checked.(int64)
				if !ok || n < 0 || n > int64(math.MaxInt64/time.Second) {
					return fmterrorf("session setting '%s' (from %s): %v is not a number of seconds from 0 to %d", s.row.name(), s.source, s.checked, int64(math.MaxInt64/time.Second))
				}
				cn.queryTimeout = time.Duration(n) * time.Second
				elog.Debugf(chopPath(funName()), "session setting %s = %v (from %s)", s.row.name(), s.checked, s.source)
			}
		case "set":
			if _, _, err := cn.simpleExec(s.statement()); err != nil {
				// %w keeps the server *Error (its SQLSTATE) for errors.As.
				return fmt.Errorf("pq: session setting '%s' failed (from %s): %w", s.row.name(), s.source, err)
			}
			elog.Debugf(chopPath(funName()), "session setting %s = %v (from %s)", s.row.name(), s.checked, s.source)
		}
	}
	return nil
}

// startSession runs the session settings of a new connection (#979). A
// failed SET fails the connection: the driver marks it bad and closes the
// socket. No statement runs at that point, because the server answered the
// SET to its end, so the close follows the #188 rule.
func (cn *conn) startSession(settings []sessionSetting) error {
	if err := cn.applySession(settings); err != nil {
		elog.Fatalf(chopPath(funName()), "%s", err.Error())
		cn.bad = true
		cn.c.Close()
		return err
	}
	return nil
}

// checkSessionKeys refuses an empty session.<name> key before the dial.
func checkSessionKeys(o values) error {
	for k := range o {
		if strings.HasPrefix(k, dsnSessionPrefix) && strings.TrimSpace(k[len(dsnSessionPrefix):]) == "" {
			return fmterrorf("connection key %q names no session setting", k)
		}
	}
	return nil
}

// ---------------------------------------------------------------- trust

// Windows (#102 security review): C:\ProgramData lets a standard user
// create files, so the machine file, the site catalog and their folder must
// be owned by, and writable only by, these SIDs. A user file may also be
// owned by and writable by the current user.
var trustedSIDs = map[string]bool{
	"S-1-5-18":     true, // SYSTEM
	"S-1-5-32-544": true, // Administrators
	"S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464": true, // TrustedInstaller
}

// aclWriteMask: write data or add file, append or add subfolder, write EA,
// delete child, DELETE, WRITE_DAC, WRITE_OWNER, MAXIMUM_ALLOWED,
// GENERIC_ALL, GENERIC_WRITE.
const aclWriteMask = 0x2 | 0x4 | 0x10 | 0x40 | 0x10000 | 0x40000 | 0x80000 | 0x02000000 | 0x10000000 | 0x40000000

const (
	aceAllowed     = 0
	aceDenied      = 1
	aceInheritOnly = 0x08
)

// aceInfo is one entry of a Windows DACL. known is false for an entry type
// whose SID and mask the driver does not read.
type aceInfo struct {
	typ, flags byte
	sid        string
	mask       uint32
	known      bool
}

// windowsACLVerdict is the pure decision over a Windows security
// descriptor (sections 4.1 and 9.5). trust is "machine" (also the site
// catalog) or "user". aces is nil for a NULL DACL (every user has full
// access). It returns "" when the object is acceptable, else the reason.
func windowsACLVerdict(trust, ownerSID string, aces []aceInfo, nullDACL bool, userSID string) string {
	trusted := map[string]bool{}
	for k := range trustedSIDs {
		trusted[k] = true
	}
	if trust == "user" && userSID != "" {
		trusted[userSID] = true
	}
	if !trusted[ownerSID] {
		who := ""
		if trust == "user" {
			who = "the current user, "
		}
		return fmt.Sprintf("it is owned by %s, not %sSYSTEM, Administrators or TrustedInstaller", ownerSID, who)
	}
	if nullDACL {
		return "it has no DACL, so every user can write it"
	}
	for _, a := range aces {
		if a.flags&aceInheritOnly != 0 || a.typ == aceDenied {
			continue // children only, or a deny entry
		}
		if a.typ != aceAllowed || !a.known {
			if !a.known || a.mask&aclWriteMask != 0 {
				return fmt.Sprintf("it has an allow entry of type %d that the driver cannot check", a.typ)
			}
			continue
		}
		if a.mask&aclWriteMask != 0 && !trusted[a.sid] {
			return fmt.Sprintf("%s may write or change it (mask 0x%08x)", a.sid, a.mask)
		}
	}
	return ""
}

// posixTrustVerdict is the pure decision over the owner and mode of an open
// POSIX file (section 4.1, 9.5): a regular file, not group-writable or
// world-writable, owned by root (machine) or by the current user or root
// (user). The uid is compared as a number, never as a name.
func posixTrustVerdict(trust string, regular bool, perm os.FileMode, uid, euid int) string {
	if !regular {
		return "it is not a regular file"
	}
	if perm&0o022 != 0 {
		return "it is group-writable or world-writable"
	}
	if trust == "machine" {
		if uid != machineFileOwnerUID {
			return fmt.Sprintf("it is owned by uid %d, not root", uid)
		}
	} else if uid != euid && uid != machineFileOwnerUID {
		return fmt.Sprintf("it is owned by uid %d, not the current user", uid)
	}
	return ""
}

// addZipZones adds the zones of a zoneinfo.zip (the Go form of the zone
// database) to idx.
func addZipZones(path string, idx map[string]string) int {
	zr, err := zip.OpenReader(path)
	if err != nil {
		return 0
	}
	defer zr.Close()
	n := 0
	for _, f := range zr.File {
		if f.FileInfo().IsDir() || !zoneNameUsable(f.Name) {
			continue
		}
		idx[strings.ToLower(f.Name)] = f.Name
		n++
	}
	return n
}
