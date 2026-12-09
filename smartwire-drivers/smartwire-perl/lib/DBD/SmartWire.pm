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

our $VERSION = '0.2.8';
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
    security_level ssl_verify ssl_root_cert local_data_dir
    require_forward_secrecy tcp_keepalive tcp_keepalive_idle
    tcp_keepalive_interval tcp_keepalive_count);
# Security options that the connect attribute hash can also give, with the
# driver prefix: { sw_ssl_verify => 'full', ... }. A DSN value wins.
our @ATTR_KEYS = qw(security_level ssl_verify ssl_root_cert local_data_dir
    require_forward_secrecy tcp_keepalive tcp_keepalive_idle
    tcp_keepalive_interval tcp_keepalive_count);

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
            require_forward_secrecy => $p{require_forward_secrecy},
            tcp_keepalive          => $p{tcp_keepalive},
            tcp_keepalive_idle     => $p{tcp_keepalive_idle},
            tcp_keepalive_interval => $p{tcp_keepalive_interval},
            tcp_keepalive_count    => $p{tcp_keepalive_count},
        );
    };
    if (!$client) {
        (my $e = $@) =~ s/ at .*//s;
        return $drh->set_err($DBI::stderr, "connect failed: $e");
    }
    my ($outer, $dbh) = DBI::_new_dbh($drh, { Name => $dsn });
    $dbh->STORE(Active => 1);
    $dbh->{sw_client} = $client;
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
sub _set_err {
    my ($h, $e) = @_;
    my ($state) = $e =~ /\(SQLSTATE ([0-9A-Z]{5})\)/;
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
    (my $e = $@) =~ s/ at \S+ line \d+.*//s;
    return _set_err($dbh, $e);
}
sub commit   { _end_tx($_[0], 'COMMIT') }
sub rollback { _end_tx($_[0], 'ROLLBACK') }

sub ping {
    my $dbh = shift;
    my $client = $dbh->{sw_client} or return 0;
    # #237: in a failed transaction the driver refuses every statement but
    # ROLLBACK, so SELECT 1 cannot go. The server answered the last statement,
    # so the session is alive: report that and send nothing.
    return $client->{s} ? 1 : 0 if $client->transaction_status eq 'failed';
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
    return $dbh->SUPER::FETCH($attr);
}

sub DESTROY { my $dbh = shift; $dbh->disconnect if $dbh->FETCH('Active') }

# ---- statement handle --------------------------------------------------------

package DBD::SmartWire::st;
our $imp_data_size = 0;

# DBI SQL types that bind a number: TINYINT, BIGINT, NUMERIC, DECIMAL,
# INTEGER, SMALLINT, FLOAT, REAL, DOUBLE.
our %NUMERIC_SQL_TYPES = map { $_ => 1 } (-6, -5, 2, 3, 4, 5, 6, 7, 8);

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
sub cancel {
    my $sth = shift;
    my $client = $sth->{Database}{sw_client} or return 0;
    return $client->cancel;
}

sub execute {
    my ($sth, @params) = @_;
    my @bind = @params ? @params : @{ $sth->{nz_params} // [] };
    my $dbh    = $sth->{Database};
    my $client = $dbh->{sw_client};
    my $res    = eval {
        # #481: AutoCommit off and no open transaction: open one first, unless
        # the statement itself starts or ends a transaction.
        if ($dbh->{sw_autocommit_off} && $client->transaction_status eq 'idle'
            && !grep { Smart::Wire::Client::_first_keyword_is($sth->{Statement}, $_) }
                     qw(BEGIN START COMMIT END ROLLBACK ABORT)) {
            $client->query('BEGIN');
        }
        @bind ? $client->query_params($sth->{Statement}, @bind)
              : $client->query($sth->{Statement});
    };
    if ($@) {
        (my $e = $@) =~ s/ at \S+ line \d+.*//s;
        return DBD::SmartWire::db::_set_err($sth, $e);
    }
    $sth->{nz_result} = $res;
    $sth->{nz_pos}    = 0;
    # #635: the count of this execute, kept here: the next query of the
    # connection changes last_update_count.
    $sth->{nz_total}  = $client->last_update_count;
    if ($res) {
        # row-returning statement: publish column metadata to DBI
        $sth->STORE(NUM_OF_FIELDS => scalar @{ $res->{columns} })
            unless $sth->FETCH('NUM_OF_FIELDS');
        $sth->{NAME} = [ map { $_->{name} } @{ $res->{columns} } ];
        $sth->STORE(Active => 1);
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
    my $client0 = $dbh->{sw_client};
    # "Committed" needs a session in autocommit BEFORE the batch (an AutoCommit
    # off session opens a transaction at the first set).
    my $ac_before = !$dbh->{sw_autocommit_off}
        && $client0 && $client0->transaction_status eq 'idle';
    while (my $tuple = $fetch->()) {
        $sets++;
        # Raise the error once, below, with the full text, not inside execute.
        # Clear the flag, so that a stale "server error" of an earlier
        # statement cannot make a driver guard look like a server error.
        $client0->{server_error} = 0 if $client0;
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
        # Say "committed" only when the session was in autocommit before the
        # batch, no transaction is open now, the connection is still open and
        # the server answered the failed set with a normal statement error.
        # A rolled-back or ignored COMMIT (40000), a lost link, a driver guard
        # or an unknown state must never read as committed: say it is unknown.
        my $status = $client ? $client->transaction_status : 'idle';
        my $normal = $client && $client->{s} && $client->{server_error}
            && $err[1] !~ /SQLSTATE (?:40000|08007)|rolled back|commit outcome unknown/i;
        my $fate;
        if (!$ran) { $fate = '' }
        elsif (!$normal) {
            $fate = ' and their commit state is unknown';
        }
        elsif ($ac_before && $status eq 'idle') { $fate = ' and are committed' }
        elsif (!$ac_before) {
            $fate = ' and are NOT committed: the transaction is '
                  . ($status eq 'failed' ? 'aborted, roll back' : 'still open');
        }
        else { $fate = ' and their commit state is unknown' }
        # Clear the error of the failed set, or DBI joins it to the new text.
        $sth->set_err(undef, undef);
        DBD::SmartWire::db::_set_err($sth,
            "batch failed at set $failed_at: $err[1]; $before$fate");
        return wantarray ? (undef, $total) : undef;
    }
    return wantarray ? ($sets, $total) : $sets;
}

sub fetchrow_arrayref {
    my $sth = shift;
    my $res = $sth->{nz_result} or return undef;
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
    return $res ? scalar @{ $res->{rows} }
                : $sth->{Database}{sw_client}->last_update_count;
}

sub finish {
    my $sth = shift;
    $sth->STORE(Active => 0);
    return 1;
}

sub FETCH {
    my ($sth, $attr) = @_;
    return $sth->{NAME} if $attr eq 'NAME';
    return $sth->SUPER::FETCH($attr);
}

sub STORE {
    my ($sth, $attr, $val) = @_;
    if ($attr eq 'NAME') { $sth->{NAME} = $val; return 1 }
    return $sth->SUPER::STORE($attr, $val);
}

sub DESTROY {
    # Results are fully prefetched (no server cursor to release), so an
    # abandoned handle just needs deactivating — otherwise DBI warns
    # "handle cleared whilst still active" at destroy time.
    my $sth = shift;
    $sth->finish if $sth->FETCH('Active');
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

=item require_forward_secrecy

0 (default) or 1 (#134). NPS 7.2 negotiates TLS 1.2 with RSA key exchange,
so a recorded session can be decrypted later with the server's RSA key. With
0 the driver connects and warns once per connection. With 1 the driver
closes such a session before authentication and the connect fails. The key
also needs a TLS session. With it, security_level 0 asks for TLS as level 2
does, level 1 is refused before any network I/O, and a server that declines
TLS is refused before any authentication byte.

=item tcp_keepalive, tcp_keepalive_idle, tcp_keepalive_interval, tcp_keepalive_count

TCP keepalive (#257). On by default: the first probe after 60 s idle, then a
probe every 15 s, and the connection counts as dead after 4 missed probes (about
2 minutes). Set C<tcp_keepalive=0> to turn it off. Each of the other three is
an integer from 1 up to 32767 (the count up to 127). Linux and macOS set all
three. Windows has no such Perl socket option: only SO_KEEPALIVE is set and the
Windows default applies; the driver warns.

=back

security_level, ssl_verify, ssl_root_cert, local_data_dir,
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

=head1 AUTHOR

Smart Associates Limited, E<lt>info@smart-associates.bizE<gt>

=cut
