#!/usr/bin/perl
# DBI-level E2E: connect via DBI, prepare/execute with ? params, fetch, do().
use strict; use warnings; use utf8;
use lib 'lib';
use DBI;
binmode STDOUT, ':utf8';

my $fail = 0;
# Hosts come from the environment so no lab address is committed.
#   SMARTWIRE_TEST_HOSTS="hostA,hostB" perl dbi_e2e.pl
my @hosts = split /,/, ($ENV{SMARTWIRE_TEST_HOSTS} // '');
unless (@hosts) {
    print "set SMARTWIRE_TEST_HOSTS to a comma-separated list of appliances\n";
    exit 2;
}
for my $host (@hosts) {
    eval {
        my $dbh = DBI->connect("dbi:SmartWire:host=$host;database=DEVELOPMENT",
                               'admin', 'password', { RaiseError => 1, PrintError => 0 });
        eval { $dbh->do('DROP TABLE perl_dbi_t') };
        $dbh->do('CREATE TABLE perl_dbi_t (id int, name nvarchar(30))');
        my $n = $dbh->do(q{INSERT INTO perl_dbi_t VALUES (1, 'café €')});
        die "do() count $n != 1\n" unless $n == 1;

        my $sth = $dbh->prepare('SELECT id, name FROM perl_dbi_t WHERE name = ?');
        $sth->execute("café €");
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
        my $all = $dbh->selectall_arrayref('SELECT count(*) FROM perl_dbi_t');
        die "selectall\n" unless $all->[0][0] eq '1';

        $dbh->do('DROP TABLE perl_dbi_t');
        $dbh->disconnect;
        print "[$host] [OK] DBI\n"; 1;
    } or do { (my $e = $@) =~ s/ at .*//s; print "[$host] [FAIL] $e\n"; $fail = 1; };
}
exit $fail;
