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
# - A name is the name as NPS stores it: an unquoted name is upper case, a
#   quoted name keeps its case. This module does not fold the case.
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
use Carp ();
use File::Basename ();
use File::Spec ();
use JSON::PP ();
use Scalar::Util ();

our $VERSION = '0.2.11';
our $FILE_NAME = 'catalog-queries.json';
our $SUPPORTED_FILE_VERSION = 1;    # the 'version' of the file layout that this reader knows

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
    return query($conn, 'databases', database_pattern => $o{pattern});
}

# The schemas of 'database' (undef: the current database).
sub schemas {
    my ($conn, @o) = @_;
    my %o = _opts('schemas', [qw(pattern database include_system)], @o);
    return query($conn, 'schemas', database => $o{database}, schema_pattern => $o{pattern},
        _system(min_schemaid => $o{include_system}));
}

# The tables. OBJTYPE is 'TABLE', 'EXTERNAL TABLE' or 'TEMP TABLE'.
sub tables {
    my ($conn, @o) = @_;
    my %o = _opts('tables', [qw(pattern schema_pattern database objtype_pattern include_system)], @o);
    return query($conn, 'tables', database => $o{database}, schema_pattern => $o{schema_pattern},
        table_pattern => $o{pattern}, objtype_pattern => $o{objtype_pattern},
        _system(min_objid => $o{include_system}));
}

# The views. include_system => 1 also lists the built-in views.
sub views {
    my ($conn, @o) = @_;
    my %o = _opts('views', [qw(pattern schema_pattern database include_system)], @o);
    return query($conn, 'views', database => $o{database}, schema_pattern => $o{schema_pattern},
        view_pattern => $o{pattern}, _system(min_objid => $o{include_system}));
}

# The columns of one table, view or sequence, in column order. No such
# relation raises an error with ->not_found.
sub columns {
    my ($conn, $relation, @o) = @_;
    my %o = _opts('columns', [qw(schema database)], @o);
    return query($conn, 'columns', database => $o{database}, schema => $o{schema}, relation => $relation);
}

# The stored procedures, one row for each overload.
sub procedures {
    my ($conn, @o) = @_;
    my %o = _opts('procedures', [qw(pattern schema_pattern database)], @o);
    return query($conn, 'procedures', database => $o{database}, schema_pattern => $o{schema_pattern},
        procedure_pattern => $o{pattern});
}

# The synonyms and the objects that they name.
sub synonyms {
    my ($conn, @o) = @_;
    my %o = _opts('synonyms', [qw(pattern schema_pattern database)], @o);
    return query($conn, 'synonyms', database => $o{database}, schema_pattern => $o{schema_pattern},
        synonym_pattern => $o{pattern});
}

# The sequences.
sub sequences {
    my ($conn, @o) = @_;
    my %o = _opts('sequences', [qw(pattern schema_pattern database include_system)], @o);
    return query($conn, 'sequences', database => $o{database}, schema_pattern => $o{schema_pattern},
        sequence_pattern => $o{pattern}, _system(min_objid => $o{include_system}));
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
    my %params = (database => $o{database}, schema => $o{schema}, relation => $relation);
    # The key queries give no row for a table with no key and for a table
    # that does not exist. The 'table' query tells the two cases apart.
    _fetch($c, $doc, 'table', $version, {%params});
    return { map { $_ => _fetch($c, $doc, $_, $version, {%params}) } @KEY_QUERIES };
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

sub _format {
    my ($template, $lookup) = @_;
    (my $out = $template) =~ s/\{([a-z_][a-z0-9_]*)(?::(ident|literal))?\}/
        my $v = $lookup->($1);
        !defined $2 ? (defined $v ? "$v" : '') : $2 eq 'ident' ? quote_identifier($v) : _quote_literal($v)/ge;
    return $out;
}

sub _lookup {
    my ($clause, $row, $obj_row, $params, $extra) = @_;
    my $parts = $clause->{parts} // {};
    my $get;
    $get = sub {
        my ($name) = @_;
        return $extra->{$name} if exists $extra->{$name};
        if (exists $parts->{$name}) {
            my $part = $parts->{$name};
            return _format(_passes($part, $get) ? $part->{then} : ($part->{else} // ''), $get);
        }
        for my $src ($row, $obj_row, $params) {
            return $src->{$name} if $src && exists $src->{$name};
        }
        _fail("DDL field '$name' is not in the row, the object row or the parameters");
    };
    return $get;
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
                push @items, _format($clause->{template}, _lookup($clause, $group->[0], $obj_row, $params, \%extra));
            }
        }
        else {
            push @items, _format($clause->{template}, _lookup($clause, $_, $obj_row, $params, {})) for @source_rows;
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
        else { $statements[$current] .= $text }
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
    my $params = _ddl_params($obj, $kind, $name, %o);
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
