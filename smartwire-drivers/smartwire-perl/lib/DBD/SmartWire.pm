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
# DSN keys: host (required), database (required), port (default 5480),
# security_level (0 prefer clear [default], 1 only clear, 2 prefer TLS,
# 3 require TLS).
#
# Parameters are bound by injection-safe client-side interpolation (see
# Smart::Wire::Client::query_params — NPS's simple-query channel has no
# server-side binds). Verified live on NPS 7.2 and NPS 11.2.

use strict;
use warnings;
use DBI ();
use Smart::Wire::Client ();

our $VERSION = '0.1.0';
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

sub connect {
    my ($drh, $dsn, $user, $auth, $attr) = @_;
    # DSN: "host=...;database=...;port=...;security_level=..."
    my %p = map { my ($k, $v) = split /=/, $_, 2; (lc($k // ''), $v) }
            split /;/, ($dsn // '');
    my $client = eval {
        Smart::Wire::Client->connect(
            host           => $p{host},
            port           => $p{port},
            database       => $p{database} // $p{db} // $p{dbname},
            user           => $user,
            password       => $auth,
            security_level => $p{security_level},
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
    # count '?' placeholders outside string literals for NUM_OF_PARAMS
    my ($in_str, $n) = (0, 0);
    for my $ch (split //, $statement) {
        $in_str = !$in_str if $ch eq "'";
        $n++ if $ch eq '?' && !$in_str;
    }
    $sth->STORE(NUM_OF_PARAMS => $n);
    return $outer;
}

sub commit   { 1 }    # auto-commit channel: no-op (warn suppressed by design)
sub rollback { 1 }

sub ping {
    my $dbh = shift;
    my $res = eval { $dbh->{sw_client}->query('SELECT 1') };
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
        # this channel is always auto-commit; accept true, refuse false honestly
        return 1 if $val;
        return $dbh->set_err($DBI::stderr,
            'DBD::SmartWire: AutoCommit=0 not supported (issue BEGIN/COMMIT SQL explicitly)');
    }
    return $dbh->SUPER::STORE($attr, $val);
}

sub FETCH {
    my ($dbh, $attr) = @_;
    return 1 if $attr eq 'AutoCommit';
    return $dbh->SUPER::FETCH($attr);
}

sub DESTROY { my $dbh = shift; $dbh->disconnect if $dbh->FETCH('Active') }

# ---- statement handle --------------------------------------------------------

package DBD::SmartWire::st;
our $imp_data_size = 0;

sub bind_param {
    my ($sth, $index, $value, $attr) = @_;
    $sth->{nz_params}[$index - 1] = $value;
    return 1;
}

sub execute {
    my ($sth, @params) = @_;
    my @bind = @params ? @params : @{ $sth->{nz_params} // [] };
    my $dbh    = $sth->{Database};
    my $client = $dbh->{sw_client};
    my $res    = eval {
        @bind ? $client->query_params($sth->{Statement}, @bind)
              : $client->query($sth->{Statement});
    };
    if ($@) {
        (my $e = $@) =~ s/ at .*//s;
        return $sth->set_err($DBI::stderr, $e);
    }
    $sth->{nz_result} = $res;
    $sth->{nz_pos}    = 0;
    if ($res) {
        # row-returning statement: publish column metadata to DBI
        $sth->STORE(NUM_OF_FIELDS => scalar @{ $res->{columns} })
            unless $sth->FETCH('NUM_OF_FIELDS');
        $sth->{NAME} = [ map { $_->{name} } @{ $res->{columns} } ];
        $sth->STORE(Active => 1);
        return scalar(@{ $res->{rows} }) || '0E0';
    }
    my $n = $client->last_update_count;
    return $n <= 0 ? '0E0' : $n;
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

=head1 AUTHOR

Smart Associates Limited, E<lt>info@smart-associates.bizE<gt>

=cut
