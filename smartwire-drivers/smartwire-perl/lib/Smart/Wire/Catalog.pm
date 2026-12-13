package Smart::Wire::Catalog;

# Catalog API and DDL reconstruction for NPS (#1020; the Perl port of the
# Python reference of #944).
#
# Every catalog query and every DDL rule is DATA: the file
# catalog-queries.json next to this module, a byte-equal copy of
# smartwire-drivers/catalog-queries.json (#943). This module holds no catalog
# SQL and no DDL text. A change of a query or of a DDL clause is a change of
# the file, not of this code.
#
#   use Smart::Wire::Catalog;
#   my $c = Smart::Wire::Client->connect(...);      # or a DBI $dbh of DBD::SmartWire
#   my $tables = Smart::Wire::Catalog::tables($c, schema_pattern => 'ADMIN');
#   my $cols   = Smart::Wire::Catalog::columns($c, 'ORDERS', schema => 'ADMIN');
#   my $keys   = Smart::Wire::Catalog::keys($c, 'ORDERS', schema => 'ADMIN');
#   print Smart::Wire::Catalog::ddl($c, 'table', 'ORDERS', schema => 'ADMIN');
#
# Rules (the parameter contract of the file):
# - A name is read the way an SQL statement reads it (the rule of the section
#   identifier_folds of the file). A plain name folds to the identifier_case
#   of the server: columns($c, 'orders', schema => 'admin') finds ORDERS in
#   ADMIN. A name in double quotes keeps its exact case ('"MixedCase"'; a
#   doubled quote inside is one quote). A LIKE pattern follows the same rule.
#   The generic query() does not fold: it takes a name as NPS stores it.
# - A pattern is a LIKE pattern. escape_like() makes a pattern that matches
#   a name exactly. undef means "every name".
# - A value goes to the server through the literal API of the driver
#   (Smart::Wire::Client::query_params). An identifier (a database name in
#   FROM "DB".._v_table) is checked and quoted here.
# - A failed read raises. It never returns an empty list. An exact lookup
#   that finds no row raises an error with ->not_found where the file says
#   empty_means "not_found"; an empty list is a valid answer only where the
#   file says "empty".
# - Each row is a hash. Its keys are the lower-case names of the 'columns'
#   of the query row. A SQL NULL is undef.
#
# The gate reader packaging/catalog_queries.py gives the same SQL and the
# same DDL text for the same rows (test/catalog_1020_test.pl).

use strict;
use warnings;
use sort 'stable';
use B ();
use Carp ();
use File::Basename ();
use File::Spec ();
use JSON::PP ();
use Scalar::Util ();
use Smart::Wire::Client ();    # the SQL scanner that checks catalog text (#944)

our $VERSION = '0.2.11';
our $FILE_NAME = 'catalog-queries.json';
our $SUPPORTED_FILE_VERSION = 1;    # the 'version' of the file layout that this reader knows

# A true value makes the named functions take every name and pattern as NPS
# stores it, with no fold. The DBI standard methods (table_info, column_info,
# primary_key_info, foreign_key_info) set it: DBI passes names as stored.
our $AS_STORED = 0;

my %PARAM_KINDS = map { $_ => 1 } qw(value like int identifier);
my %FALSE_TEXTS = map { $_ => 1 } ('', 'f', 'false', '0', 'no');
my @KEY_QUERIES = qw(primary_key unique_keys foreign_keys referencing_keys);

# ---- errors --------------------------------------------------------------------

# The error of this module. As a string it is the message. ->not_found is
# true when an exact lookup found no such object; then ->sqlstate is 42704.
package Smart::Wire::Catalog::Error;
use overload '""' => sub { $_[0]{message} }, 'bool' => sub { 1 }, fallback => 1;
sub new {
    my ($class, $message, %o) = @_;
    return bless { message => $message, not_found => $o{not_found} ? 1 : 0 }, $class;
}
sub message   { $_[0]{message} }
sub not_found { $_[0]{not_found} }
sub sqlstate  { $_[0]{not_found} ? '42704' : undef }

package Smart::Wire::Catalog;

sub _fail      { die Smart::Wire::Catalog::Error->new($_[0]) }
sub _not_found { die Smart::Wire::Catalog::Error->new($_[0], not_found => 1) }

# ---- the file ------------------------------------------------------------------

sub _file_path {
    return File::Spec->catfile(File::Basename::dirname(File::Spec->rel2abs(__FILE__)), $FILE_NAME);
}

sub _is_int  { defined $_[0] && !ref $_[0] && $_[0] =~ /\A-?[0-9]+\z/ }
sub _is_text { defined $_[0] && !ref $_[0] }
sub _is_bool { JSON::PP::is_bool($_[0]) }
# A real string, not a number: the kinds of an export filter are names.
sub _is_string { _is_text($_[0]) && !(B::svref_2object(\$_[0])->FLAGS & (B::SVp_IOK | B::SVp_NOK) && !(B::svref_2object(\$_[0])->FLAGS & B::SVp_POK)) }

# The structure that this reader relies on. The full validation is the
# packaging gate; this check makes a damaged or newer file an error at load
# time and not a failure in the middle of a call.
sub _check_document {
    my ($doc, $path) = @_;
    _fail("$path: the file must hold a JSON object") unless ref $doc eq 'HASH';
    _fail("$path: file version " . (defined $doc->{version} ? "'$doc->{version}'" : 'null')
        . " is not supported (this driver reads version $SUPPORTED_FILE_VERSION)")
        unless _is_int($doc->{version}) && $doc->{version} == $SUPPORTED_FILE_VERSION;
    my ($queries, $ddl) = @$doc{qw(queries ddl)};
    _fail("$path: 'queries' must be a non-empty list") unless ref $queries eq 'ARRAY' && @$queries;
    for my $i (0 .. $#$queries) {
        my $row = $queries->[$i];
        my $where = "$path: queries[$i]";
        _fail("$where has no key") unless ref $row eq 'HASH' && _is_text($row->{key});
        $where .= " $row->{key}";
        _fail("$where needs rule_order, is_active, sql and empty_means")
            unless _is_int($row->{rule_order}) && _is_bool($row->{is_active}) && _is_text($row->{sql})
                && defined $row->{empty_means} && $row->{empty_means} =~ /\A(?:not_found|empty)\z/;
        my $cols = $row->{columns};
        _fail("$where: 'columns' must be a list of names")
            unless ref $cols eq 'ARRAY' && @$cols && !grep { !_is_text($_) || $_ eq '' } @$cols;
        # The view name goes into the SQL text as it is.
        _fail("$where: 'view' must be a _v_ view name")
            if defined $row->{view} && !(_is_text($row->{view}) && $row->{view} =~ /\A_v_[a-z0-9_]+\z/);
        _fail("$where: 'params' must be a list") unless ref $row->{params} eq 'ARRAY';
        for my $p (@{ $row->{params} }) {
            _fail("$where: each param needs a name and a kind in value, like, int, identifier")
                unless ref $p eq 'HASH' && _is_text($p->{name}) && defined $p->{kind} && $PARAM_KINDS{ $p->{kind} };
        }
    }
    _fail("$path: 'ddl' needs objects and statement_terminator")
        unless ref $ddl eq 'HASH' && ref $ddl->{objects} eq 'ARRAY'
            && _is_text($ddl->{statement_terminator}) && length $ddl->{statement_terminator};
    for my $i (0 .. $#{ $ddl->{objects} }) {
        my $obj = $ddl->{objects}[$i];
        my $where = "$path: ddl.objects[$i]";
        _fail("$where is not a complete DDL object row")
            unless ref $obj eq 'HASH' && _is_text($obj->{object}) && _is_int($obj->{rule_order})
                && _is_bool($obj->{is_active}) && ref $obj->{sources} eq 'HASH'
                && defined $obj->{object_source} && exists $obj->{sources}{ $obj->{object_source} }
                && ref $obj->{clause_order} eq 'ARRAY' && ref $obj->{clauses} eq 'HASH'
                && ref $obj->{params} eq 'ARRAY';
        for my $cname (@{ $obj->{clause_order} }) {
            my $clause = $obj->{clauses}{$cname};
            _fail("$where $obj->{object}: clause '$cname' needs a template")
                unless ref $clause eq 'HASH' && _is_text($clause->{template});
        }
    }
    return $doc;
}

my %DOC_CACHE;

# The parsed catalog file. The shipped file loads once per process. A file
# that cannot be read or parsed raises.
sub document {
    my ($path) = @_;
    my $shipped = !defined $path;
    $path = _file_path() if $shipped;
    return $DOC_CACHE{$path} if $shipped && $DOC_CACHE{$path};
    my $doc = eval {
        open my $fh, '<:raw', $path or die "$!\n";
        local $/;
        my $bytes = <$fh>;
        close $fh;
        JSON::PP->new->utf8->decode($bytes);
    };
    if (!defined $doc) {
        (my $why = "$@") =~ s/\s+\z//;
        _fail("cannot read $path: $why");
    }
    _check_document($doc, $path);
    $DOC_CACHE{$path} = $doc if $shipped;
    return $doc;
}

# ---- versions --------------------------------------------------------------------

# 'Release 7.2.1.11-P2 [Build 7]' or '11.2.1.10' -> [11, 2, 1, 10].
sub parse_version {
    my ($text) = @_;
    $text = '' unless defined $text;
    my $tail = $text =~ /Release(.*)\z/s ? $1 : $text;
    _fail("no NPS version in '$text'") unless $tail =~ /([0-9]+(?:\.[0-9]+)*)/;
    return [ map { $_ + 0 } split /\./, $1 ];
}

sub _cmp_prefix {    # compare the version with a bound, on as many numbers as the bound has
    my ($version, $bound) = @_;
    for my $i (0 .. $#$bound) {
        return -1 if $i > $#$version;    # (7) is below (7, 2)
        my $c = $version->[$i] <=> $bound->[$i];
        return $c if $c;
    }
    return 0;
}

sub _in_range {
    my ($row, $version) = @_;
    return 0 if defined $row->{min_nps} && _cmp_prefix($version, parse_version($row->{min_nps})) < 0;
    return 0 if defined $row->{max_nps} && _cmp_prefix($version, parse_version($row->{max_nps})) > 0;
    return 1;
}

# The first active row in rule_order whose version range holds the version.
sub _pick {
    my ($rows, $version, $what) = @_;
    $version = parse_version($version) unless ref $version;
    for my $row (sort { $a->{rule_order} <=> $b->{rule_order} } @$rows) {
        return $row if $row->{is_active} && _in_range($row, $version);
    }
    _fail("no active row for $what on NPS " . join('.', @$version));
}

sub _query_row {
    my ($doc, $key, $version) = @_;
    _fail('a query key must be text') unless _is_text($key);
    return _pick([ grep { $_->{key} eq $key } @{ $doc->{queries} } ], $version, "query '$key'");
}

sub _ddl_object {
    my ($doc, $kind, $version) = @_;
    return _pick([ grep { $_->{object} eq $kind } @{ $doc->{ddl}{objects} } ], $version, "DDL object '$kind'");
}

# The DDL kinds of the file that have an active row, in file order.
sub ddl_kinds {
    my (%seen, @kinds);
    for my $obj (@{ document()->{ddl}{objects} }) {
        push @kinds, $obj->{object} if $obj->{is_active} && !$seen{ $obj->{object} }++;
    }
    return @kinds;
}

# ---- SQL building ------------------------------------------------------------------

# The name as a quoted SQL identifier: "..." with each " doubled. A name
# must be text, not empty and with no NUL character. NPS refuses a double
# quote inside a name; the quote is doubled all the same, so that no name
# can end the quoted text.
sub quote_identifier {
    my ($name) = @_;
    _fail('an identifier must be text') unless _is_text($name);
    # An empty database name must not mean "the current database".
    _fail('an identifier must not be empty') if $name eq '';
    _fail('an identifier must not hold a NUL character') if index($name, "\0") >= 0;
    (my $q = $name) =~ s/"/""/g;
    return qq{"$q"};
}

sub _quote_literal {
    my ($text) = @_;
    $text = '' unless defined $text;
    _fail('a catalog text holds a NUL character') if index($text, "\0") >= 0;
    (my $q = "$text") =~ s/'/''/g;
    return "'$q'";
}

# A LIKE pattern that matches $name and nothing else: a backslash before
# each '_', '%' and backslash (the 'like_escape' of the file).
sub escape_like {
    my ($name) = @_;
    _fail('a name must be text') unless _is_text($name);
    my $esc = document()->{parameter_contract}{like_escape};
    return join '', map { ($_ eq '_' || $_ eq '%' || $_ eq $esc) ? $esc . $_ : $_ } split //, $name;
}

# [start, end, name] of each :name outside literals, quoted names and :: casts.
sub _named_params {
    my ($sql) = @_;
    my @found;
    my ($i, $n) = (0, length $sql);
    while ($i < $n) {
        my $ch = substr($sql, $i, 1);
        if ($ch eq "'" || $ch eq '"') {
            my $j = $i + 1;
            while ($j < $n) {
                if (substr($sql, $j, 1) eq $ch) {
                    if ($j + 1 < $n && substr($sql, $j + 1, 1) eq $ch) { $j += 2; next }    # '' or ""
                    last;
                }
                $j++;
            }
            $i = $j + 1;
            next;
        }
        if ($ch eq ':') {
            if ($i + 1 < $n && substr($sql, $i + 1, 1) eq ':') { $i += 2; next }    # a cast
            if (substr($sql, $i + 1) =~ /\A([A-Za-z_][A-Za-z0-9_]*)/) {
                push @found, [$i, $i + 1 + length $1, $1];
                $i += 1 + length $1;
                next;
            }
        }
        $i++;
    }
    return @found;
}

# One parameter value by its kind. A wrong value is an error here, before
# anything goes to the server.
sub _check_value {
    my ($key, $p, $value) = @_;
    my ($name, $kind) = @$p{qw(name kind)};
    if ($kind eq 'int') {
        _fail("query '$key': the parameter '$name' must be an integer") unless _is_int($value);
        return $value + 0;
    }
    _fail("query '$key': the parameter '$name' must be text") unless _is_text($value);
    _fail("query '$key': the parameter '$name' holds a NUL character") if index($value, "\0") >= 0;
    return "$value";
}

sub _json_default {    # a default of the file as a Perl value
    my ($v) = @_;
    return undef unless defined $v;
    return _is_bool($v) ? ($v ? 1 : 0) : $v;
}

# ($sql, \@values, \@kinds) of one query row: {FROM} and {IDENT:x} are
# filled with quoted identifiers, and each :name becomes '?', with the
# values (and their kinds) in the order of the placeholders.
# A parameter that is absent or undef takes its default. A required
# parameter with no value is an error, never a NULL bind: "schema LIKE NULL"
# gives no row, which would read as "no tables".
sub build {
    my ($row, $params) = @_;
    my $key = $row->{key};
    my %params = %{ $params // {} };
    my %defs = map { $_->{name} => $_ } @{ $row->{params} };
    my @unknown = sort grep { !$defs{$_} } CORE::keys %params;
    _fail("query '$key' has no parameter " . join(', ', @unknown)) if @unknown;
    my %values;
    for my $p (@{ $row->{params} }) {
        my $v = $params{ $p->{name} };
        $v = _json_default($p->{default}) unless defined $v;
        $v = _check_value($key, $p, $v) if defined $v;
        $values{ $p->{name} } = $v;
    }
    my $fill = sub {
        my ($view, $ident) = @_;
        if (!defined $ident) {    # {FROM} or {FROM:_v_x}
            $view //= $row->{view};
            _fail("query '$key' uses {FROM} but has no view") unless defined $view && length $view;
            return defined $values{database} ? quote_identifier($values{database}) . '..' . $view : $view;
        }
        # Only an 'identifier' parameter may go into the SQL text.
        _fail("query '$key': {IDENT:$ident} is not an identifier parameter")
            unless $defs{$ident} && $defs{$ident}{kind} eq 'identifier';
        _fail("query '$key' needs the identifier '$ident'") unless defined $values{$ident};
        return quote_identifier($values{$ident});
    };
    # ONE pass: text that one placeholder puts in is never scanned again, so
    # a database with the name "{IDENT:schema}" stays inside its quotes.
    (my $sql = $row->{sql}) =~ s/\{FROM(?::(_v_[a-z0-9_]+))?\}|\{IDENT:([a-z_][a-z0-9_]*)\}/
        $fill->($1, $2)/ge;
    my ($out, $last, @values, @kinds) = ('', 0);
    for my $np (_named_params($sql)) {
        my ($start, $end, $name) = @$np;
        _fail("query '$key' uses :$name, which is not a value parameter of the row")
            unless $defs{$name} && $defs{$name}{kind} ne 'identifier';
        _fail("query '$key' needs the parameter '$name'") unless defined $values{$name};
        $out .= substr($sql, $last, $start - $last) . '?';
        push @values, $values{$name};
        push @kinds, $defs{$name}{kind};
        $last = $end;
    }
    return ($out . substr($sql, $last), \@values, \@kinds);
}

# ---- reading -----------------------------------------------------------------------

# The Smart::Wire::Client of a client or of a DBI handle of DBD::SmartWire.
sub _client {
    my ($conn) = @_;
    return $conn if Scalar::Util::blessed($conn) && $conn->isa('Smart::Wire::Client');
    my $c = (Scalar::Util::blessed($conn) && $conn->isa('DBI::db')) ? $conn->{sw_client} : undef;
    _fail('the first argument must be a Smart::Wire::Client or a DBD::SmartWire database handle')
        unless Scalar::Util::blessed($c) && $c->isa('Smart::Wire::Client');
    return $c;
}

# Run one query row and return its rows as hashes. Every failure of the
# statement propagates: a failed read is never an empty list.
sub _run {
    my ($c, $row, $params) = @_;
    my ($sql, $values, $kinds) = build($row, $params);
    # The driver binds '?' by position as a literal: a number bare, a text
    # quoted with each quote doubled, a NUL refused (_literal). It skips a
    # '?' inside a literal or a quoted name, so a database with '?' in its
    # name is safe.
    my @binds = map { { value => $values->[$_], type => $kinds->[$_] eq 'int' ? 'number' : 'text' } }
                0 .. $#$values;
    my $res = $c->query_params($sql, @binds);
    _fail("query '$row->{key}' gave no result set") unless $res && $res->{columns};
    my @names  = map { lc $_->{name} } @{ $res->{columns} };
    my @wanted = map { lc } @{ $row->{columns} };
    # A view of another NPS version with other columns must not put a value
    # under the wrong name.
    _fail("query '$row->{key}': the server gave the columns " . join(', ', @names)
        . ', and the catalog file names ' . join(', ', @wanted))
        unless "@names" eq "@wanted" && @names == @wanted;
    return [ map { my $r = $_; +{ map { $wanted[$_] => $r->[$_] } 0 .. $#wanted } } @{ $res->{rows} } ];
}

sub _describe {
    my ($params) = @_;
    return join ', ', map { "$_='$params->{$_}'" } grep { defined $params->{$_} } sort CORE::keys %$params;
}

sub _fetch {
    my ($c, $doc, $key, $version, $params) = @_;
    my $row = _query_row($doc, $key, $version);
    my $rows = _run($c, $row, $params);
    _not_found("query '$key' found no row: no such object " . _describe($params))
        if !@$rows && $row->{empty_means} eq 'not_found';
    return $rows;
}

# The NPS version of the connection, for example [11, 2, 1, 10]. The driver
# reads it once for each connection.
sub server_version {
    my $c = _client(shift);
    return $c->{catalog_nps_version} if $c->{catalog_nps_version};
    my @rows = sort { $a->{rule_order} <=> $b->{rule_order} }
               grep { $_->{key} eq 'nps_version' && $_->{is_active} } @{ document()->{queries} };
    _fail("the catalog file has no active 'nps_version' query") unless @rows;
    # The version query cannot depend on the version: the first active row.
    my $found = _run($c, $rows[0], {});
    _fail('the server gave ' . scalar(@$found) . ' version rows, not 1') unless @$found == 1;
    return $c->{catalog_nps_version} = parse_version($found->[0]{version});
}

# Run the catalog query $key of the file with its named parameters and
# return the rows as a reference to a list of hashes. This is the generic
# entry point: a query row that a later file adds works with no new code.
sub query {
    my ($conn, $key, %params) = @_;
    my $c = _client($conn);
    return _fetch($c, document(), $key, server_version($c), \%params);
}

# ---- names (contract 5.1: catalog and load, one rule) ------------------------------

# The section identifier_folds of the file, or an error.
sub _folds {
    my ($doc) = @_;
    my $spec = $doc->{identifier_folds};
    _fail('the catalog file has no identifier_folds section')
        unless ref $spec eq 'HASH' && ref $spec->{rows} eq 'ARRAY' && _is_text($spec->{query})
            && ref $spec->{name_params} eq 'ARRAY' && ref $spec->{pattern_params} eq 'ARRAY';
    return $spec;
}

# A fold that works on one character at a time. NPS folds each character on
# its own and keeps a character that has no single-character form: it stores
# icx_stra\x{df}e as ICX_STRA\x{df}E, while uc() of the whole text gives ICX_STRASSE
# (the same for the lower case of a dotted capital I).
sub _fold_each {
    my ($fold) = @_;
    return sub {
        my ($text) = @_;
        utf8::upgrade($text);    # Unicode rules for every character, also a Latin-1 one
        return join '', map { my $f = $fold->($_); length $f == 1 ? $f : $_ } split //, $text;
    };
}
my %FOLDS = (upper => _fold_each(sub { uc $_[0] }), lower => _fold_each(sub { lc $_[0] }));

# The first active row of identifier_folds.rows in rule_order for the
# identifier_case of the server. An unknown case is an error, never a guess.
sub _fold_row {
    my ($doc, $case) = @_;
    my @rows = defined $case && !ref $case
        ? sort { $a->{rule_order} <=> $b->{rule_order} }
          grep { $_->{is_active} && defined $_->{identifier_case} && $_->{identifier_case} eq $case }
          @{ _folds($doc)->{rows} }
        : ();
    _fail('no active identifier_folds row for identifier_case ' . (defined $case && !ref $case ? "'$case'" : 'NULL'))
        unless @rows;
    my $row = $rows[0];
    _fail("identifier_folds row '$case' has the unknown fold " . (defined $row->{fold} ? "'$row->{fold}'" : 'NULL'))
        unless defined $row->{fold} && $FOLDS{ $row->{fold} };
    return $row;
}

# The identifier_case of the server ('UPPERCASE' on both lab appliances). The
# driver reads it once for each connection. A value with no active row in the
# file is an error.
sub identifier_case {
    my $c = _client(shift);
    return $c->{catalog_identifier_case} if defined $c->{catalog_identifier_case};
    my ($doc, $version) = (document(), server_version($c));
    my $found = _fetch($c, $doc, _folds($doc)->{query}, $version, {});
    _fail('the server gave ' . scalar(@$found) . ' identifier_case rows, not 1') unless @$found == 1;
    my $value = $found->[0]{identifier_case};
    _fold_row($doc, $value);    # an unknown case is an error now, not at the first fold
    return $c->{catalog_identifier_case} = $value;
}

# A name without the white space (ASCII space, TAB, CR, LF, FF, VT) around
# it. The load calls it for its checks before the fold, so that both read the
# same name.
sub trim_name {
    my ($text) = @_;
    $text =~ s/\A[ \t\r\n\f\x0b]+//;
    $text =~ s/[ \t\r\n\f\x0b]+\z//;
    return $text;
}

# ONE name parser for the catalog and for the bulk load. A plain name folds
# the way the server folds an unquoted name. A name in double quotes keeps its
# case: the quotes go and a doubled quote is one quote. A name that starts
# with a double quote must end with one, with every quote inside doubled.
# $doc is the catalog file, $case the identifier_case of the server.
sub fold_name {
    my ($doc, $case, $text) = @_;
    _fail('a name must be text') unless _is_text($text);
    # White space around a name is not part of the name, as in SQL (review
    # of JDBC #1117): the CSV header "id, name" gives NAME, and the catalog
    # and the load must agree on it. Spaces inside double quotes stay.
    $text = trim_name($text);
    if (substr($text, 0, 1) eq '"') {
        # A quoted name keeps its case: it needs no identifier_case.
        my $body = length $text >= 2 && substr($text, -1) eq '"' ? substr($text, 1, -1) : undef;
        if (defined $body) { (my $rest = $body) =~ s/""//g; undef $body if index($rest, '"') >= 0 }
        _fail("the quoted name '$text' is not complete: a quote inside must be doubled") unless defined $body;
        $body =~ s/""/"/g;
        return $body;
    }
    return $FOLDS{ _fold_row($doc, $case)->{fold} }->($text);
}

# The parameters of a named function with each name and LIKE pattern read by
# fold_name (the lists name_params and pattern_params of the file). A number,
# an object type, the arguments of a procedure and undef stay as they are.
# With $AS_STORED set, nothing folds.
sub fold_params {
    my ($conn, $params) = @_;
    return { %$params } if $AS_STORED;
    my $doc = document();
    my $spec = _folds($doc);
    my %names = map { $_ => 1 } @{ $spec->{name_params} }, @{ $spec->{pattern_params} };
    my @todo = grep { $names{$_} && defined $params->{$_} } sort CORE::keys %$params;
    # A value that is not text is an error before any query goes out.
    for my $k (@todo) { _fail("the parameter '$k' must be a name (text)") unless _is_text($params->{$k}) }
    my %out = %$params;
    my $case;
    for my $k (@todo) {
        my $v = $params->{$k};
        # The identifier_case is read once, and only for a plain name.
        $case = identifier_case($conn) if !defined $case && substr($v, 0, 1) ne '"';
        $out{$k} = fold_name($doc, $case, $v);
    }
    return \%out;
}

# query() for a named function: a plain name folds first.
sub _named {
    my ($conn, $key, %params) = @_;
    my $c = _client($conn);
    my $version = server_version($c);
    return _fetch($c, document(), $key, $version, fold_params($c, \%params));
}

sub _opts {    # named options of a call; an unknown name is an error
    my ($what, $allowed, %o) = @_;
    my %ok = map { $_ => 1 } @$allowed;
    my @bad = sort grep { !$ok{$_} } CORE::keys %o;
    _fail("$what has no option " . join(', ', @bad) . ' (it has: ' . join(', ', @$allowed) . ')') if @bad;
    return %o;
}

sub _system {    # min_objid or min_schemaid 0 lists the system objects too
    my ($name, $include) = @_;
    return $include ? ($name => 0) : ();
}

# The databases whose name matches the LIKE pattern (undef: all).
sub databases {
    my ($conn, @o) = @_;
    my %o = _opts('databases', ['pattern'], @o);
    return _named($conn, 'databases', database_pattern => $o{pattern});
}

# The schemas of 'database' (undef: the current database).
sub schemas {
    my ($conn, @o) = @_;
    my %o = _opts('schemas', [qw(pattern database include_system)], @o);
    return _named($conn, 'schemas', database => $o{database}, schema_pattern => $o{pattern},
        _system(min_schemaid => $o{include_system}));
}

# The tables. OBJTYPE is 'TABLE', 'EXTERNAL TABLE' or 'TEMP TABLE'.
sub tables {
    my ($conn, @o) = @_;
    my %o = _opts('tables', [qw(pattern schema_pattern database objtype_pattern include_system)], @o);
    return _named($conn, 'tables', database => $o{database}, schema_pattern => $o{schema_pattern},
        table_pattern => $o{pattern}, objtype_pattern => $o{objtype_pattern},
        _system(min_objid => $o{include_system}));
}

# The views. include_system => 1 also lists the built-in views.
sub views {
    my ($conn, @o) = @_;
    my %o = _opts('views', [qw(pattern schema_pattern database include_system)], @o);
    return _named($conn, 'views', database => $o{database}, schema_pattern => $o{schema_pattern},
        view_pattern => $o{pattern}, _system(min_objid => $o{include_system}));
}

# The columns of one table, view or sequence, in column order. No such
# relation raises an error with ->not_found.
sub columns {
    my ($conn, $relation, @o) = @_;
    my %o = _opts('columns', [qw(schema database)], @o);
    return _named($conn, 'columns', database => $o{database}, schema => $o{schema}, relation => $relation);
}

# The stored procedures, one row for each overload.
sub procedures {
    my ($conn, @o) = @_;
    my %o = _opts('procedures', [qw(pattern schema_pattern database)], @o);
    return _named($conn, 'procedures', database => $o{database}, schema_pattern => $o{schema_pattern},
        procedure_pattern => $o{pattern});
}

# The synonyms and the objects that they name.
sub synonyms {
    my ($conn, @o) = @_;
    my %o = _opts('synonyms', [qw(pattern schema_pattern database)], @o);
    return _named($conn, 'synonyms', database => $o{database}, schema_pattern => $o{schema_pattern},
        synonym_pattern => $o{pattern});
}

# The sequences.
sub sequences {
    my ($conn, @o) = @_;
    my %o = _opts('sequences', [qw(pattern schema_pattern database include_system)], @o);
    return _named($conn, 'sequences', database => $o{database}, schema_pattern => $o{schema_pattern},
        sequence_pattern => $o{pattern}, _system(min_objid => $o{include_system}));
}

# The storage of each table and external table: ALLOCATED_BYTES, USED_BYTES
# and SKEW. They are undef for a table with no data on disk: undef means
# "no storage", never 0.
sub table_sizes {
    my ($conn, @o) = @_;
    my %o = _opts('table_sizes', [qw(pattern schema_pattern database include_system)], @o);
    return _named($conn, 'table_sizes', database => $o{database}, schema_pattern => $o{schema_pattern},
        table_pattern => $o{pattern}, _system(min_objid => $o{include_system}));
}

# The sessions. A user without the ADMIN privilege sees only its own
# sessions: a short list is a valid answer, not an error.
sub sessions {
    my ($conn, @o) = @_;
    my %o = _opts('sessions', [qw(user_pattern database_pattern)], @o);
    return _named($conn, 'sessions', user_pattern => $o{user_pattern}, database_pattern => $o{database_pattern});
}

# The queries that run now. An empty list is a valid answer.
sub running_queries {
    my ($conn, @o) = @_;
    _opts('running_queries', [], @o);
    return _named($conn, 'running_queries');
}

# The recent queries, newest first. For a user without the ADMIN privilege,
# NPS gives the rows of other users with QH_USER, QH_DATABASE and QH_SQL
# undef; a pattern skips them.
sub query_history {
    my ($conn, @o) = @_;
    my %o = _opts('query_history', [qw(user_pattern database_pattern)], @o);
    return _named($conn, 'query_history', user_pattern => $o{user_pattern}, database_pattern => $o{database_pattern});
}

# The users. Without the ADMIN privilege: only the own user.
sub users {
    my ($conn, @o) = @_;
    my %o = _opts('users', ['pattern'], @o);
    return _named($conn, 'users', user_pattern => $o{pattern});
}

# The groups that the user may see.
sub groups {
    my ($conn, @o) = @_;
    my %o = _opts('groups', ['pattern'], @o);
    return _named($conn, 'groups', group_pattern => $o{pattern});
}

# The (GROUPNAME, USERNAME) pairs of the groups.
sub group_members {
    my ($conn, @o) = @_;
    my %o = _opts('group_members', [qw(group_pattern user_pattern)], @o);
    return _named($conn, 'group_members', group_pattern => $o{group_pattern}, user_pattern => $o{user_pattern});
}

# The user-defined functions, one row for each signature. include_system => 1
# also lists the built-in functions.
sub functions {
    my ($conn, @o) = @_;
    my %o = _opts('functions', [qw(pattern schema_pattern database include_system)], @o);
    return _named($conn, 'functions', database => $o{database}, schema_pattern => $o{schema_pattern},
        function_pattern => $o{pattern}, _system(min_objid => $o{include_system}));
}

# The user-defined aggregates, one row for each signature.
sub aggregates {
    my ($conn, @o) = @_;
    my %o = _opts('aggregates', [qw(pattern schema_pattern database include_system)], @o);
    return _named($conn, 'aggregates', database => $o{database}, schema_pattern => $o{schema_pattern},
        aggregate_pattern => $o{pattern}, _system(min_objid => $o{include_system}));
}

# A search across the object types of a database: tables, external tables,
# views, sequences, synonyms, procedures and more (OBJTYPE).
sub objects {
    my ($conn, @o) = @_;
    my %o = _opts('objects', [qw(pattern schema_pattern objtype_pattern database include_system)], @o);
    return _named($conn, 'objects', database => $o{database}, schema_pattern => $o{schema_pattern},
        object_pattern => $o{pattern}, objtype_pattern => $o{objtype_pattern},
        _system(min_objid => $o{include_system}));
}

# The plain views only (OBJTYPE 'VIEW'): never a materialized, system or
# management view. The DDL export lists views with it.
sub plain_views {
    my ($conn, @o) = @_;
    my %o = _opts('plain_views', [qw(pattern schema_pattern database)], @o);
    return _named($conn, 'plain_views', database => $o{database}, schema_pattern => $o{schema_pattern},
        view_pattern => $o{pattern});
}

# The options of one external table: a list with one row (DATAOBJECT and
# each option of the USING clause). No such external table raises an error
# with ->not_found.
sub external_table {
    my ($conn, $relation, @o) = @_;
    my %o = _opts('external_table', [qw(schema database)], @o);
    return _named($conn, 'external_table', database => $o{database}, schema => $o{schema}, relation => $relation);
}

# The keys of one table: a hash with the lists 'primary_key', 'unique_keys',
# 'foreign_keys' (keys of this table that refer to other tables) and
# 'referencing_keys' (keys of other tables that refer to this table). Each
# list has one row for each key column.
# The table must exist: with no such table the call raises an error with
# ->not_found, so "no keys" never hides a wrong name.
sub keys {
    my ($conn, $relation, @o) = @_;
    my %o = _opts('keys', [qw(schema database)], @o);
    my $c = _client($conn);
    my ($doc, $version) = (document(), server_version($c));
    my $params = fold_params($c, { database => $o{database}, schema => $o{schema}, relation => $relation });
    # The key queries give no row for a table with no key and for a table
    # that does not exist. The 'table' query tells the two cases apart.
    _fetch($c, $doc, 'table', $version, {%$params});
    return { map { $_ => _fetch($c, $doc, $_, $version, {%$params}) } @KEY_QUERIES };
}

# ---- DDL ---------------------------------------------------------------------------

# 'if': a BOOLEAN test. NULL is false. The driver gives a BOOLEAN as the
# text 'true' or 'false'.
sub _is_true {
    my ($v) = @_;
    return 0 unless defined $v;
    return $v ? 1 : 0 if _is_bool($v);
    (my $t = lc "$v") =~ s/^\s+|\s+$//g;
    return $FALSE_TEXTS{$t} ? 0 : 1;
}

# 'if_set': a value is there. DEFAULT 0 is set although 0 is not true.
sub _is_set { defined $_[0] && "$_[0]" ne '' }

sub _passes {
    my ($spec, $get) = @_;
    return 0 if defined $spec->{if} && length $spec->{if} && !_is_true($get->($spec->{if}));
    return 0 if defined $spec->{if_set} && length $spec->{if_set} && !_is_set($get->($spec->{if_set}));
    return 1;
}

# The words that open and close a procedure body in NPS DDL. The server reads
# the body as raw text up to the closing word.
my ($BODY_OPEN, $BODY_CLOSE) = ('BEGIN_PROC', 'END_PROC');

# A procedure body ({field} right after BEGIN_PROC in a template). The body
# is raw catalog text, and the owner of the procedure wrote it. The closing
# word inside the body would end the body early, and the rest of the body
# would run as SQL of the person who runs the DDL. So the word is refused in
# any letter case and in any place, also inside a literal or a comment: the
# server does not lex the body.
sub _check_body {
    my ($name, $text) = @_;
    _fail("the DDL field '$name' holds a NUL character") if index($text, "\0") >= 0;
    _fail("the DDL field '$name' holds the word $BODY_CLOSE, which would close the procedure body "
        . 'early: the driver does not render this DDL') if index(lc $text, lc $BODY_CLOSE) >= 0;
    return $text;
}

# A raw SQL fragment of the catalog ({field} with no ':ident' and no
# ':literal'): a column default, a view definition, a type text. Another user
# can own the object, so the text is not trusted. It must stay ONE piece of
# ONE statement: the SQL scanner of the driver must find no ';' outside a
# literal, a quoted name or a comment, no literal, name or block comment that
# does not end, and no '--' comment that runs to the end of the text (it
# would take the rest of the DDL line with it). Block comments nest, as on
# NPS. $final is true for a fragment that ends its statement (a view
# definition): the catalog text may end with one ';'.
sub _check_fragment {
    my ($name, $text, $final) = @_;
    _fail("the DDL field '$name' holds a NUL character") if index($text, "\0") >= 0;
    # The mark is a code character after the text. When it is not the last
    # code position, a comment or a literal swallowed it.
    my $probe = $text . " \x01";
    my ($code, $why) = Smart::Wire::Client::_code_positions($probe);
    _fail("the DDL field '$name' is not complete SQL text ($why): the driver does not render this DDL")
        unless $code;
    _fail("the DDL field '$name' ends inside a '--' comment: the driver does not render this DDL")
        unless @$code && $code->[-1] == length($probe) - 1;
    pop @$code;
    pop @$code if $final && @$code && substr($probe, $code->[-1], 1) eq ';';
    _fail("the DDL field '$name' holds a ';' outside a literal: it would start a second statement, "
        . 'so the driver does not render this DDL') if grep { substr($probe, $_, 1) eq ';' } @$code;
    return $text;
}

# Fill the placeholders of a DDL template. A name in %$composed is text that
# this module built from checked pieces (a part, a list). $ends is true only
# for the template of a clause whose text is the end of its statement: a raw
# fragment at the end of such a template may end with one ';' (a view
# definition does).
sub _format {
    my ($template, $lookup, $composed, $ends) = @_;
    $composed //= {};
    my ($out, $last) = ('', 0);
    pos($template) = 0;
    while ($template =~ /\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}/g) {
        # Copy the match at once: the lookup can render a nested part, which
        # runs this loop again (a nested {x:literal} once came out quoted twice).
        my ($name, $mode, $start, $end) = ($1, $2, $-[0], $+[0]);
        my $v = $lookup->($name);
        my $text;
        if (defined $mode) {
            # A NULL must never become a quoted name or an empty literal in
            # DDL. A rule that can meet a NULL uses if_set and leaves the
            # clause out.
            _fail("DDL field '$name' is NULL and cannot be " . ($mode eq 'ident' ? 'an identifier' : 'a literal'))
                unless defined $v;
            $text = $mode eq 'ident' ? quote_identifier($v) : _quote_literal($v);
        }
        else {
            $text = defined $v ? "$v" : '';
            if (!$composed->{$name}) {
                my $before = substr($template, 0, $start);
                $before =~ s/\s+\z//;
                $text = $before =~ /\Q$BODY_OPEN\E\z/i
                    ? _check_body($name, $text)
                    : _check_fragment($name, $text, $ends && substr($template, $end) !~ /\S/);
            }
        }
        $out .= substr($template, $last, $start - $last) . $text;
        $last = $end;
    }
    return $out . substr($template, $last);
}

# Returns ($get, \%composed). $get->($name) gives a field; %composed names the
# fields that hold text built by this module (a list, a part).
sub _lookup {
    my ($clause, $row, $obj_row, $params, $extra) = @_;
    my $parts = $clause->{parts} // {};
    my %composed = map { $_ => 1 } CORE::keys %$extra, CORE::keys %$parts;
    my $get;
    $get = sub {
        my ($name) = @_;
        return $extra->{$name} if exists $extra->{$name};
        if (exists $parts->{$name}) {
            my $part = $parts->{$name};
            return _format(_passes($part, $get) ? $part->{then} : ($part->{else} // ''), $get, \%composed);
        }
        for my $src ($row, $obj_row, $params) {
            return $src->{$name} if $src && exists $src->{$name};
        }
        _fail("DDL field '$name' is not in the row, the object row or the parameters");
    };
    return ($get, \%composed);
}

# The DDL statements of one object, from the rows that $fetch->($key,
# \%params) gives. The same algorithm as packaging/catalog_queries.py.
sub render {
    my ($doc, $kind, $version, $params, $fetch) = @_;
    my $obj = _ddl_object($doc, $kind, $version);
    my $term = $doc->{ddl}{statement_terminator};
    my %rows;
    for my $source (sort CORE::keys %{ $obj->{sources} }) {
        my $key = $obj->{sources}{$source};
        my %names = map { $_->{name} => 1 } @{ _query_row($doc, $key, $version)->{params} };
        $rows{$source} = $fetch->($key, { map { $_ => $params->{$_} } grep { $names{$_} } CORE::keys %$params });
    }
    my $found = $rows{ $obj->{object_source} };
    # Two object rows must not give the DDL of one of them.
    _fail("$kind " . _describe($params) . ': ' . scalar(@$found) . ' object rows, not 1') unless @$found == 1;
    my $obj_row = $found->[0];
    for my $guard (@{ $obj->{guards} // [] }) {
        my $v = $obj_row->{ $guard->{field} };
        my $bad = (exists $guard->{in} && !grep { defined $v && $_ eq $v } @{ $guard->{in} })
               || ($guard->{set} && !_is_set($v));
        _fail("$kind " . _describe($params) . ": $guard->{field} is "
            . (defined $v ? "'$v'" : 'NULL') . ": $guard->{reason}") if $bad;
    }
    my (@statements, $current);
    for my $cname (@{ $obj->{clause_order} }) {
        my $clause = $obj->{clauses}{$cname};
        my $has_source = defined $clause->{source} && length $clause->{source};
        my @source_rows = grep { my $r = $_; _passes($clause, sub { $r->{ $_[0] } }) }
                          ($has_source ? @{ $rows{ $clause->{source} } } : ($obj_row));
        my @items;
        # Only the text of a clause that starts a statement, with nothing put
        # after it, can be the end of that statement.
        my $ends = $clause->{new_statement} && !length($clause->{suffix} // '') && !length($clause->{separator} // '') ? 1 : 0;
        if (defined(my $gb = $clause->{group_by})) {
            my (%groups, @order);
            for my $r (@source_rows) {
                my $k = $gb eq '*' ? '*' : defined $r->{$gb} ? "v$r->{$gb}" : 'u';
                push @order, $k unless $groups{$k};
                push @{ $groups{$k} }, $r;
            }
            for my $k (@order) {
                my $group = $groups{$k};
                my $lists = $clause->{lists} // {};
                my %extra = map { my $f = $lists->{$_}; $_ => join(', ', map { quote_identifier($_->{$f}) } @$group) }
                            CORE::keys %$lists;
                my ($get, $composed) = _lookup($clause, $group->[0], $obj_row, $params, \%extra);
                push @items, _format($clause->{template}, $get, $composed, $ends);
            }
        }
        else {
            for my $r (@source_rows) {
                my ($get, $composed) = _lookup($clause, $r, $obj_row, $params, {});
                push @items, _format($clause->{template}, $get, $composed, $ends);
            }
        }
        my $text;
        my ($prefix, $suffix) = ($clause->{prefix} // '', $clause->{suffix} // '');
        if (@items) {
            if ($has_source && $clause->{new_statement}) {
                push @statements, map { $prefix . $_ . $suffix } @items;
                $current = undef;
                next;
            }
            $text = $prefix . join($clause->{separator} // '', @items) . $suffix;
        }
        elsif ($has_source && exists $clause->{if_empty}) { $text = $clause->{if_empty} }
        else { next }
        if ($clause->{new_statement} || !defined $current) {
            push @statements, $text;
            $current = $#statements;
        }
        else {
            # A fragment with a final ';' ended the statement (a view
            # definition). Text after it would be a second statement.
            (my $so_far = $statements[$current]) =~ s/\s+\z//;
            _fail("$kind " . _describe($params) . ": the clause '$cname' adds text after the end of a statement")
                if length($so_far) >= length($term) && substr($so_far, -length $term) eq $term;
            $statements[$current] .= $text;
        }
    }
    for my $s (@statements) {
        (my $trimmed = $s) =~ s/\s+\z//;
        next if length($trimmed) >= length($term) && substr($trimmed, -length $term) eq $term;
        $s =~ s/\n+\z//;
        $s .= $term;
    }
    return \@statements;
}

# The parameters of a DDL object row from the call arguments. The object
# name is the first parameter of the row that is not 'database' or 'schema';
# every other parameter is a named option (for a procedure: arguments =>
# '(INTEGER, CHARACTER VARYING(20))').
sub _ddl_params {
    my ($obj, $kind, $name, %o) = @_;
    my @defs = map { $_->{name} } @{ $obj->{params} };
    my @own = grep { $_ ne 'database' && $_ ne 'schema' } @defs;
    _fail("the DDL object '$kind' has no name parameter") unless @own;
    my %allowed = map { $_ => 1 } @defs;
    delete $allowed{ $own[0] };
    my @bad = sort grep { !$allowed{$_} } CORE::keys %o;
    _fail("ddl('$kind') has no option " . join(', ', @bad) . ' (it has: '
        . (join(', ', sort CORE::keys %allowed) || 'none') . ')') if @bad;
    return { $own[0] => $name, map { $_ => $o{$_} } grep { $allowed{$_} } @defs };
}

# The DDL of one object as a reference to a list of statements, in the
# order in which they must run. Each statement ends with ';'.
#
# $kind is 'table', 'view', 'procedure', 'synonym' or 'sequence' (see
# ddl_kinds). $name and schema => are the names as NPS stores them. A
# procedure also needs arguments =>, the ARGUMENTS text of procedures(), for
# example '(INTEGER)'. A sequence needs database =>.
#
# The object is not found: an error with ->not_found. The rules of the file
# refuse the object (an external table, for example): an error with the
# reason. The call never returns empty or partial DDL.
sub ddl_statements {
    my ($conn, $kind, $name, %o) = @_;
    my $c = _client($conn);
    my ($doc, $version) = (document(), server_version($c));
    _fail('kind must be text, one of: ' . join(', ', ddl_kinds())) unless _is_text($kind);
    $kind = lc $kind;
    my $obj = _ddl_object($doc, $kind, $version);
    my $params = fold_params($c, _ddl_params($obj, $kind, $name, %o));
    my $statements = render($doc, $kind, $version, $params,
        sub { _fetch($c, $doc, $_[0], $version, $_[1]) });
    _fail("$kind " . _describe($params) . ': the rules gave no DDL') unless @$statements;
    return $statements;
}

# The DDL of one object as one text: the statements of ddl_statements(),
# each on a new line. To run the DDL, send each statement of
# ddl_statements() on its own: the body of a procedure holds ';' characters.
sub ddl {
    my ($conn, $kind, $name, %o) = @_;
    return join "\n", @{ ddl_statements($conn, $kind, $name, %o) };
}

# ---- DDL export --------------------------------------------------------------------

# The rows of ddl.export.order that apply on the server version, in
# rule_order. $kinds limits the kinds. A kind with no row is an error: the
# export must not leave a kind out in silence.
sub _export_rows {
    my ($doc, $version, $kinds) = @_;
    my $export = $doc->{ddl}{export};
    _fail('the catalog file has no ddl.export order')
        unless ref $export eq 'HASH' && ref $export->{order} eq 'ARRAY';
    my @rows = grep { $_->{is_active} && _in_range($_, $version) }
               sort { $a->{rule_order} <=> $b->{rule_order} } @{ $export->{order} };
    return @rows unless defined $kinds;
    # A plain string would read as one kind with no list: refuse it.
    _fail("objects must be a list of DDL kinds, for example ['table', 'view']")
        if ref $kinds ne 'ARRAY' || grep { !_is_string($_) } @$kinds;
    # An empty filter exports nothing: that is a caller error, not an empty schema.
    _fail('objects is empty: give at least one DDL kind, or undef for every kind') unless @$kinds;
    my %want = map { lc($_) => 1 } @$kinds;
    my %have = map { $_->{object} => 1 } @rows;
    my @missing = sort grep { !$have{$_} } CORE::keys %want;
    _fail('the DDL export has no active row for ' . join(', ', @missing) . ' on NPS ' . join('.', @$version))
        if @missing;
    return grep { $want{ $_->{object} } } @rows;
}

# The parameters of the list query of an export row or of the schema_check.
sub _list_params {
    my ($doc, $version, $row, $args) = @_;
    my %kind_of = map { $_->{name} => $_->{kind} } @{ _query_row($doc, $row->{list_query}, $version)->{params} };
    my %params = %{ $row->{list_values} // {} };
    my $args_of = $row->{list_args} // {};
    for my $pname (CORE::keys %$args_of) {
        my $value = $args->{ $args_of->{$pname} };
        next unless defined $value;
        # The schema goes to a LIKE parameter: escape it, so that the schema
        # MY_S does not also list the objects of MYXS.
        $params{$pname} = $kind_of{$pname} eq 'like' ? escape_like($value) : $value;
    }
    return \%params;
}

sub _cmp_values {
    my ($x, $y) = @_;
    return -1 if !defined $x && defined $y;
    return 1 if defined $x && !defined $y;
    return 0 if !defined $x;
    return ($x =~ /\A-?[0-9]+\z/ && $y =~ /\A-?[0-9]+\z/) ? $x <=> $y : $x cmp $y;
}

# The export algorithm of ddl.export, on the rows that $fetch->($key,
# \%params) gives. The same algorithm as packaging/catalog_queries.py.
sub _export {
    my ($doc, $version, $schema, $database, $kinds, $fetch) = @_;
    _fail('the DDL export needs a schema name') unless _is_text($schema) && length $schema;
    my $args = { schema => $schema, database => $database };
    my @rows = _export_rows($doc, $version, $kinds);
    my $check = $doc->{ddl}{export}{schema_check};
    _fail('the catalog file has no ddl.export schema_check') unless ref $check eq 'HASH';
    my $found = $fetch->($check->{list_query}, _list_params($doc, $version, $check, $args));
    # The list query matches with LIKE; the check needs the exact name, so an
    # empty export never stands for a schema that is not there.
    _not_found("the DDL export found no schema '$schema'"
        . (defined $database ? " in database '$database'" : '')
        . ': no such schema (NPS keeps names in upper case unless they were quoted)')
        unless grep { defined $_->{ $check->{match_field} } && $_->{ $check->{match_field} } eq $schema } @$found;
    my @statements;
    for my $row (@rows) {
        my @listed = @{ $fetch->($row->{list_query}, _list_params($doc, $version, $row, $args)) };
        if (defined $row->{sort_field}) {
            my $f = $row->{sort_field};
            # Perl's sort is stable ('use sort' above); equal values keep the
            # order of the list. A numeric column (OBJID) sorts as a number.
            @listed = sort { _cmp_values($a->{$f}, $b->{$f}) } @listed;
        }
        for my $item (@listed) {
            my %p = map { $_ => $item->{ $row->{ddl_params}{$_} } } CORE::keys %{ $row->{ddl_params} };
            my $st = eval { render($doc, $row->{object}, $version, \%p, $fetch) };
            if (!$st) {
                # A refused or vanished object stops the export and names the
                # object: a skip would give a schema with a hole.
                my $e = $@;
                my $ours = Scalar::Util::blessed($e) && $e->isa('Smart::Wire::Catalog::Error');
                # A server or link failure is not a refusal: it propagates as it is.
                die $e unless $ours;
                die Smart::Wire::Catalog::Error->new(
                    "DDL export of $row->{object} " . _describe(\%p) . ': ' . $e->message,
                    not_found => $e->not_found);
            }
            push @statements, @$st;
        }
    }
    return \@statements;
}

# The DDL of the objects of one schema as a reference to a list of
# statements, in the order in which they must run (the ddl.export order of
# the file). The export holds six kinds: sequence, table, external_table,
# view, procedure and synonym. It does not export functions, aggregates,
# libraries or materialized views; a schema that holds them is not an error.
#
# $schema is the name as NPS stores it (upper case unless it was quoted). A
# schema that does not exist, or a name in the wrong case, is an error with
# ->not_found. database => undef is the current database. objects => [..]
# limits the kinds (case does not matter); a plain string, an empty list or
# an unknown kind is an error. A rule that refuses a listed object, or a
# listed object that is gone, is an error that names the object: the call
# never returns a partial export. A schema with no object of the six kinds
# gives an empty list.
sub export_ddl {
    my ($conn, $schema, @o) = @_;
    my %o = _opts('export_ddl', [qw(database objects)], @o);
    my $c = _client($conn);
    my ($doc, $version) = (document(), server_version($c));
    _fail('the DDL export needs a schema name') unless _is_text($schema) && length $schema;
    my $names = fold_params($c, { schema => $schema, database => $o{database} });
    return _export($doc, $version, $names->{schema}, $names->{database}, $o{objects},
        sub { _fetch($c, $doc, $_[0], $version, $_[1]) });
}

1;

__END__

=head1 NAME

Smart::Wire::Catalog - catalog lists and DDL reconstruction for IBM Netezza (NPS)

=head1 SYNOPSIS

    use Smart::Wire::Catalog;
    my $tables = Smart::Wire::Catalog::tables($client, schema_pattern => 'ADMIN');
    my $cols   = Smart::Wire::Catalog::columns($client, 'ORDERS', schema => 'ADMIN');
    print Smart::Wire::Catalog::ddl($client, 'table', 'ORDERS', schema => 'ADMIN');

=head1 DESCRIPTION

Reads every catalog query and DDL rule from the shipped file
F<catalog-queries.json>. The first argument of each function is a
Smart::Wire::Client or a DBI database handle of DBD::SmartWire. Each row is
a hash with lower-case keys. A failed read raises; an exact lookup that
finds no object raises an error whose C<not_found> method is true.

=head1 AUTHOR

Smart Associates Limited, E<lt>smartwire-support@smart.associatesE<gt>

=cut
