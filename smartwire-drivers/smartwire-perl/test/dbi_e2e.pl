#!/usr/bin/perl
# DBI-level E2E: connect via DBI, prepare/execute with ? params, fetch, do().
use strict; use warnings; use utf8;
use lib 'lib';
use DBI;
binmode STDOUT, ':utf8';

my $fail = 0;
# Hosts and the login come from the environment so no lab name is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" SMARTWIRE_TEST_DB=.. SMARTWIRE_TEST_USER=.. \
#   SMARTWIRE_TEST_PASSWORD=.. perl dbi_e2e.pl
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
my ($db, $user, $pass) = @ENV{qw(SMARTWIRE_TEST_DB SMARTWIRE_TEST_USER SMARTWIRE_TEST_PASSWORD)};
unless (@hosts && defined $db && defined $user && defined $pass) {
    print "set SMARTWIRE_TEST_HOSTS, SMARTWIRE_TEST_DB, SMARTWIRE_TEST_USER and SMARTWIRE_TEST_PASSWORD\n";
    exit 2;
}
for my $host (@hosts) {
    eval {
        my $dbh = DBI->connect("dbi:SmartWire:host=$host;database=$db",
                               $user, $pass, { RaiseError => 1, PrintError => 0 });
        eval { $dbh->do('DROP TABLE icx_perl_dbi_e2e') };
        $dbh->do('CREATE TABLE icx_perl_dbi_e2e (id int, name nvarchar(30))');
        my $n = $dbh->do(q{INSERT INTO icx_perl_dbi_e2e VALUES (1, 'café €')});
        die "do() count $n != 1\n" unless $n == 1;

        my $sth = $dbh->prepare('SELECT id, name FROM icx_perl_dbi_e2e WHERE name = ?');
        $sth->execute("café €");
        # The caller takes the one row and does not fetch past it. The next
        # statement must run (batch B2: it was "busy: a streamed result is open").
        my @row = $sth->fetchrow_array;
        die "fetch: @{[$row[0]//'u']} @{[$row[1]//'u']}\n"
            unless $row[0] eq '1' && $row[1] eq 'café €';
        die "NAME wrong: @{$sth->{NAME}}\n"
            unless "@{$sth->{NAME}}" eq 'ID NAME';

        # injection attempt stays inert data
        my $s2 = $dbh->prepare('SELECT ?::varchar(40)');
        $s2->execute("o'brien; DROP TABLE x--");
        my ($v) = $s2->fetchrow_array;
        die "injection: $v\n" unless $v eq "o'brien; DROP TABLE x--";

        # selectall convenience path
        my $all = $dbh->selectall_arrayref('SELECT count(*) FROM icx_perl_dbi_e2e');
        die "selectall\n" unless $all->[0][0] eq '1';

        $dbh->do('DROP TABLE icx_perl_dbi_e2e');
        $dbh->disconnect;
        print "[$host] [OK] DBI\n"; 1;
    } or do { (my $e = $@) =~ s/ at .*//s; print "[$host] [FAIL] $e\n"; $fail = 1; };
}
exit $fail;
