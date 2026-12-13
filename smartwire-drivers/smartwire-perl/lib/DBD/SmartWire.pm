package DBD::SmartWire;

# DBI driver for IBM Netezza (NPS), pure Perl — no ODBC, no compiled XS.
# A thin DBI adapter over Smart::Wire::Client, which speaks the NPS wire
# protocol directly. Use exactly like any DBI driver:
#
#   my $dbh = DBI->connect(
#       'dbi:SmartWire:host=nps-host;database=DEVELOPMENT',
#       'admin', 'secret', { RaiseError => 1 });
#   my $sth = $dbh->prepare('SELECT id, name FROM customers WHERE name = ?');
#   $sth->execute("O'Brien");
#   while (my @row = $sth->fetchrow_array) { ... }
#
# DSN keys: host (required), database (required; db and dbname are
# aliases), port (default 5480), security_level (0 prefer clear [default],
# 1 only clear, 2 prefer TLS, 3 require TLS), ssl_verify (none [default],
# ca, full), ssl_root_cert (PEM file of the CA or the pinned appliance
# certificate) and local_data_dir (the directory that confines
# external-table file I/O). Each of the last four can also come from the
# connect attributes with the sw_ prefix, for example
# { sw_ssl_verify => 'full', sw_ssl_root_cert => '/etc/nz/ca.pem' }.
# A DSN value wins over an attribute. An unknown DSN key fails the connect.
#
# char_varchar_encoding (#951) selects the decode of CHAR and VARCHAR table
# columns: latin9 (default), latin1 or utf8. An unknown value fails the
# connect. Under utf8, bytes that are not valid UTF-8 fail the statement
# with state 22021:
#   DBI->connect('dbi:SmartWire:host=nps;database=DEV;char_varchar_encoding=utf8', $u, $p);
#
# json_encoding (#1063) selects the decode of JSON, JSONB and JSONPATH
# values: auto (default: UTF-8, and LATIN9 when the bytes are not valid
# UTF-8), utf8 or latin9. An unknown value fails the connect.
#
#   DBI->connect('dbi:SmartWire:host=nps;database=DEV;security_level=3;'
#              . 'ssl_verify=full;ssl_root_cert=/etc/nz/ca.pem', $u, $p);
#
# Parameters are bound by injection-safe client-side interpolation (see
# Smart::Wire::Client::query_params — NPS's simple-query channel has no
# server-side binds). Verified live on NPS 7.2 and NPS 11.2.

use strict;
use warnings;
use DBI ();
use Smart::Wire::Client ();
use Smart::Wire::ErrorRules ();
use Scalar::Util ();

our $VERSION = '0.2.15';
our $drh;    # singleton driver handle

sub driver {
    return $drh if $drh;
    my ($class, $attr) = @_;
    $drh = DBI::_new_drh("${class}::dr", {
        Name        => 'SmartWire',
        Version     => $VERSION,
        Attribution => 'DBD::SmartWire by Smart Associates Limited',
    });
    return $drh;
}

sub CLONE { undef $drh }

# ---- driver handle -----------------------------------------------------------

package DBD::SmartWire::dr;
our $imp_data_size = 0;

# DSN keys that connect accepts. db and dbname are aliases of database.
# Any other key is refused, so a misspelt security option cannot be
# dropped in silence (#87).
our %DSN_KEYS = map { $_ => 1 } qw(host port database db dbname
    security_level ssl_verify ssl_root_cert local_data_dir unload_overwrite unload_timestamp
    require_forward_secrecy tcp_keepalive tcp_keepalive_idle
    tcp_keepalive_interval tcp_keepalive_count drain_timeout char_varchar_encoding
    json_encoding kerberos krb_host);
# Security options that the connect attribute hash can also give, with the
# driver prefix: { sw_ssl_verify => 'full', ... }. A DSN value wins.
our @ATTR_KEYS = qw(security_level ssl_verify ssl_root_cert local_data_dir unload_overwrite unload_timestamp
    require_forward_secrecy tcp_keepalive tcp_keepalive_idle
    tcp_keepalive_interval tcp_keepalive_count drain_timeout char_varchar_encoding
    json_encoding kerberos krb_host);

sub connect {
    my ($drh, $dsn, $user, $auth, $attr) = @_;
    # DSN: "host=...;database=...;port=...;security_level=...;ssl_verify=..."
    my %p;
    for my $part (split /;/, ($dsn // '')) {
        next if $part =~ /^\s*\z/;
        my ($k, $v) = split /=/, $part, 2;
        $k = lc($k // '');
        $k =~ s/^\s+|\s+\z//g;
        return $drh->set_err($DBI::stderr,
            "connect failed: unknown DSN key '$k' (accepted: "
            . join(', ', sort keys %DSN_KEYS) . ')')
            unless $DSN_KEYS{$k};
        $p{$k} = $v;
    }
    for my $k (@ATTR_KEYS) {
        my $v = ref $attr eq 'HASH' ? delete $attr->{"sw_$k"} : undef;
        $p{$k} //= $v;
    }
    my $client = eval {
        Smart::Wire::Client->connect(
            host           => $p{host},
            port           => $p{port},
            database       => $p{database} // $p{db} // $p{dbname},
            user           => $user,
            password       => $auth,
            security_level => $p{security_level},
            ssl_verify     => $p{ssl_verify},
            ssl_root_cert  => $p{ssl_root_cert},
            local_data_dir => $p{local_data_dir},
            unload_overwrite => $p{unload_overwrite},
            unload_timestamp => $p{unload_timestamp},
            require_forward_secrecy => $p{require_forward_secrecy},
            tcp_keepalive          => $p{tcp_keepalive},
            tcp_keepalive_idle     => $p{tcp_keepalive_idle},
            tcp_keepalive_interval => $p{tcp_keepalive_interval},
            tcp_keepalive_count    => $p{tcp_keepalive_count},
            drain_timeout          => $p{drain_timeout},
            char_varchar_encoding  => $p{char_varchar_encoding},    # #951
            json_encoding          => $p{json_encoding},            # #1063
            kerberos               => $p{kerberos},    # #984
            krb_host               => $p{krb_host},    # #984
        );
    };
    if (!$client) {
        (my $e = $@) =~ s/ at .*//s;
        return $drh->set_err($DBI::stderr, "connect failed: $e");
    }
    my ($outer, $dbh) = DBI::_new_dbh($drh, { Name => $dsn });
    $dbh->STORE(Active => 1);
    $dbh->{sw_client} = $client;
    # sw_transaction hands the OUTER handle to the code of the caller: a
    # setting such as AutoCommit goes through DBI only on the outer handle.
    # A weak link, so that the two handles do not keep each other alive.
    $dbh->{sw_outer} = $outer;
    Scalar::Util::weaken($dbh->{sw_outer});
    return $outer;
}

sub data_sources { return ('dbi:SmartWire:') }

# ---- database handle ---------------------------------------------------------

package DBD::SmartWire::db;
our $imp_data_size = 0;

sub prepare {
    my ($dbh, $statement, @attribs) = @_;
    my ($outer, $sth) = DBI::_new_sth($dbh, { Statement => $statement });
    # count '?' placeholders outside literals, quoted identifiers and
    # comments for NUM_OF_PARAMS, with the same lexer as the render (#80)
    my @pos = eval { Smart::Wire::Client::_placeholder_positions($statement) };
    if ($@) {
        (my $e = $@) =~ s/ at .*//s;
        return $dbh->set_err($DBI::stderr, $e);
    }
    $sth->STORE(NUM_OF_PARAMS => scalar @pos);
    return $outer;
}

# The channel is auto-commit, but a caller can open a transaction with BEGIN
# SQL. #237: commit and rollback then end THAT transaction. The old no-op
# commit returned 1 after an error in the transaction, while the server
# rolled the work back: silent data loss. Now commit sends COMMIT and fails
# ("rolled back, not committed") for a failed transaction. With no open
# transaction both warn "commit ineffective with AutoCommit enabled", as DBI
# drivers do (#256), and return true: there is no work to commit or lose.
#
# #256: the error carries its SQLSTATE in $dbh->state: 40000 when the server
# rolled the transaction back, 08007 when the link failed before the answer
# to COMMIT (the outcome is not known).
#
# #817: a server error has no SQLSTATE of its own (NPS sends only text). The
# rows of Smart::Wire::ErrorRules (a copy of the Python driver's
# error-rules.json) map the text to one; the text itself stays unchanged.
# A code that the driver itself wrote in the text, "(SQLSTATE xxxxx)", wins.
# Review of PR #827: only a server error is mapped. Smart::Wire::Client
# gives it as an error object with ->sqlstate; pass that object (the raw $@)
# as $raw; $state is an explicit code. A driver-made text is never mapped: a rule could match it by
# chance ("out of range"). With no state, DBI itself reports S1000: DBI
# gives that default for any error with an empty state, so undef is not
# possible at the DBI level.
sub _set_err {
    my ($h, $e, $raw, $state) = @_;    # $state: an explicit code, or undef
    $state = $raw->sqlstate
        if !defined $state && Scalar::Util::blessed($raw) && $raw->can('sqlstate');
    ($state) = $e =~ /\(SQLSTATE ([0-9A-Z]{5})\)/ unless defined $state;
    return $h->set_err($DBI::stderr, $e, $state);
}
sub _end_tx {
    my ($dbh, $sql) = @_;
    my $client = $dbh->{sw_client} or return $dbh->set_err($DBI::stderr, 'connection is closed');
    # A closed connection must never read as a good commit: the close set the
    # status to idle, but the server rolled back a transaction that was open.
    unless ($client->{s}) {
        return $dbh->set_err($DBI::stderr, 'connection is closed'
            . ($client->closed_in_transaction
               ? '; the server rolled back the open transaction, so it was rolled back, not committed'
               : ''));
    }
    if ($client->transaction_status eq 'idle') {
        # #481: with AutoCommit off and no statement since the last end, there
        # is no work to end. That is normal DBI use, so do not warn.
        return 1 if $dbh->{sw_autocommit_off};
        warn lc($sql) . " ineffective with AutoCommit enabled\n" if $dbh->FETCH('Warn');
        return 1;
    }
    my $ok = eval { $client->query($sql); 1 };
    return 1 if $ok;
    my $raw = $@;
    (my $e = "$raw") =~ s/ at \S+ line \d+.*//s;
    return _set_err($dbh, $e, $raw);
}
# Inside sw_transaction only the end of the block commits or rolls back. An
# early commit() would make the rest of the block a second transaction, and an
# error after it could no longer undo the committed part.
sub _refuse_in_block {
    my ($dbh, $what) = @_;
    return $dbh->set_err($DBI::stderr, "$what inside sw_transaction(): the block commits or rolls back at its end");
}
sub commit   { return _refuse_in_block($_[0], 'commit()')   if $_[0]{sw_tx_block}; _end_tx($_[0], 'COMMIT') }
sub rollback { return _refuse_in_block($_[0], 'rollback()') if $_[0]{sw_tx_block}; _end_tx($_[0], 'ROLLBACK') }

# CATALOG-AND-LOAD.md section 6: one transaction around a block of code.
#
#   $dbh->func(sub { my ($dbh) = @_; $dbh->do(...); $dbh->do(...) }, 'sw_transaction');
#
# DBI has no such block: begin_work, commit and rollback are the pieces. The
# block commits when the code returns. When the code dies, the transaction is
# rolled back and the same error goes on to the caller. A statement of the
# block that failed, with the error caught by the code, makes the commit at
# the end fail with SQLSTATE 40000 ("rolled back, not committed"); the call
# then returns undef with $dbh->err set (it dies with RaiseError). The block
# must start with no open transaction: NPS has no savepoints, so a nested
# block, or a block while a transaction is open, is a DBI error and the code
# does not run. Inside the block commit, rollback, a change of AutoCommit and
# a COMMIT or ROLLBACK statement fail. AutoCommit has its old value after the
# block. Returns what the code returns.
sub sw_transaction {
    my ($dbh, $code) = @_;
    my $client = $dbh->{sw_client} or return $dbh->set_err($DBI::stderr, 'connection is closed');
    return $dbh->set_err($DBI::stderr, 'sw_transaction needs a code reference') unless ref $code eq 'CODE';
    return $dbh->set_err($DBI::stderr, 'nested sw_transaction(): NPS has no savepoints, so a block cannot hold another block')
        if $dbh->{sw_tx_block};
    return $dbh->set_err($DBI::stderr, 'sw_transaction(): a transaction is already open; commit or roll back before the block')
        if !$client->{s} || $client->transaction_status ne 'idle';
    my $was_off = $dbh->{sw_autocommit_off};
    # The block owns the transaction: the next statement sends BEGIN.
    $dbh->{sw_autocommit_off} = 1;
    $dbh->{sw_tx_block} = 1;
    $client->{tx_block} = 1;
    my $want = wantarray;
    my @ret;
    my $ok = eval {
        my $outer = $dbh->{sw_outer} // $dbh;
        if ($want) { @ret = $code->($outer) } elsif (defined $want) { $ret[0] = $code->($outer) } else { $code->($outer) }
        1;
    };
    my $err = $@;
    $dbh->{sw_tx_block} = 0;
    $client->{tx_block} = 0;
    if ($ok) {
        # A failed transaction: COMMIT rolls back and fails with 40000.
        my $done = eval { _end_tx($dbh, 'COMMIT') };
        my $raised = $@;
        $dbh->{sw_autocommit_off} = $was_off;
        die $raised if $raised;    # RaiseError: the error of the commit
        return unless $done;
        return $want ? @ret : $ret[0];
    }
    if ($client->{s} && $client->transaction_status ne 'idle') {
        eval { $client->query('ROLLBACK'); 1 }
            or warn "smartwire: WARNING - sw_transaction(): the ROLLBACK after an error failed: $@";
    }
    $dbh->{sw_autocommit_off} = $was_off;
    die $err;
}

sub ping {
    my $dbh = shift;
    my $client = $dbh->{sw_client} or return 0;
    # #237: in a failed transaction the driver refuses every statement but
    # ROLLBACK, so SELECT 1 cannot go. The server answered the last statement,
    # so the session is alive: report that and send nothing.
    return $client->{s} ? 1 : 0 if $client->transaction_status eq 'failed';
    # #816: an open stream makes every other statement fail with "busy". The
    # server sends that stream now, so the session is alive: a ping of 0
    # here would make a pool drop a good connection.
    if ($client->{stream}) {
        $client->check_held_cancel;    # #1066: the 30 s bound of a held cancel
        return $client->{s} ? 1 : 0;
    }
    my $res = eval { $client->query('SELECT 1') };
    return $res ? 1 : 0;
}

sub disconnect {
    my $dbh = shift;
    $dbh->{sw_client}->disconnect if $dbh->{sw_client};
    $dbh->STORE(Active => 0);
    return 1;
}

sub STORE {
    my ($dbh, $attr, $val) = @_;
    if ($attr eq 'AutoCommit') {
        # #481: AutoCommit=0 (also from begin_work and connect attributes) was
        # refused, but DBI with RaiseError off went on, and every statement
        # autocommitted while commit and rollback returned 1. Now AutoCommit=0
        # is real: execute sends BEGIN before the first statement of each unit
        # of work, and commit or rollback ends it. The #237 rules then apply:
        # 25P02 after an error until rollback, 40000 for COMMIT of a failed
        # transaction.
        # Inside sw_transaction the block owns the transaction.
        return _refuse_in_block($dbh, 'a change of AutoCommit') if $dbh->{sw_tx_block};
        if (!$val) { $dbh->{sw_autocommit_off} = 1; return 1 }
        # DBI: a switch from off to on commits the pending work. If that
        # COMMIT fails, AutoCommit stays off, so the caller sees the error
        # and still controls the transaction.
        if ($dbh->{sw_autocommit_off} && $dbh->{sw_client} && $dbh->{sw_client}{s}
            && $dbh->{sw_client}->transaction_status ne 'idle') {
            _end_tx($dbh, 'COMMIT') or return;
        }
        $dbh->{sw_autocommit_off} = 0;
        return 1;
    }
    return $dbh->SUPER::STORE($attr, $val);
}

sub FETCH {
    my ($dbh, $attr) = @_;
    return $dbh->{sw_autocommit_off} ? 0 : 1 if $attr eq 'AutoCommit';
    # #984: the NOTICE texts of the last statement of the connection.
    return $dbh->{sw_client} ? $dbh->{sw_client}->notices : [] if $attr eq 'sw_notices';
    # Section 6: the command tag of the last statement of the connection.
    return $dbh->{sw_client} ? $dbh->{sw_client}->status_message : undef if $attr eq 'sw_statusmessage';
    return $dbh->SUPER::FETCH($attr);
}

# #984: DBI type_info_all, so that $dbh->type_info works. One row per NPS
# SQL type, with the names and sizes of the JDBC getTypeInfo (#505, #506).
# Columns: TYPE_NAME, DATA_TYPE, COLUMN_SIZE, CREATE_PARAMS, MAXIMUM_SCALE.
our @TYPE_INFO = (
    ['NATIONAL CHARACTER VARYING', DBI::SQL_WVARCHAR(),   16000, 'length', 0],
    ['NATIONAL CHARACTER',         DBI::SQL_WCHAR(),      16000, 'length', 0],
    ['BIGINT',                     DBI::SQL_BIGINT(),     19,    undef,    0],
    ['BYTEINT',                    DBI::SQL_TINYINT(),    3,     undef,    0],
    ['BINARY VARYING',             DBI::SQL_VARBINARY(),  64000, 'length', 0],
    ['CHARACTER',                  DBI::SQL_CHAR(),       64000, 'length', 0],
    ['NUMERIC',                    DBI::SQL_NUMERIC(),    38,    'precision,scale', 38],
    ['INTEGER',                    DBI::SQL_INTEGER(),    10,    undef,    0],
    ['SMALLINT',                   DBI::SQL_SMALLINT(),   5,     undef,    0],
    ['REAL',                       DBI::SQL_REAL(),       7,     undef,    0],
    ['DOUBLE PRECISION',           DBI::SQL_DOUBLE(),     15,    undef,    0],
    ['CHARACTER VARYING',          DBI::SQL_VARCHAR(),    64000, 'length', 0],
    ['INTERVAL',                   DBI::SQL_INTERVAL(),   49,    undef,    6],
    ['BOOLEAN',                    DBI::SQL_BOOLEAN(),    1,     undef,    0],
    ['DATE',                       DBI::SQL_TYPE_DATE(),  10,    undef,    0],
    ['TIME',                       DBI::SQL_TYPE_TIME(),  15,    undef,    6],
    ['TIMESTAMP',                  DBI::SQL_TYPE_TIMESTAMP(), 26, undef,   6],
    ['TIME WITH TIME ZONE',        DBI::SQL_TYPE_TIME_WITH_TIMEZONE(), 21, undef, 6],
);
sub type_info_all {
    my %num = map { $_ => 1 } (DBI::SQL_TINYINT(), DBI::SQL_SMALLINT(), DBI::SQL_INTEGER(),
        DBI::SQL_BIGINT(), DBI::SQL_REAL(), DBI::SQL_DOUBLE(), DBI::SQL_NUMERIC());
    my %text = map { $_ => 1 } (DBI::SQL_CHAR(), DBI::SQL_VARCHAR(), DBI::SQL_WCHAR(), DBI::SQL_WVARCHAR());
    my $i = 0;
    my %idx = map { $_ => $i++ } qw(TYPE_NAME DATA_TYPE COLUMN_SIZE LITERAL_PREFIX LITERAL_SUFFIX
        CREATE_PARAMS NULLABLE CASE_SENSITIVE SEARCHABLE UNSIGNED_ATTRIBUTE FIXED_PREC_SCALE
        AUTO_UNIQUE_VALUE LOCAL_TYPE_NAME MINIMUM_SCALE MAXIMUM_SCALE SQL_DATA_TYPE
        SQL_DATETIME_SUB NUM_PREC_RADIX INTERVAL_PRECISION);
    # DBI wants the rows ordered by DATA_TYPE.
    my @rows = map {
        my ($name, $dt, $size, $params, $maxscale) = @$_;
        my $quote = $text{$dt} || $dt == DBI::SQL_INTERVAL() || $dt == DBI::SQL_TYPE_DATE()
                 || $dt == DBI::SQL_TYPE_TIME() || $dt == DBI::SQL_TYPE_TIMESTAMP()
                 || $dt == DBI::SQL_TYPE_TIME_WITH_TIMEZONE() ? "'" : undef;
        [ $name, $dt, $size, $quote, $quote, $params, 1, $text{$dt} ? 1 : 0, 3,
          $num{$dt} ? 0 : undef, 0, $num{$dt} ? 0 : undef, $name, 0, $maxscale,
          $dt, undef, $num{$dt} ? 10 : undef, undef ]
    } sort { $a->[1] <=> $b->[1] } @TYPE_INFO;
    return [ \%idx, @rows ];
}

# ---- catalog (#1020) ------------------------------------------------------------
# The DBI catalog methods and the driver methods read every catalog query
# and DDL rule from catalog-queries.json through Smart::Wire::Catalog. No
# catalog SQL is in this file.
#
# A real failure (a server error, a lost link, a wrong argument) sets the
# DBI error and returns undef. It never gives an empty result. The four DBI
# standard methods give a result with no rows for an object that does not
# exist, as DBI callers expect. The driver methods (sw_columns, sw_keys,
# sw_ddl, ...) fail for such an object, with state 42704.

# Run a function of Smart::Wire::Catalog on the client of this handle.
sub _catalog {
    my ($dbh, $fn, @args) = @_;
    require Smart::Wire::Catalog;
    my $client = $dbh->{sw_client} or return $dbh->set_err($DBI::stderr, 'connection is closed');
    my $r = eval { Smart::Wire::Catalog->can($fn)->($client, @args) };
    return $r if defined $r;
    my $raw = $@;
    (my $e = "$raw") =~ s/ at \S+ line \d+.*//s;
    return _set_err($dbh, $e, $raw);
}

# Driver methods, called through DBI func:
#   my $rows = $dbh->func(schema_pattern => 'ADMIN', 'sw_procedures');
#   my $text = $dbh->func('table', 'ORDERS', schema => 'ADMIN', 'sw_ddl');
# Each takes the arguments of the function of the same name in
# Smart::Wire::Catalog (after the connection) and returns its result, or
# undef with the DBI error set.
for my $fn (qw(databases schemas tables views columns procedures synonyms sequences keys
               ddl ddl_statements table_sizes sessions running_queries query_history users groups
               group_members functions aggregates objects plain_views external_table export_ddl)) {
    no strict 'refs';
    *{"sw_$fn"} = sub { my $dbh = shift; return _catalog($dbh, $fn, @_) };
}
sub sw_catalog_query { my $dbh = shift; return _catalog($dbh, 'query', @_) }

# CATALOG-AND-LOAD.md section 7: the bulk load through DBI func.
#   my $res = $dbh->func('orders', \@rows, columns => ['id', 'name'], 'sw_load_rows');
#   my $res = $dbh->func('orders', '/data/orders.csv', 'sw_load_csv');
# Each takes the arguments of the function of the same name in
# Smart::Wire::Load (after the connection) and returns its result, or undef
# with the DBI error set (the state is the SQLSTATE of the error, when it
# has one). The load runs in the DBI transaction: with AutoCommit off it
# never commits. $DBI::err is set, and the error object with its bad_rows
# is in $dbh->{sw_load_error}.
for my $fn (qw(load_rows load_csv)) {
    no strict 'refs';
    *{"sw_$fn"} = sub {
        my ($dbh, @args) = @_;
        require Smart::Wire::Load;
        $dbh->{sw_load_error} = undef;
        return $dbh->set_err($DBI::stderr, 'connection is closed') unless $dbh->{sw_client};
        my $outer = $dbh->{sw_outer} // $dbh;
        my $r = eval { Smart::Wire::Load->can($fn)->($outer, @args) };
        return $r if $r;
        my $raw = $@;
        $dbh->{sw_load_error} = $raw;
        (my $e = "$raw") =~ s/ at \S+ line \d+.*//s;
        $e =~ s/\s+\z//;
        return _set_err($dbh, $e, $raw);
    };
}

# As _catalog, but an object that does not exist gives an empty list. The DBI
# standard methods pass names as NPS stores them (a catalog list gave them),
# so nothing folds here: 'MixedCase' stays MixedCase. The sw_ driver methods
# above fold a plain name, as an SQL statement does.
sub _catalog_or_empty {
    my ($dbh, $fn, @args) = @_;
    require Smart::Wire::Catalog;
    my $client = $dbh->{sw_client} or die "connection is closed\n";
    my $r = eval { no warnings 'once'; local $Smart::Wire::Catalog::AS_STORED = 1; Smart::Wire::Catalog->can($fn)->($client, @args) };
    return $r if defined $r;
    my $e = $@;
    return undef if Scalar::Util::blessed($e) && $e->isa('Smart::Wire::Catalog::Error') && $e->not_found;
    die $e;
}

# A result of a catalog method as a statement handle (DBD::Sponge, a part of DBI).
sub _catalog_sth {
    my ($dbh, $what, $names, $rows) = @_;
    my $sponge = DBI->connect('dbi:Sponge:', '', '', { RaiseError => 1, PrintError => 0 });
    return $sponge->prepare($what, { rows => $rows, NAME => $names, NUM_OF_FIELDS => scalar @$names });
}

# Run $code and give its rows as a statement handle; a die sets the DBI error.
sub _catalog_result {
    my ($dbh, $what, $names, $code) = @_;
    my $rows = eval { $code->() };
    if (!$rows) {
        my $raw = $@;
        (my $e = "$raw") =~ s/ at \S+ line \d+.*//s;
        return _set_err($dbh, "$what failed: $e", $raw);
    }
    return _catalog_sth($dbh, $what, $names, $rows);
}

sub _blank { !defined $_[0] || $_[0] eq '' }

# The exact name that a LIKE pattern stands for, or undef when the pattern
# has a wildcard (an '_' or '%' with no backslash before it).
sub _like_exact {
    my ($pattern) = @_;
    return undef if _blank($pattern);
    my ($name, $i, $n) = ('', 0, length $pattern);
    while ($i < $n) {
        my $ch = substr($pattern, $i++, 1);
        if ($ch eq '\\' && $i < $n) { $name .= substr($pattern, $i++, 1); next }
        return undef if $ch eq '%' || $ch eq '_';
        $name .= $ch;
    }
    return $name;
}

# A LIKE pattern as a regex, with the NPS escape character (a backslash).
sub _like_regex {
    my ($pattern) = @_;
    my ($re, $i, $n) = ('', 0, length $pattern);
    while ($i < $n) {
        my $ch = substr($pattern, $i++, 1);
        if ($ch eq '\\' && $i < $n) { $re .= quotemeta substr($pattern, $i++, 1) }
        elsif ($ch eq '%') { $re .= '.*' }
        elsif ($ch eq '_') { $re .= '.' }
        else { $re .= quotemeta $ch }
    }
    return qr/\A$re\z/s;
}

our @TABLE_INFO_NAMES = qw(TABLE_CAT TABLE_SCHEM TABLE_NAME TABLE_TYPE REMARKS);
# The table types of table_info and the catalog function that lists each.
our @TABLE_TYPES = (['TABLE', 'tables'], ['EXTERNAL TABLE', 'tables'], ['TEMP TABLE', 'tables'],
                    ['VIEW', 'views'], ['SYNONYM', 'synonyms'], ['SEQUENCE', 'sequences']);
our %TABLE_NAME_FIELD = (tables => 'tablename', views => 'viewname', synonyms => 'synonym_name',
                         sequences => 'seqname');

# DBI table_info. $catalog is a database name (undef or '': the current
# database). $schema and $table are LIKE patterns (a backslash escapes '_'
# and '%'). $type is a list such as "TABLE,VIEW"; with none, every type of
# @TABLE_TYPES. The three DBI special cases list the databases ('%', '',
# ''), the schemas ('', '%', '') and the table types ('', '', '', '%').
sub table_info {
    my ($dbh, $catalog, $schema, $table, $type) = @_;
    return _catalog_result($dbh, 'table_info', \@TABLE_INFO_NAMES, sub {
        if (defined $catalog && $catalog eq '%' && _blank($schema) && _blank($table)) {
            return [ map { [$_->{database}, undef, undef, undef, undef] }
                     @{ _catalog_or_empty($dbh, 'databases') } ];
        }
        if (_blank($catalog) && defined $schema && $schema eq '%' && _blank($table)) {
            return [ map { [$_->{database}, $_->{schema}, undef, undef, undef] }
                     @{ _catalog_or_empty($dbh, 'schemas') } ];
        }
        if (_blank($catalog) && _blank($schema) && _blank($table) && defined $type && $type eq '%') {
            return [ map { [undef, undef, undef, $_->[0], undef] } @TABLE_TYPES ];
        }
        my %want;
        for my $t (split /,/, $type // '') {
            $t =~ s/^\s*'?|'?\s*$//g;
            $want{ uc $t } = 1 if length $t;
        }
        my %o = (database => _blank($catalog) ? undef : $catalog,
                 schema_pattern => _blank($schema) ? undef : $schema,
                 pattern => _blank($table) ? undef : $table);
        my (%done, @rows);
        for my $tt (@TABLE_TYPES) {
            my ($name, $fn) = @$tt;
            next if (%want && !$want{$name}) || $done{$fn}++;
            for my $r (@{ _catalog_or_empty($dbh, $fn, %o) }) {
                my $rtype = $fn eq 'tables' ? $r->{objtype} : $name;
                next if %want && !$want{ uc($rtype // '') };
                push @rows, [$r->{database}, $r->{schema}, $r->{ $TABLE_NAME_FIELD{$fn} }, $rtype, $r->{description}];
            }
        }
        return [ sort { ($a->[3] // '') cmp ($b->[3] // '') || ($a->[1] // '') cmp ($b->[1] // '')
                        || ($a->[2] // '') cmp ($b->[2] // '') } @rows ];
    });
}

our @COLUMN_INFO_NAMES = qw(TABLE_CAT TABLE_SCHEM TABLE_NAME COLUMN_NAME DATA_TYPE TYPE_NAME
    COLUMN_SIZE BUFFER_LENGTH DECIMAL_DIGITS NUM_PREC_RADIX NULLABLE REMARKS COLUMN_DEF
    SQL_DATA_TYPE SQL_DATETIME_SUB CHAR_OCTET_LENGTH ORDINAL_POSITION IS_NULLABLE);

# The relations (schema, name) that the patterns of a DBI call name. Exact
# names need no list query.
sub _relations {
    my ($dbh, $catalog, $schema, $table, @fns) = @_;
    my ($s, $t) = (_like_exact($schema), _like_exact($table));
    return ([$s, $t]) if defined $s && defined $t;
    my %o = (database => _blank($catalog) ? undef : $catalog,
             schema_pattern => _blank($schema) ? undef : $schema,
             pattern => _blank($table) ? undef : $table);
    my @found;
    for my $fn (@fns) {
        push @found, map { [$_->{schema}, $_->{ $TABLE_NAME_FIELD{$fn} }] } @{ _catalog_or_empty($dbh, $fn, %o) };
    }
    return sort { $a->[0] cmp $b->[0] || $a->[1] cmp $b->[1] } @found;
}

sub _true_text { defined $_[0] && $_[0] =~ /\A(?:t|true|1)\z/i }

# DBI column_info. $schema, $table and $column are LIKE patterns.
sub column_info {
    my ($dbh, $catalog, $schema, $table, $column) = @_;
    return _catalog_result($dbh, 'column_info', \@COLUMN_INFO_NAMES, sub {
        my $db = _blank($catalog) ? undef : $catalog;
        my $col_re = _blank($column) ? undef : _like_regex($column);
        my @rows;
        for my $rel (_relations($dbh, $catalog, $schema, $table, 'tables', 'views')) {
            my $cols = _catalog_or_empty($dbh, 'columns', $rel->[1], schema => $rel->[0], database => $db)
                or next;    # no such relation: no rows
            for my $c (@$cols) {
                next if $col_re && $c->{attname} !~ $col_re;
                my ($t, $p, $s) = @{ $DBD::SmartWire::st::OID_TYPES{ $c->{atttypid} // '' }
                                     // [DBI::SQL_UNKNOWN_TYPE(), undef, undef] };
                # The declared size is in the type text: NUMERIC(10,2), CHARACTER VARYING(20).
                my ($size, $digits) = ($c->{format_type} // '') =~ /\(([0-9]+)(?:,([0-9]+))?\)/;
                $size   //= (defined $p && $p =~ /\A[0-9]+\z/) ? $p : undef;
                $digits //= (defined $s && $s =~ /\A[0-9]+\z/) ? $s : undef;
                my $notnull = _true_text($c->{attnotnull});
                my $numeric = $DBD::SmartWire::st::NUMERIC_SQL_TYPES{$t} ? 10 : undef;
                my $char = grep { $t == $_ } DBI::SQL_CHAR(), DBI::SQL_VARCHAR(), DBI::SQL_WCHAR(), DBI::SQL_WVARCHAR();
                push @rows, [$c->{database}, $c->{schema}, $c->{relation}, $c->{attname}, $t,
                    $c->{format_type}, $size, $c->{attcolleng}, $digits, $numeric, $notnull ? 0 : 1,
                    $c->{description}, $c->{coldefault}, $t, undef, $char ? $c->{attcolleng} : undef,
                    $c->{attnum}, $notnull ? 'NO' : 'YES'];
            }
        }
        return \@rows;
    });
}

# The keys of the tables that the names of a DBI call give.
sub _keys_of {
    my ($dbh, $catalog, $schema, $table) = @_;
    die "a table name is needed\n" if _blank($table);
    my $db = _blank($catalog) ? undef : $catalog;
    # The DBI key methods take names, not patterns: match each one exactly.
    my @rels = _blank($schema)
        ? _relations($dbh, $catalog, undef, Smart::Wire::Catalog::escape_like($table), 'tables')
        : ([$schema, $table]);
    return grep { defined } map { _catalog_or_empty($dbh, 'keys', $_->[1], schema => $_->[0], database => $db) } @rels;
}

# DBI primary_key_info. The names are exact, as NPS stores them. With no
# schema: the table of that name in every schema.
sub primary_key_info {
    my ($dbh, $catalog, $schema, $table) = @_;
    return _catalog_result($dbh, 'primary_key_info',
        [qw(TABLE_CAT TABLE_SCHEM TABLE_NAME COLUMN_NAME KEY_SEQ PK_NAME)], sub {
            require Smart::Wire::Catalog;
            return [ map { [@$_{qw(database schema relation attname conseq constraintname)}] }
                     map { @{ $_->{primary_key} } } _keys_of($dbh, $catalog, $schema, $table) ];
        });
}

our %KEY_RULES = ('CASCADE' => 0, 'RESTRICT' => 1, 'SET NULL' => 2, 'NO ACTION' => 3, 'SET DEFAULT' => 4);

# DBI foreign_key_info. With a foreign-key table: the keys of that table
# (for one primary-key table, when it is given too). With only a
# primary-key table: the keys of other tables that refer to it.
sub foreign_key_info {
    my ($dbh, $pk_cat, $pk_schema, $pk_table, $fk_cat, $fk_schema, $fk_table) = @_;
    return _catalog_result($dbh, 'foreign_key_info',
        [qw(PKTABLE_CAT PKTABLE_SCHEM PKTABLE_NAME PKCOLUMN_NAME FKTABLE_CAT FKTABLE_SCHEM FKTABLE_NAME
            FKCOLUMN_NAME KEY_SEQ UPDATE_RULE DELETE_RULE FK_NAME PK_NAME DEFERRABILITY UNIQUE_OR_PRIMARY)], sub {
            require Smart::Wire::Catalog;
            my @keys = !_blank($fk_table)
                ? map { @{ $_->{foreign_keys} } } _keys_of($dbh, $fk_cat, $fk_schema, $fk_table)
                : map { @{ $_->{referencing_keys} } } _keys_of($dbh, $pk_cat, $pk_schema, $pk_table);
            if (!_blank($fk_table)) {
                @keys = grep { $_->{pkrelation} eq $pk_table } @keys if !_blank($pk_table);
                @keys = grep { $_->{pkschema} eq $pk_schema } @keys if !_blank($pk_schema);
            }
            return [ map {
                my $k = $_;
                my $defer = ($k->{deferrable} // '') =~ /\ANOT /i ? 7
                          : ($k->{deferred} // '') =~ /DEFERRED/i ? 5 : 6;
                [@$k{qw(pkdatabase pkschema pkrelation pkattname database schema relation attname conseq)},
                 $KEY_RULES{ uc($k->{updt_type} // '') }, $KEY_RULES{ uc($k->{del_type} // '') },
                 $k->{constraintname}, $k->{refconstrname}, $defer, undef]
            } @keys ];
        });
}

sub DESTROY { my $dbh = shift; $dbh->disconnect if $dbh->FETCH('Active') }

# ---- statement handle --------------------------------------------------------

package DBD::SmartWire::st;
our $imp_data_size = 0;

# DBI SQL types that bind a number: TINYINT, BIGINT, NUMERIC, DECIMAL,
# INTEGER, SMALLINT, FLOAT, REAL, DOUBLE.
our %NUMERIC_SQL_TYPES = map { $_ => 1 } (-6, -5, 2, 3, 4, 5, 6, 7, 8);

# #984: the DBI column attributes TYPE, PRECISION and SCALE of each NPS type
# OID (the mapping of JDBC #229, #281, #506). Each row: the DBI SQL type, then
# the precision and the scale of a type with a fixed size, or 'num' (NUMERIC:
# both from the modifier) or 'len' (a character or binary length from the
# modifier). undef means not known; DBI defines undef for that.
our %OID_TYPES = (
    16   => [DBI::SQL_BOOLEAN(),   1,  0],
    21   => [DBI::SQL_SMALLINT(),  5,  0],
    23   => [DBI::SQL_INTEGER(),   10, 0],
    20   => [DBI::SQL_BIGINT(),    19, 0],
    2500 => [DBI::SQL_TINYINT(),   3,  0],
    700  => [DBI::SQL_REAL(),      7,  undef],
    701  => [DBI::SQL_DOUBLE(),    15, undef],
    1700 => [DBI::SQL_NUMERIC(),   'num'],
    1082 => [DBI::SQL_TYPE_DATE(), 10, 0],
    1083 => [DBI::SQL_TYPE_TIME(), 15, 6],
    1266 => [DBI::SQL_TYPE_TIME_WITH_TIMEZONE(), 21, 6],
    1114 => [DBI::SQL_TYPE_TIMESTAMP(), 26, 6],
    1184 => [DBI::SQL_TYPE_TIMESTAMP(), 26, 6],    # the OID NPS sends for TIMESTAMP
    1186 => [DBI::SQL_INTERVAL(),  49, undef],
    18   => [DBI::SQL_CHAR(),      1,  undef],     # the one-byte "char" of the catalogs
    1042 => [DBI::SQL_CHAR(),      'len'],
    1043 => [DBI::SQL_VARCHAR(),   'len'],
    705  => [DBI::SQL_VARCHAR(),   undef, undef],  # unknown: a text value
    2522 => [DBI::SQL_WCHAR(),     'len'],
    2530 => [DBI::SQL_WVARCHAR(),  'len'],
    25   => [DBI::SQL_LONGVARCHAR(), undef, undef],
    2568 => [DBI::SQL_VARBINARY(), 'len'],
    2569 => [DBI::SQL_VARBINARY(), undef, undef],  # a hex literal (#666)
    2552 => [DBI::SQL_VARBINARY(), undef, undef],  # ST_GEOMETRY: raw bytes
);

# TYPE, PRECISION, SCALE and NULLABLE of the columns. $header is the typmod
# header of the session (Smart::Wire::Client::typmod_header) or undef.
sub _column_meta {
    my ($cols, $header) = @_;
    my (@type, @prec, @scale);
    for my $c (@$cols) {
        my ($t, $p, $s) = @{ $OID_TYPES{ $c->{oid} } // [DBI::SQL_UNKNOWN_TYPE(), undef, undef] };
        my $m = (defined $header && defined $c->{typmod} && $c->{typmod} >= 0)
              ? $c->{typmod} - $header : undef;
        $m = undef if defined $m && $m < 0;
        if (defined $p && $p eq 'num') {
            ($p, $s) = defined $m ? (($m >> 16) & 0xffff, $m & 0xffff) : (undef, undef);
        }
        elsif (defined $p && $p eq 'len') { ($p, $s) = ($m, undef) }
        push @type, $t;
        push @prec, $p;
        push @scale, $s;
    }
    # The row descriptor has no NOT NULL flag: 2 is DBI's "not known".
    return { TYPE => \@type, PRECISION => \@prec, SCALE => \@scale, NULLABLE => [ (2) x @$cols ] };
}

# #984: make $res (a result with columns) the current result set of $sth.
sub _set_result {
    my ($sth, $res, $header) = @_;
    $sth->{nz_result} = $res;
    $sth->{nz_pos} = 0;
    my $n = scalar @{ $res->{columns} };
    # DBI keeps the row buffer of NUM_OF_FIELDS; a set with another column
    # count needs the new value (more_results).
    $sth->STORE(NUM_OF_FIELDS => $n) unless ($sth->FETCH('NUM_OF_FIELDS') // -1) == $n;
    # DBI caches NAME_lc, NAME_uc and the three NAME_*hash attributes at
    # the first read. A new result set must drop them, or the caller reads
    # the column names of the previous set.
    delete @{$sth}{qw(NAME_lc NAME_uc NAME_hash NAME_lc_hash NAME_uc_hash)};
    $sth->{NAME} = [ map { $_->{name} } @{ $res->{columns} } ];
    $sth->{nz_meta} = _column_meta($res->{columns}, $header);
    $sth->STORE(Active => 1);
}

sub bind_param {
    my ($sth, $index, $value, $attr) = @_;
    # #484: honour the SQL type. A character, date or other non-numeric type
    # makes the value quoted text; a numeric type sends a number bare. With
    # no type, the Perl value decides (see Smart::Wire::Client::_literal).
    my $t = ref $attr eq 'HASH' ? $attr->{TYPE} : $attr;
    if (defined $t && $t =~ /^-?[0-9]+\z/) {
        $value = { value => $value, type => $NUMERIC_SQL_TYPES{$t} ? 'number' : 'text' };
    }
    $sth->{nz_params}[$index - 1] = $value;
    return 1;
}

# DBI $sth->cancel (#188): ask the server to stop the running statement, for
# example from an alarm handler. See Smart::Wire::Client::cancel.
# #1066 (docs/session-settings.md 9.6.4): cancel acts on the statement of
# THIS handle. While another handle of the connection streams its result,
# this handle runs nothing, so cancel does nothing and returns 0. Before, it
# cancelled the stream of the other handle.
sub cancel {
    my $sth = shift;
    my $client = $sth->{Database}{sw_client} or return 0;
    my $stream = $client->{stream};
    return 0 if $stream && !$sth->{nz_executing}
             && !($sth->{nz_stream} && $sth->{nz_stream} == $stream);
    return $client->cancel;
}

sub execute {
    my ($sth, @params) = @_;
    my @bind = @params ? @params : @{ $sth->{nz_params} // [] };
    my $dbh    = $sth->{Database};
    my $client = $dbh->{sw_client};
    # #816: a new execute ends the open stream of this handle first.
    $sth->finish if $sth->{nz_stream};
    my ($stream, $more);
    local $sth->{nz_executing} = 1;    # #1066: cancel from a signal handler acts on this handle
    my $res    = eval {
        # #481: AutoCommit off and no open transaction: open one first, unless
        # the statement itself starts or ends a transaction.
        if ($dbh->{sw_autocommit_off} && $client->transaction_status eq 'idle'
            && !grep { Smart::Wire::Client::_first_keyword_is($sth->{Statement}, $_) }
                     qw(BEGIN START COMMIT END ROLLBACK ABORT)) {
            $client->query('BEGIN');
        }
        my $sql = @bind ? Smart::Wire::Client::render_params($sth->{Statement}, @bind)
                        : $sth->{Statement};
        # #816: a one-statement text streams: fetch reads each row from the
        # socket when the caller asks for it. A text of more statements
        # keeps the old way (the whole answer is read first).
        my $heads = Smart::Wire::Client::_statement_heads($sth->{Statement});
        if ($heads && @$heads == 1) {
            my $st = $client->query_stream($sql);
            $stream = $st if $st->columns;
            $st->columns ? { columns => $st->columns, stream => 1 } : undef;
        }
        else {
            # #984: every result set of the text, for more_results. The
            # first set with columns is current, as DBI and the Python
            # nextset() define (before #984 only the last set was given).
            my @sets = grep { $_->{columns} } @{ $client->_query($sql) };
            $more = \@sets;
            $sets[0];
        }
    };
    # #984: the notices of this execute (the array of the client grows
    # while a stream reads).
    $sth->{nz_notices} = $client->{notices} if $client;
    if (my $raw = $@) {
        (my $e = "$raw") =~ s/ at \S+ line \d+.*//s;
        $sth->{nz_sets} = undef;
        return DBD::SmartWire::db::_set_err($sth, $e, $raw);
    }
    $sth->{nz_sets} = $more ? [ @$more[1 .. $#$more] ] : undef;
    $sth->{nz_result} = $res;
    $sth->{nz_pos}    = 0;
    $sth->{nz_stream} = $stream;
    $sth->{nz_fetched} = 0;
    # #635: the count of this execute, kept here: the next query of the
    # connection changes last_update_count.
    $sth->{nz_total}  = $client->last_update_count;
    # Section 6: the command tag of this execute. A streamed result gives its
    # tag when the last row is read (see fetchrow_arrayref).
    $sth->{nz_status} = $client->status_message;
    if ($res) {
        # row-returning statement: publish column metadata to DBI
        _set_result($sth, $res, $client->typmod_header);
        # #816: the row count of a streamed result is not known before the
        # last fetch; DBI defines -1 as "not known". rows() counts the rows
        # fetched so far.
        return -1 if $stream;
        # #635: a text with INSERT, UPDATE or DELETE statements gives the
        # TOTAL of their counts (so does do()), as the Go driver. Only a text
        # with none of them gives the number of rows of the result.
        my $total = $sth->{nz_total};
        return $total > 0 ? $total : (scalar(@{ $res->{rows} }) || '0E0') if $total >= 0;
        return scalar(@{ $res->{rows} }) || '0E0';
    }
    my $n = $client->last_update_count;
    return $n <= 0 ? '0E0' : $n;
}

# DBI execute_array and execute_for_fetch (#716). The DBI default goes on
# with the next set after a failure. In autocommit the later sets then run and
# commit, and the caller sees no count and no failed set number. This version
# stops at the first failed set k. The rows of sets 1..k-1 stay in rows() and
# in ArrayTupleStatus, and the error names set k and says whether the sets
# before it are committed (autocommit) or open in the transaction.
sub execute_for_fetch {
    my ($sth, $fetch, $status) = @_;
    my $dbh = $sth->{Database};
    my (@counts, $failed_at, @err);
    my $sets = 0;
    my $total = 0;
    while (my $tuple = $fetch->()) {
        $sets++;
        # Raise the error once, below, with the full text, not inside execute.
        my $rv = do {
            local $sth->{RaiseError} = 0;
            local $sth->{PrintError} = 0;
            local $sth->{HandleError} = undef;
            $sth->execute(@$tuple);
        };
        if (!defined $rv) {
            $failed_at = $sets;
            @err = ($sth->err, $sth->errstr, $sth->state);
            last;
        }
        my $n = $rv eq '0E0' ? 0 : $rv;
        push @counts, $n;
        $total += $n if $n > 0;
    }
    if (ref $status eq 'ARRAY') {
        @$status = @counts;
        push @$status, [@err] if defined $failed_at;
    }
    $sth->{nz_total}  = $total;
    $sth->{nz_result} = undef;
    if (defined $failed_at) {
        my $client = $dbh->{sw_client};
        my $ran = $failed_at - 1;
        my $before = !$ran ? 'no earlier set ran'
            : sprintf('%s ran (%d row%s)', $ran == 1 ? 'set 1' : "sets 1-$ran", $total, $total == 1 ? '' : 's');
        my $tx = $dbh->{sw_autocommit_off}
              || ($client && $client->transaction_status ne 'idle');
        my $fate = !$ran ? ''
            : !$tx ? ' and are committed'
            : ' and are NOT committed: the transaction is '
              . (($client && $client->transaction_status eq 'failed') ? 'aborted, roll back' : 'still open');
        # Clear the error of the failed set, or DBI joins it to the new text.
        $sth->set_err(undef, undef);
        DBD::SmartWire::db::_set_err($sth,
            "batch failed at set $failed_at: $err[1]; $before$fate",
            undef,
            # The state of the failed set; S1000 is only DBI's default.
            (defined $err[2] && $err[2] ne 'S1000' && $err[2] ne '') ? $err[2] : undef);
        return wantarray ? (undef, $total) : undef;
    }
    return wantarray ? ($sets, $total) : $sets;
}

# #984: DBI more_results. A text of several statements gives one result set
# for each statement with columns. execute makes the first current; each
# call moves to the next one and returns 1, or returns '' when none follows
# (the handle is then no longer active). The unread rows of the current set
# are dropped. A one-statement text has one set: an open stream is finished
# by the finish rules (#816), and the call returns ''.
sub more_results {
    my $sth = shift;
    if ($sth->{nz_stream}) { $sth->finish; return '' }
    my $next = shift @{ $sth->{nz_sets} // [] };
    unless ($next) {
        $sth->{nz_result} = undef;
        $sth->STORE(Active => 0);
        return '';
    }
    my $client = $sth->{Database}{sw_client};
    _set_result($sth, $next, $client ? $client->typmod_header : undef);
    return 1;
}

sub fetchrow_arrayref {
    my $sth = shift;
    if (my $st = $sth->{nz_stream}) {
        my $row = eval { $st->next_row };
        if (my $raw = $@) {
            # The driver's error text; a lost link has closed the connection.
            (my $e = "$raw") =~ s/ at \S+ line \d+.*//s;
            $sth->{nz_stream} = undef;
            $sth->STORE(Active => 0);
            return DBD::SmartWire::db::_set_err($sth, $e, $raw);
        }
        unless ($row) {
            $sth->{nz_stream} = undef;
            # Batch B2: the tag of this stream; a later statement can have ended it.
            $sth->{nz_status} = $st->tag // $sth->{Database}{sw_client}->status_message;
            $sth->STORE(Active => 0);
            return undef;
        }
        $sth->{nz_fetched}++;
        return $sth->_set_fbav($row);
    }
    my $res = $sth->{nz_result} or return undef;
    return undef if $res->{stream};    # the stream has ended
    if ($sth->{nz_pos} >= @{ $res->{rows} }) {
        $sth->STORE(Active => 0);
        return undef;
    }
    return $sth->_set_fbav($res->{rows}[ $sth->{nz_pos}++ ]);
}
*fetch = \&fetchrow_arrayref;    # DBI requires the alias

sub rows {
    my $sth = shift;
    my $res = $sth->{nz_result};
    # #635: a text with INSERT, UPDATE or DELETE statements gives the total
    # of their counts, also when it ends with a SELECT (DBI do() returns this).
    return $sth->{nz_total} if defined $sth->{nz_total} && $sth->{nz_total} >= 0;
    return $sth->{nz_fetched} if $res && $res->{stream};    # #816: rows fetched so far
    return $res ? scalar @{ $res->{rows} }
                : $sth->{Database}{sw_client}->last_update_count;
}

# #816: an early finish (also from DESTROY, and so after a die in the fetch
# loop) ends an open stream without a close mid-answer and without a cancel:
# it reads and discards the rest of the rows (see
# Smart::Wire::Client::query_stream).
sub finish {
    my $sth = shift;
    my $st = delete $sth->{nz_stream};
    $sth->STORE(Active => 0);
    if ($st) {
        my $ok = eval { $st->finish; 1 };
        if (!$ok) {
            my $raw = $@;
            (my $e = "$raw") =~ s/ at \S+ line \d+.*//s;
            return DBD::SmartWire::db::_set_err($sth, $e, $raw);
        }
    }
    return 1;
}

sub FETCH {
    my ($sth, $attr) = @_;
    return $sth->{NAME} if $attr eq 'NAME';
    # #984: the column types and sizes of the current result set.
    return $sth->{nz_meta} ? $sth->{nz_meta}{$attr} : undef
        if $attr =~ /\A(?:TYPE|PRECISION|SCALE|NULLABLE)\z/;
    # #984: the NOTICE texts of the last execute of this handle.
    return [ @{ $sth->{nz_notices} // [] } ] if $attr eq 'sw_notices';
    # Section 6: the command tag of the last statement of the last execute of
    # this handle ('INSERT 0 5'), or undef.
    return $sth->{nz_status} if $attr eq 'sw_statusmessage';
    # Section 6: the 0-based index of the next row of the current result set,
    # or undef when the statement gave no result set.
    if ($attr eq 'sw_rownumber') {
        my $res = $sth->{nz_result} or return undef;
        return $res->{stream} ? ($sth->{nz_fetched} // 0) : ($sth->{nz_pos} // 0);
    }
    return $sth->SUPER::FETCH($attr);
}

sub STORE {
    my ($sth, $attr, $val) = @_;
    if ($attr eq 'NAME') { $sth->{NAME} = $val; return 1 }
    return $sth->SUPER::STORE($attr, $val);
}

sub DESTROY {
    # #816: an abandoned handle with an open stream ends it by the finish
    # rules (drain, never a close mid-answer). Otherwise DBI warns
    # "handle cleared whilst still active" at destroy time.
    my $sth = shift;
    $sth->finish if $sth->FETCH('Active') || $sth->{nz_stream};
}

1;

__END__

=head1 NAME

DBD::SmartWire - pure-Perl DBI driver for IBM Netezza (no ODBC)

=head1 SYNOPSIS

    use DBI;
    my $dbh = DBI->connect('dbi:SmartWire:host=nps;database=DEV',
                           'admin', 'secret', { RaiseError => 1 });

=head1 DESCRIPTION

Thin DBI adapter over L<Smart::Wire::Client>, Smart Associates' pure-Perl NPS
wire-protocol implementation. Verified live on NPS 7.2 and NPS 11.2.

=head1 DSN KEYS

=over 4

=item host, port, database (aliases db, dbname)

The appliance address and the database. The default port is 5480.

=item security_level

0 prefer clear (default), 1 only clear, 2 prefer TLS, 3 require TLS.

=item ssl_verify

none (default), ca (check the chain against ssl_root_cert) or full (also
check the host name). Use ca or full in production.

=item ssl_root_cert

The PEM file of the CA, or of the pinned appliance certificate.

=item local_data_dir

The directory that confines external-table file I/O. Unset, the
appliance can name any client file.

=item unload_overwrite

0 (default) or 1 (#656). With 0, an unload refuses a client file that
exists already, and the existing file keeps its content. With 1, an unload
replaces it. With 0, a failed unload removes the file that it created, so a
retry with the same name works (#862). The driver removes the file only
when the name still points at that file; else it gives a warning, and the
error text says that the file was not removed. A replaced file (with 1),
a FIFO and the log files are never removed.

=item unload_timestamp

0 (default) or 1 (#656). With 1, an unload to a file name that is taken
writes NAME.YYYYMMDD-HHMMSS (local time) instead, then .2, .3, and a warning
names the new file. When unload_overwrite is also 1, overwrite wins.

=item require_forward_secrecy

0 (default) or 1 (#134). NPS 7.2 negotiates TLS 1.2 with RSA key exchange,
so a recorded session can be decrypted later with the server's RSA key. With
0 the driver connects and warns once per connection. With 1 the driver
closes such a session before authentication and the connect fails. The key
also needs a TLS session. With it, security_level 0 asks for TLS as level 2
does, level 1 is refused before any network I/O, and a server that declines
TLS is refused before any authentication byte.

=item drain_timeout

Seconds with no data from the server after an early end of a streamed result
(#816). Default 60. The limit restarts at each message. When it passes, the
driver closes the connection, sends no cancel, and C<finish> fails: the server
may still run the statement, and it rolls back an open transaction.

=item kerberos, krb_host

C<kerberos=1> logs in with the Kerberos ticket of the caller (#984). It
needs the Perl module GSSAPI. C<krb_host> is the host part of the service
principal C<netezza/E<lt>hostE<gt>> when C<host> is an address. Pass undef
as the password.

=item tcp_keepalive, tcp_keepalive_idle, tcp_keepalive_interval, tcp_keepalive_count

TCP keepalive (#257). On by default: the first probe after 60 s idle, then a
probe every 15 s, and the connection counts as dead after 4 missed probes (about
2 minutes). Set C<tcp_keepalive=0> to turn it off. Each of the other three is
an integer from 1 up to 32767 (the count up to 127). Linux and macOS set all
three. Windows has no such Perl socket option: only SO_KEEPALIVE is set and the
Windows default applies; the driver warns.

=back

security_level, ssl_verify, ssl_root_cert, local_data_dir, unload_overwrite, unload_timestamp,
require_forward_secrecy and the tcp_keepalive options can also come
from the connect attributes with the C<sw_> prefix. A DSN value wins.
An unknown DSN key fails the connect with an error.

    my $dbh = DBI->connect(
        'dbi:SmartWire:host=nps;database=DEV;security_level=3',
        'admin', 'secret',
        { RaiseError => 1, sw_ssl_verify => 'full',
          sw_ssl_root_cert => '/etc/nz/ca.pem',
          sw_local_data_dir => '/srv/nzdata' });

=head1 TRANSACTIONS

AutoCommit is on by default. With C<< { AutoCommit => 0 } >> or after
C<begin_work>, the driver sends BEGIN before the first statement of each
unit of work, and C<commit> or C<rollback> ends it (#481). After an error in
the transaction, each later statement fails with SQLSTATE 25P02 until
C<rollback>, and C<commit> fails with SQLSTATE 40000. Statements that NPS
refuses inside a transaction block must run with AutoCommit on.

=head1 RESULT SETS, NOTICES AND COLUMN TYPES

A SQL text of several statements gives one result set for each statement
with columns. C<execute> makes the first one current, and
C<< $sth->more_results >> moves to the next one (#984). It returns false
when no set follows.

C<< $sth->{sw_notices} >> holds the NOTICE texts of the last execute of the
handle, and C<< $dbh->{sw_notices} >> those of the last statement of the
connection (at most 100, at most 1 MiB).

C<< $sth->{TYPE} >>, C<< $sth->{PRECISION} >>, C<< $sth->{SCALE} >> and
C<< $sth->{NULLABLE} >> describe the columns. An unknown size is undef;
NULLABLE is 2 (not known). C<< $dbh->type_info >> gives the NPS types.

=head1 AUTHOR

Smart Associates Limited, E<lt>smartwire-support@smart.associatesE<gt>

=cut
