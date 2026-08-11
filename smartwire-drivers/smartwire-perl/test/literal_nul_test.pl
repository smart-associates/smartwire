#!/usr/bin/env perl
# Regression test for issue #4: a parameter value containing an embedded NUL
# byte must be REJECTED, not silently rendered into the SQL text. The
# simple-query wire frame is a single NUL-terminated string, so an embedded
# NUL in a value would truncate the rendered query on the wire -- dropping
# the closing quote and anything after it, including a trailing security
# predicate an application relies on for authorization.
#
# query_params builds $out (via _literal, which now croaks on NUL) before
# ever touching $self->query, so a bare blessed hashref with no real socket
# is enough to exercise the rejection path.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Smart::Wire::Client;

my $failures = 0;
my $self = bless {}, 'Smart::Wire::Client';

eval { $self->query_params("SELECT * FROM t WHERE x = ?", "evil\0 OR 1=1") };
if (!$@) {
    warn "FAILED: embedded NUL must be rejected\n";
    $failures++;
}
elsif ($@ !~ /NUL byte/) {
    warn "FAILED: error message should mention NUL byte, got: $@\n";
    $failures++;
}
else {
    print "ok literal_rejects_embedded_nul: $@";
}

# Sanity: ordinary values still escape correctly and reach $self->query
# (which will die for an unrelated reason -- no real socket -- proving we
# got PAST _literal for a NUL-free value).
eval { $self->query_params("SELECT * FROM t WHERE x = ?", "o'brien") };
if ($@ =~ /NUL byte/) {
    warn "FAILED: ordinary value must not be rejected: $@\n";
    $failures++;
}
else {
    print "ok ordinary_value_not_rejected (reached query(), past _literal)\n";
}

if ($failures) {
    warn "$failures failure(s)\n";
    exit 1;
}
print "[OK] literal_nul_test\n";
