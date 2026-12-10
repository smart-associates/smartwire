package Smart::Wire::ErrorRules;

# #817: NPS sends no SQLSTATE in its error frame, only the text "ERROR:  ...".
# The rows below map the server text to a SQLSTATE: the first active row in
# rule_order whose 'match' is a case-insensitive substring of the text wins.
# The JSON between the RULES_JSON markers is a byte copy of the sync Python
# driver's smartwire-python/driver-src/smartwire/error-rules.json, so one
# row changes the mapping in both drivers. The test sqlstate_817_test.pl
# fails when the two differ. Change the Python file, then copy it here.

use strict;
use warnings;
use JSON::PP ();

our $VERSION = '0.2.11';

my $RULES;

# The active rules in rule_order, each { match => lc text, sqlstate => code }.
sub rules {
    return $RULES if $RULES;
    my $doc = JSON::PP->new->decode(rules_json());
    $RULES = [ map { { match => lc $_->{match}, sqlstate => $_->{sqlstate},
                       rule_order => $_->{rule_order} } }
               sort { $a->{rule_order} <=> $b->{rule_order} }
               grep { $_->{is_active} } @{ $doc->{rules} } ];
    return $RULES;
}

# The SQLSTATE of a server error text, or undef when no rule matches.
sub sqlstate_for {
    my ($text) = @_;
    return undef unless defined $text;
    my $t = lc $text;
    for my $r (@{ rules() }) { return $r->{sqlstate} if index($t, $r->{match}) >= 0 }
    return undef;
}

sub rules_json {
    return <<'RULES_JSON';
{
  "about": "Issue #337. NPS sends no SQLSTATE in its error frame (live, NPS 7.2 and 11.2, 2026-12-09): the frame is only the text 'ERROR:  ...'. These rows map the server text to a SQLSTATE and a PEP 249 class. First active match in rule_order wins; the exception records the rule. 'match' is a case-insensitive substring of the server text. A text that matches no row raises ProgrammingError with sqlstate None.",
  "rules": [
    {"rule_order": 10, "is_active": true, "match": "field cannot contain null values", "sqlstate": "23502", "class": "IntegrityError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 20, "is_active": true, "match": "cannot insert a duplicate key", "sqlstate": "23505", "class": "IntegrityError", "source": "PostgreSQL text; not live-proven on NPS (NPS does not enforce unique keys)"},
    {"rule_order": 30, "is_active": true, "match": "divide by 0", "sqlstate": "22012", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 40, "is_active": true, "match": "too large for column", "sqlstate": "22001", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 50, "is_active": true, "match": "out of range", "sqlstate": "22003", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 60, "is_active": true, "match": "pg_atoi: error in", "sqlstate": "22P02", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 70, "is_active": true, "match": "external representation", "sqlstate": "22007", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 55, "is_active": true, "match": "numeric overflow", "sqlstate": "22003", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 65, "is_active": true, "match": "input format", "sqlstate": "22P02", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 75, "is_active": true, "match": "invalid date.", "sqlstate": "22007", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 76, "is_active": true, "match": "can't take sqrt of a negative number", "sqlstate": "2201F", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 77, "is_active": true, "match": "can't take log of zero", "sqlstate": "2201E", "class": "DataError", "source": "live probe NPS 7.2 and 11.2, #409"},
    {"rule_order": 56, "is_active": true, "match": "bit arithmetic", "sqlstate": "22003", "class": "DataError", "note": "'overflow in 8/16/32/64 bit arithmetic' of BYTEINT, SMALLINT, INTEGER and BIGINT", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 57, "is_active": true, "match": "precision range error", "sqlstate": "22003", "class": "DataError", "note": "'40: Precision range error' of a NUMERIC cast", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 78, "is_active": true, "match": "can't take log of a negative number", "sqlstate": "2201E", "class": "DataError", "note": "ln() and log() of a negative number", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 79, "is_active": true, "match": "result is a nan", "sqlstate": "22000", "class": "DataError", "note": "'0 : Float8 result is a NaN', INSERT of 'nan' into FLOAT8; no closer SQLSTATE exists", "source": "live probe NPS 7.2 and 11.2, #491"},
    {"rule_order": 80, "is_active": true, "match": "password authentication failed", "sqlstate": "28P01", "class": "OperationalError", "source": "live run of issue #337 on NPS 7.2 and 11.2"},
    {"rule_order": 90, "is_active": true, "match": "relation does not exist", "sqlstate": "42P01", "class": "ProgrammingError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 100, "is_active": true, "match": "already exists", "sqlstate": "42P07", "class": "ProgrammingError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 110, "is_active": true, "match": "expecting a keyword", "sqlstate": "42601", "class": "ProgrammingError", "source": "live probe NPS 7.2 and 11.2, 2026-12-09"},
    {"rule_order": 120, "is_active": true, "match": "query was cancelled", "sqlstate": "57014", "class": "OperationalError", "source": "issue #448, live cancel on NPS 11.2, 2026-12-08; 57014 is query_canceled, as in the Rust and Go drivers"}
  ]
}
RULES_JSON
}

1;
