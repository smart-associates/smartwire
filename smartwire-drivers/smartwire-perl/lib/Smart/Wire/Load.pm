package Smart::Wire::Load;

# Bulk load for NPS: load_rows() and load_csv() (CATALOG-AND-LOAD.md section
# 7; the Perl port of the Python reference smartwire/load.py).
#
#   use Smart::Wire::Load;
#   my $c = Smart::Wire::Client->connect(...);      # or a DBI $dbh of DBD::SmartWire
#   my $res = Smart::Wire::Load::load_rows($c, 'orders', [[1, 'a'], [2, 'b']],
#                                          columns => ['id', 'name']);
#   printf "%d inserted, %d rejected\n", $res->inserted, $res->rejected;
#   Smart::Wire::Load::load_csv($c, 'orders', '/data/orders.csv');
#
# Both functions load through ONE external-table statement
# INSERT INTO t SELECT * FROM EXTERNAL '<file>' (...) USING (...) from a
# private temporary client file, with the driver's own client-file code, so
# the load works on NPS 7.2 and NPS 11.2.
#
# Every rule is DATA: the file bulk-load.json next to this module, a
# byte-equal copy of smartwire-drivers/bulk-load.json. The SQL text, the
# USING options, the type of a new column, the CSV reading of a value, the
# encoding of a column and the escaping of a value come from the file. The
# only list in this module is the map from a Perl value to a kind
# (value_kind).
#
# Rules:
# - Names follow the SQL identifier rules: a plain table, schema or column
#   name folds to the identifier_case of the server (upper case on default
#   NPS), so 'orders' loads ORDERS. A name in double quotes ('"orders"')
#   keeps its case; "" inside it is one double quote. The fold is the one of
#   the catalog (Smart::Wire::Catalog::fold_name). The load refuses, before
#   any statement: an empty quoted name, a plain name with a double quote
#   inside, a quoted name that is not complete, and a plain name with a '.'
#   (give the schema in 'schema', or quote the name).
# - inserted comes from the command tag of the INSERT, never from the
#   number of rows sent. rejected is sent - inserted, and bad_rows lists the
#   bad rows that the server logged.
# - max_errors => 0 (the default): one bad row fails the whole load and
#   nothing is inserted. max_errors => n: up to n bad rows are left out, and
#   the result counts and names them. A row is never dropped in silence.
# - The load runs in the caller's transaction. With an open transaction (or
#   DBI AutoCommit off) the helper never commits. With no open transaction
#   the helper runs CREATE TABLE and the INSERT in one transaction of its
#   own. A table that the helper created does not stay after a failed load.
# - The temporary directory (mode 0700) and file (mode 0600) are deleted in
#   every case. With local_data_dir set they are inside it. During the load
#   statement the driver serves exactly that file, keeps the server's .nzlog
#   in memory, and refuses every other file and every unload.
# - Error texts and WARNING lines name the row, the line, the column and the
#   column type, never a field value. The server reason (it can quote the
#   field) is only in the bad_rows of the result or of the error.

use strict;
use warnings;
use B ();
use Carp ();
use Encode ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use File::Basename ();
use File::Path ();
use File::Spec ();
use File::Temp ();
use JSON::PP ();
use Math::BigFloat ();
use Math::BigInt ();
use Scalar::Util ();
use Smart::Wire::Catalog ();
use Smart::Wire::Client ();

our $VERSION = '0.2.11';
our $FILE_NAME = 'bulk-load.json';
our $SUPPORTED_FILE_VERSION = 1;    # the 'version' of the file layout that this reader knows

# An optional logger: $LOG->($level, $text) with $level 'info'. The driver
# has no logger of its own; WARNING lines go to warn().
our $LOG;

my %CREATE = map { $_ => 1 } qw(if_missing never);
my $TAG_RE = qr/\AINSERT [0-9]+ ([0-9]+)\z/;
my $BAD_RE = qr/^\s*\d+:\s+(\d+)\(\d+\)\s+\[(\d+),\s*([^\]]*)\]\s*(.*)$/;
# A column type that a caller gives in 'columns' goes into the SQL text:
# words, and an optional (n) or (n,m). Nothing else.
my $SQL_TYPE_RE = qr/\A[A-Za-z][A-Za-z0-9_]*(?: [A-Za-z][A-Za-z0-9_]*)*(?:\(\s*[0-9]+\s*(?:,\s*[0-9]+\s*)?\))?\z/;
my %KINDS = map { $_ => 1 } qw(integer float decimal boolean date timestamp time text bytes);
# The encodings of column_encodings that this reader writes (RULE KEYS).
my %ENCODINGS = ('latin9' => 'iso-8859-15', 'utf-8' => 'UTF-8', 'ascii' => 'ascii', 'binary' => undef);
my %FLOAT_FORMS = map { $_ => 1 } qw(positional shortest);
# The keys of csv_rules and escape_rules that this reader implements. A key
# that it does not know is an error, never a value read in silence.
# The column statistics that type_rules limits and templates may name.
my %STATS = map { $_ => 1 } qw(min_value max_value precision scale max_chars max_bytes);
my %CSV_KEYS = map { $_ => 1 } qw(encoding strip_bom unquoted_empty quoted_empty record_ends
                                  skip_empty_lines conflict_kind about);
my %ESCAPE_KEYS = map { $_ => 1 } qw(delimiter escape null_marker record_end escaped_characters
                                     refused_characters about proof);
my %RECORD_ENDS = map { $_ => 1 } ("\r\n", "\n", "\r");
my %EMPTY_MEANS = map { $_ => 1 } qw(null empty_string);

# ---- errors ------------------------------------------------------------------------

# The error of a load. As a string it is the message. ->kind is
# 'programming' (a bad call: nothing was sent), 'data' (a value of a row
# cannot load), 'rules' (bulk-load.json), 'operational' (the server or the
# file system) or 'bad_rows' (the server refused rows; see BadRowsError).
# ->bad_rows lists the rows that the server logged (hashes with row, line
# (CSV only), column, type and reason). ->sqlstate is the SQLSTATE of the
# server error under it, or undef.
package Smart::Wire::Load::Error;
use overload '""' => sub { $_[0]{message} }, 'bool' => sub { 1 }, fallback => 1;
sub new {
    my ($class, $message, %o) = @_;
    $message .= "\n" unless $message =~ /\n\z/;
    return bless { message => $message, kind => $o{kind} // 'programming',
                   bad_rows => $o{bad_rows} // [], sent => $o{sent},
                   sqlstate => $o{sqlstate}, cause => $o{cause} }, $class;
}
sub message  { $_[0]{message} }
sub kind     { $_[0]{kind} }
sub bad_rows { $_[0]{bad_rows} }
sub sent     { $_[0]{sent} }
sub sqlstate { $_[0]{sqlstate} }
sub cause    { $_[0]{cause} }

# The server refused rows of the load: more bad rows than max_errors. With
# max_errors 0 one bad row fails the load; nothing is inserted.
package Smart::Wire::Load::BadRowsError;
our @ISA = ('Smart::Wire::Load::Error');

# The result of a load. table is "SCHEMA"."TABLE"; sent is the number of
# rows written to the file; inserted comes from the INSERT command tag;
# rejected = sent - inserted; created is true when the helper created the
# table; bad_rows lists the rows that the server logged as bad.
package Smart::Wire::Load::Result;
sub new { my ($c, %o) = @_; $o{rejected} = $o{sent} - $o{inserted}; return bless {%o}, $c }
sub table    { $_[0]{table} }
sub sent     { $_[0]{sent} }
sub inserted { $_[0]{inserted} }
sub rejected { $_[0]{rejected} }
sub created  { $_[0]{created} ? 1 : 0 }
sub bad_rows { $_[0]{bad_rows} }

package Smart::Wire::Load;

sub _err   { my ($msg, %o) = @_; die Smart::Wire::Load::Error->new($msg, %o) }
sub _rules { _err("bulk-load.json: $_[0]", kind => 'rules') }
sub _warn  { warn "smartwire: WARNING - $_[0]\n" }
sub _info  { $LOG->('info', $_[0]) if ref $LOG eq 'CODE' }

# ---- the file --------------------------------------------------------------------

our %DOC_CACHE;    # the parsed files by path (a test may put a changed file here)

sub _file_path { return File::Spec->catfile(File::Basename::dirname($INC{'Smart/Wire/Load.pm'} // __FILE__), $FILE_NAME) }

# The structure that this reader relies on, and every key and value that it
# implements (RULE KEYS: a key or a value that it does not know is an
# error). The full validation is the packaging gate packaging/bulk_load.py.
sub _check_document {
    my ($doc, $path) = @_;
    _rules("$path: file version " . (ref $doc eq 'HASH' ? $doc->{version} // 'none' : 'none')
         . " is not supported (this driver reads version $SUPPORTED_FILE_VERSION)")
        unless ref $doc eq 'HASH' && defined $doc->{version} && $doc->{version} eq $SUPPORTED_FILE_VERSION;
    for my $name (qw(statements using_options kind_merge type_rules text_rules column_encodings
                     float_text_rules value_refusals target_relation_types)) {
        _rules("$path: '$name' must be a list") unless ref $doc->{$name} eq 'ARRAY';
    }
    for my $name (qw(escape_rules csv_rules)) {
        _rules("$path: '$name' must be an object") unless ref $doc->{$name} eq 'HASH';
    }
    my $csv = $doc->{csv_rules};
    for my $k (sort keys %$csv) { _rules("csv_rules: this driver does not know the key '$k'") unless $CSV_KEYS{$k} }
    _rules("csv_rules.encoding '" . ($csv->{encoding} // 'none') . "' is not known (this driver reads utf-8)")
        unless defined $csv->{encoding} && lc $csv->{encoding} eq 'utf-8';
    for my $k (qw(unquoted_empty quoted_empty)) {
        _rules("csv_rules.$k '" . ($csv->{$k} // 'none') . "' is not known (null or empty_string)")
            unless defined $csv->{$k} && $EMPTY_MEANS{ $csv->{$k} };
    }
    _rules('csv_rules.record_ends must be a non-empty list of CR LF, LF and CR')
        unless ref $csv->{record_ends} eq 'ARRAY' && @{ $csv->{record_ends} }
            && !grep { !defined $_ || !$RECORD_ENDS{$_} } @{ $csv->{record_ends} };
    for my $k (qw(strip_bom skip_empty_lines)) {
        _rules("csv_rules.$k must be true or false") unless JSON::PP::is_bool($csv->{$k});
    }
    _rules("csv_rules.conflict_kind '" . ($csv->{conflict_kind} // 'none') . "' is not a kind")
        unless defined $csv->{conflict_kind} && $KINDS{ $csv->{conflict_kind} };
    my $esc = $doc->{escape_rules};
    for my $k (sort keys %$esc) { _rules("escape_rules: this driver does not know the key '$k'") unless $ESCAPE_KEYS{$k} }
    for my $k (qw(delimiter escape)) {
        _rules("escape_rules.$k must be one ASCII character")
            unless defined $esc->{$k} && length $esc->{$k} == 1 && $esc->{$k} =~ /\A[\x01-\x7f]\z/;
    }
    for my $k (qw(null_marker record_end)) {
        _rules("escape_rules.$k must be ASCII text") unless defined $esc->{$k} && length $esc->{$k} && $esc->{$k} =~ /\A[\x01-\x7f]+\z/;
    }
    for my $k (qw(escaped_characters refused_characters)) {
        _rules("escape_rules.$k must be a list of single characters")
            unless ref $esc->{$k} eq 'ARRAY' && !grep { !defined $_ || length $_ != 1 } @{ $esc->{$k} };
    }
    _rules('escape_rules.escaped_characters must hold the escape, the delimiter and the record end')
        unless !grep { my $c = $_; !grep { $_ eq $c } @{ $esc->{escaped_characters} } }
                     $esc->{escape}, $esc->{delimiter}, split //, $esc->{record_end};
    # The strict value checks read only active rows: a switched-off row may name
    # a value that this driver does not implement yet (team rule: keep unused
    # rows, switched off).
    for my $r (grep { $_->{is_active} } @{ $doc->{text_rules} }) {
        _rules("text_rules: the kind '" . ($r->{kind} // 'none') . "' cannot come from CSV text")
            unless defined $r->{kind} && $KINDS{ $r->{kind} } && $r->{kind} ne 'bytes';
    }
    for my $r (grep { $_->{is_active} } @{ $doc->{column_encodings} }) {
        _rules("column_encodings: the encoding '" . ($r->{encoding} // 'none') . "' is not known")
            unless defined $r->{encoding} && exists $ENCODINGS{ $r->{encoding} };
    }
    for my $r (grep { $_->{is_active} } @{ $doc->{float_text_rules} }) {
        _rules("float_text_rules: the form '" . ($r->{form} // 'none') . "' is not known")
            unless defined $r->{form} && $FLOAT_FORMS{ $r->{form} };
    }
    for my $r (grep { $_->{is_active} } @{ $doc->{type_rules} }, @{ $doc->{kind_merge} }) {
        for my $k (grep { defined } $r->{kind}, $r->{result}, @{ $r->{kinds} // [] }) {
            _rules("the kind '$k' is not known") unless $KINDS{$k};
        }
    }
    # RULE KEYS DETAIL (review of Ruby #1121; the checks of the Python
    # reference _check_rule_keys), active rows only:
    # (a) a type_rules limit names a known stat and has only stat, min, max;
    # (b) a type_rules template names only known stats;
    # (c) a using_options value names only {maxerrors} or {logdir};
    # (d) value_refusals.ignore_case is true or false;
    # (e) escape_rules.escape is one character (checked above).
    for my $r (grep { $_->{is_active} } @{ $doc->{type_rules} }) {
        # A limits value that is a JSON object (not a list) was read as a list
        # of one limit. The Python reference refuses it: limits is a list.
        _rules('type_rules: limits must be a list') if defined $r->{limits} && ref $r->{limits} ne 'ARRAY';
        for my $lim (@{ ref $r->{limits} eq 'ARRAY' ? $r->{limits} : [] }) {
            _rules('type_rules: a limit must have a known stat (' . join(', ', sort keys %STATS)
                   . ') and only the keys stat, min and max')
                unless ref $lim eq 'HASH' && defined $lim->{stat} && $STATS{ $lim->{stat} }
                    && !grep { !/\A(?:stat|min|max)\z/ } keys %$lim;
        }
        for my $ph (($r->{template} // '') =~ /\{([a-z_]+)\}/g) {
            _rules("type_rules: the template placeholder {$ph} is not a known stat") unless $STATS{$ph};
        }
    }
    for my $r (grep { $_->{is_active} } @{ $doc->{using_options} }) {
        for my $ph (($r->{value} // '') =~ /\{([a-z_]+)\}/g) {
            _rules("using_options: the placeholder {$ph} is not known (maxerrors or logdir)") unless $ph =~ /\A(?:maxerrors|logdir)\z/;
        }
    }
    _rules("'value_refusals' must be a list") unless ref $doc->{value_refusals} eq 'ARRAY';
    for my $r (grep { $_->{is_active} } @{ $doc->{value_refusals} }) {
        _rules('value_refusals.ignore_case must be true or false') unless JSON::PP::is_bool($r->{ignore_case});
    }
    _rules("null_kind '" . ($doc->{null_kind} // 'none') . "' is not a kind")
        unless defined $doc->{null_kind} && $KINDS{ $doc->{null_kind} };
    return $doc;
}

# The parsed bulk-load file. The shipped file loads once per process. A
# file that cannot be read or parsed is an error of kind 'rules'.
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
        JSON::PP->new->utf8->allow_bignum->decode($bytes);
    };
    if (!defined $doc) {
        (my $why = "$@") =~ s/\s+\z//;
        _rules("cannot read $path: $why");
    }
    _check_document($doc, $path);
    $DOC_CACHE{$path} = $doc if $shipped;
    return $doc;
}

# The active rows in the version range, in rule_order.
sub _active {
    my ($rows, $version) = @_;
    return grep { $_->{is_active} && Smart::Wire::Catalog::_in_range($_, $version) }
           sort { $a->{rule_order} <=> $b->{rule_order} } @$rows;
}

sub _fill {
    my ($text, $values, $what) = @_;
    $text =~ s{\{([a-z_]+)\}}{
        exists $values->{$1} ? $values->{$1} : _rules("$what: unknown placeholder {$1}")
    }ge;
    return $text;
}

sub _statement {
    my ($doc, $key, $version, $values) = @_;
    for my $row (_active($doc->{statements}, $version)) {
        return _fill($row->{sql}, $values, "statement '$key'") if $row->{key} eq $key;
    }
    _rules("no active statement '$key' for NPS " . join('.', @$version));
}

sub _first_match {
    my ($rows, $version, $field, $text, $what) = @_;
    for my $row (_active($rows, $version)) {
        return $row if $text =~ /\A(?s:$row->{$field})/;
    }
    _rules("no active $what row for the type $text");
}

# ---- names and SQL ---------------------------------------------------------------

sub _check_name {
    my ($what, $name) = @_;
    _err("$what must be a non-empty name with no NUL character")
        unless defined $name && !ref $name && length $name && index($name, "\0") < 0;
    return $name;
}

# The name as NPS stores it. ONE parser: the catalog fold_name folds a plain
# name and reads a quoted one. Contract 7.2 rule 5 and the review of Rust
# #1118: before that call the load refuses an empty quoted name (""), a
# plain name with a double quote inside (a"b, abc"), a quoted name that is
# not complete (a lone quote), and a plain name with a '.' (sales.orders is
# one name to the load, not a schema and a table: give the schema in
# 'schema', or quote the name). White space around a name is not part of
# it (the fold trims it; the checks read the trimmed name too).
sub _resolve_name {
    my ($what, $name, $fold) = @_;
    _check_name($what, $name);
    my $t = Smart::Wire::Catalog::trim_name($name);
    _err("$what: a name of white space only is not a name") unless length $t;
    if (substr($t, 0, 1) eq '"') {
        my $inner = length $t >= 2 && substr($t, -1) eq '"' ? substr($t, 1, -1) : undef;
        if (defined $inner) { (my $rest = $inner) =~ s/""//g; undef $inner if index($rest, '"') >= 0 }
        _err(qq{$what $name: a quoted name must start and end with a double quote, with "" for a double quote inside})
            unless defined $inner;
        _err("$what $name: a quoted name must not be empty") unless length $inner;
    }
    elsif (index($t, '"') >= 0) {
        _err(qq{$what $name: a plain name must not hold a double quote; write the name in double quotes, with "" for a double quote inside});
    }
    elsif (index($t, '.') >= 0) {
        _err("$what $name: a plain name must not hold a '.'; give the schema in the option schema, "
           . "or write the name in double quotes when the '.' is part of it");
    }
    return $fold->($t);
}

sub _ident   { (my $q = $_[0]) =~ s/"/""/g; return qq{"$q"} }
sub _literal { (my $q = $_[0]) =~ s/'/''/g; return "'$q'" }

# undef, or [[name, TYPE or undef], ...] from names and [name, type] pairs.
sub _parse_columns {
    my ($columns) = @_;
    return undef unless defined $columns;
    _err('columns must be a list of names or [name, type] pairs') unless ref $columns eq 'ARRAY';
    my (@out, %seen);
    for my $item (@$columns) {
        my ($name, $type);
        if (defined $item && !ref $item) { ($name, $type) = ($item, undef) }
        elsif (ref $item eq 'ARRAY' && @$item == 2 && (!defined $item->[1] || !ref $item->[1])) { ($name, $type) = @$item }
        else { _err('columns: an item is not a name or a [name, type] pair') }
        _check_name('a column name', $name);
        if (defined $type) {
            $type = join ' ', split ' ', $type;
            _err("columns: '$type' is not a column type such as INTEGER, NUMERIC(12,2) or NVARCHAR(40)")
                unless $type =~ $SQL_TYPE_RE;
            $type = uc $type;
        }
        _err("columns: the column $name is given twice") if $seen{$name}++;
        push @out, [$name, $type];
    }
    _err('columns must not be empty') unless @out;
    return \@out;
}

# ---- value kinds -----------------------------------------------------------------

# A Perl value that holds a number and no string form (B flags), as JSON::PP
# reads it.
# A number that was also used as a string ("$n") has a string form too.
# Perl 5.36 and later keep how the value was made (builtin::created_as_number),
# so such a value still loads as a number. An older Perl cannot tell it from
# a string that was used as a number, so it loads as text there; give
# { type => 'integer', value => $n } or 0 + $n (README, "Bulk load").
our $CREATED_AS_NUMBER = defined &builtin::created_as_number ? \&builtin::created_as_number : undef;
sub _number_flags {
    my $f = B::svref_2object(\$_[0])->FLAGS;
    if ($f & B::SVp_POK) {
        no warnings;
        return (0, 0) unless $CREATED_AS_NUMBER && $CREATED_AS_NUMBER->($_[0]);
    }
    return (($f & B::SVp_IOK) ? 1 : 0, ($f & B::SVp_NOK) ? 1 : 0);
}

my %BOOL_CLASSES = map { $_ => 1 } qw(JSON::PP::Boolean Types::Serialiser::Boolean boolean);

# The kind of a Perl value (bulk-load.json value_kinds), or undef for undef.
# The only list of types in this module:
#   undef                                   NULL
#   a JSON::PP boolean (JSON::PP::true)     boolean
#   Math::BigInt                            integer
#   Math::BigFloat                          decimal
#   Time::Piece, DateTime                   timestamp
#   a number (a value made as a number)     integer (integral IV) or float
#   a string                                text
#   { type => KIND, value => V }            KIND, for every kind (bytes,
#                                           date, time, decimal text, ...)
# Any other reference is an error.
sub value_kind {
    my ($v) = @_;
    return undef unless defined $v;
    if (my $class = Scalar::Util::blessed($v)) {
        return 'boolean' if $BOOL_CLASSES{$class};
        return 'integer' if $v->isa('Math::BigInt');
        return 'decimal' if $v->isa('Math::BigFloat');
        return 'timestamp' if $v->isa('Time::Piece') || $v->isa('DateTime');
        die "a $class value cannot load\n";
    }
    if (ref $v eq 'HASH') {
        my @k = sort keys %$v;
        die "a hash value must be { type => KIND, value => V }\n" unless "@k" eq 'type value';
        die "the type '" . ($v->{type} // 'undef') . "' is not a kind (" . join(', ', sort keys %KINDS) . ")\n"
            unless defined $v->{type} && $KINDS{ $v->{type} };
        return defined $v->{value} ? $v->{type} : undef;
    }
    die 'a ' . ref($v) . " reference cannot load\n" if ref $v;
    my ($iok, $nok) = _number_flags($v);
    return 'integer' if $iok && !$nok;
    return 'integer' if $iok && $nok && $v == int $v && abs($v) < 9.2e18;
    return 'float' if $nok;
    return 'text';
}

# The value of a { type, value } hash, or the value itself.
sub _plain { return ref $_[0] eq 'HASH' && !Scalar::Util::blessed($_[0]) ? $_[0]{value} : $_[0] }

my $DATE_RE = qr/\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/;
my $TIME_RE = qr/\A([0-9]{2}):([0-9]{2}):([0-9]{2})(?:\.([0-9]{1,6}))?\z/;

sub _valid_date {
    my ($y, $m, $d) = $_[0] =~ $DATE_RE or return 0;
    return 0 if $m < 1 || $m > 12 || $d < 1 || $y < 1;
    my $leap = ($y % 4 == 0 && $y % 100 != 0) || $y % 400 == 0;
    my $max = (31, $leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)[$m - 1];
    return $d <= $max ? 1 : 0;
}
sub _valid_time {
    my ($h, $mi, $s) = $_[0] =~ $TIME_RE or return 0;
    return $h < 24 && $mi < 60 && $s < 60 ? 1 : 0;
}
sub _valid_timestamp {
    my ($d, $t) = split / /, $_[0], 2;
    return defined $t && $_[0] =~ /\A[0-9-]+ [0-9:.]+\z/ && _valid_date($d) && _valid_time($t) ? 1 : 0;
}

# The checks after a text_rules pattern matches: the value must also
# convert to its kind ("2024-13-45" is text).
my %TEXT_CHECK = (
    integer   => sub { $_[0] =~ /\A[+-]?[0-9]+\z/ },
    decimal   => sub { $_[0] =~ /\A[+-]?[0-9]+(?:\.[0-9]+)?\z/ },
    float     => sub { $_[0] =~ /\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/ },
    boolean   => sub { $_[0] eq '1' || $_[0] eq '0' },
    date      => \&_valid_date,
    timestamp => \&_valid_timestamp,
    time      => \&_valid_time,
    text      => sub { 1 },
);

# Positional digits of a decimal text in exponent form ('1e-07' ->
# '0.0000001'). The input is the text of a finite double.
sub _positional {
    my ($t) = @_;
    return $t unless $t =~ /\A([+-]?)([0-9]+)(?:\.([0-9]*))?[eE]([+-]?[0-9]+)\z/;
    my ($sign, $int, $frac, $exp) = ($1, $2, $3 // '', $4);
    my $digits = $int . $frac;
    my $point = length($int) + $exp;
    my $out;
    if ($point <= 0)                 { $out = '0.' . ('0' x -$point) . $digits }
    elsif ($point >= length $digits) { $out = $digits . ('0' x ($point - length $digits)) }
    else                             { $out = substr($digits, 0, $point) . '.' . substr($digits, $point) }
    $out =~ s/\A0+(?=[0-9])//;
    $out =~ s/(\.[0-9]*?)0+\z/$1/ if index($out, '.') >= 0;
    $out =~ s/\.\z//;
    return ($sign eq '-' ? '-' : '') . $out;
}

# The text form of a Perl value of $kind, or the bytes for the kind bytes.
# die with a reason (no value in it) when the value cannot load.
sub _value_text {
    my ($value, $kind, $float_form) = @_;
    my $v = _plain($value);
    if ($kind eq 'boolean') {
        if (Scalar::Util::blessed($v)) { return $v ? '1' : '0' }
        my $t = "$v";
        return $t if $t eq '1' || $t eq '0';
        die "a boolean value must be 1 or 0, true or false\n" unless $t =~ /\A(?:true|false)\z/i;
        return lc $t eq 'true' ? '1' : '0';
    }
    if ($kind eq 'integer') {
        return $v->bstr if Scalar::Util::blessed($v);
        my $t = "$v";
        die "the value is not an integer\n" unless $t =~ /\A[+-]?[0-9]+\z/;
        return Math::BigInt->new($t)->bstr;
    }
    if ($kind eq 'decimal') {
        if (Scalar::Util::blessed($v)) {
            die "a NaN or infinite decimal cannot load\n" if $v->is_nan || $v->is_inf;
            return $v->bstr;
        }
        my $t = "$v";
        die "the value is not a decimal in positional digits\n" unless $TEXT_CHECK{decimal}->($t);
        return $t;
    }
    if ($kind eq 'float') {
        # VALUE CHECK FOR EVERY KIND (review of PR #1120): a value made as
        # a number converts as it is. Any other value (a string, a
        # { type => 'float' } text, an object) is checked as text first:
        # Perl reads '1,5' as 1 and '12abc' as 12 and prints the value in a
        # warning, so the check runs before the conversion.
        my ($iok, $nok) = ref $v ? (0, 0) : _number_flags($v);
        my $f;
        if ($iok || $nok) { $f = 0 + $v }
        else {
            my $t = "$v";
            die "the value is not a float number\n"
                unless $TEXT_CHECK{float}->($t) || $t =~ /\A[+-]?(?:inf|infinity|nan)\z/i;
            no warnings 'numeric';
            $f = 0 + $t;
        }
        my $nonfinite = $f != $f || $f == 9**9**9 || $f == -9**9**9;
        if ($float_form eq 'positional') {
            die "NaN or infinity cannot load into a NUMERIC column\n" if $nonfinite;
            return _positional(Smart::Wire::Client::_fmt_double($f));
        }
        return $f != $f ? 'nan' : $f > 0 ? 'inf' : '-inf' if $nonfinite;
        return Smart::Wire::Client::_fmt_double($f);
    }
    if ($kind eq 'timestamp') {
        if (Scalar::Util::blessed($v) && $v->isa('DateTime')) {
            die "a DateTime with a time zone: NPS TIMESTAMP has none; give a floating DateTime\n"
                unless $v->time_zone->is_floating;
            die "a timestamp with nanoseconds: NPS keeps microseconds\n" if $v->nanosecond % 1000;
            my $t = $v->ymd('-') . ' ' . $v->hms(':');
            $t .= sprintf('.%06d', $v->nanosecond / 1000) if $v->nanosecond;
            return $t;
        }
        return $v->strftime('%Y-%m-%d %H:%M:%S') if Scalar::Util::blessed($v) && $v->isa('Time::Piece');
        my $t = "$v";
        die "the value is not a timestamp YYYY-MM-DD HH:MM:SS[.ffffff] (a time zone and nanoseconds are refused)\n"
            unless _valid_timestamp($t);
        return $t;
    }
    if ($kind eq 'date') {
        my $t = "$v";
        die "the value is not a date YYYY-MM-DD\n" unless _valid_date($t);
        return $t;
    }
    if ($kind eq 'time') {
        my $t = "$v";
        die "the value is not a time HH:MM:SS[.ffffff] (a time zone is refused)\n" unless _valid_time($t);
        return $t;
    }
    if ($kind eq 'bytes') {
        my $b = "$v";
        die "bytes must be octets, not wide characters\n" if utf8::is_utf8($b) && !utf8::downgrade($b, 1);
        return \$b;    # a reference marks bytes for the writer
    }
    return "$v";
}

# ---- columns ---------------------------------------------------------------------

# One loaded column: its name, its SQL type, how its values are written, and
# (for a new column) the statistics of its values.
sub _col {
    my ($name, $type) = @_;
    return { name => $name, key => $name, type => $type, kinds => {}, min => undef, max => undef,
             int_digits => 0, scale => 0, max_chars => 0, max_bytes => 0 };
}

# Collect the kind and the statistics of one value (pass 1).
sub _observe {
    my ($col, $kind, $text, $csv_text) = @_;
    $col->{kinds}{$kind} = 1;
    if (defined $csv_text) {
        # load_csv: a conflict of kinds makes the column text, so the length
        # of every value counts.
        my $n = length $csv_text;
        $col->{max_chars} = $n if $n > $col->{max_chars};
    }
    if ($kind eq 'integer') {
        my $b = Math::BigInt->new($text);
        $col->{min} = $b if !defined $col->{min} || $b < $col->{min};
        $col->{max} = $b if !defined $col->{max} || $b > $col->{max};
        (my $digits = $b->copy->babs->bstr) =~ s/\A0+(?=[0-9])//;
        $col->{int_digits} = length $digits if length $digits > $col->{int_digits};
    }
    elsif ($kind eq 'decimal') {
        my ($whole, $frac) = split /\./, ($text =~ s/\A[+-]//r), 2;
        $whole =~ s/\A0+//;
        $frac //= '';
        $col->{int_digits} = length $whole if length $whole > $col->{int_digits};
        $col->{scale} = length $frac if length $frac > $col->{scale};
    }
    elsif ($kind eq 'text') {
        $col->{max_chars} = length $text if length $text > $col->{max_chars};
    }
    elsif ($kind eq 'bytes') {
        $col->{max_bytes} = length $$text if length $$text > $col->{max_bytes};
    }
}

sub _stats {
    my ($col) = @_;
    my $p = $col->{int_digits} + $col->{scale};
    return { min_value => $col->{min}, max_value => $col->{max}, precision => $p < 1 ? 1 : $p,
             scale => $col->{scale}, max_chars => $col->{max_chars} < 1 ? 1 : $col->{max_chars},
             max_bytes => $col->{max_bytes} < 1 ? 1 : $col->{max_bytes} };
}

# The write rules of the column type (column_encodings, float_text_rules,
# value_refusals).
sub _bind_rules {
    my ($col, $doc, $version) = @_;
    my $t = uc $col->{type};
    $col->{encoding} = _first_match($doc->{column_encodings}, $version, 'format_type_pattern', $t, 'column_encodings')->{encoding};
    $col->{float_form} = _first_match($doc->{float_text_rules}, $version, 'format_type_pattern', $t, 'float_text_rules')->{form};
    $col->{refusals} = [ map { [ $_->{ignore_case} ? qr/\A(?si:$_->{text_pattern})\z/ : qr/\A(?s:$_->{text_pattern})\z/, $_->{reason} ] }
                         grep { $t =~ /\A(?s:$_->{format_type_pattern})/ } _active($doc->{value_refusals}, $version) ];
}

sub _merge_kind {
    my ($doc, $version, $col, $conflict, $label) = @_;
    my @kinds = sort keys %{ $col->{kinds} };
    return $doc->{null_kind} unless @kinds;
    my $kind = shift @kinds;
    for my $other (@kinds) {
        my $merged;
        for my $row (_active($doc->{kind_merge}, $version)) {
            my %k = map { $_ => 1 } @{ $row->{kinds} };
            if (keys %k == 2 && $k{$kind} && $k{$other}) { $merged = $row->{result}; last }
        }
        unless (defined $merged) {
            _err("$label: column $col->{name} holds $kind and $other values; give its type in columns")
                unless defined $conflict;
            return $conflict;
        }
        $kind = $merged;
    }
    return $kind;
}

sub _type_for {
    my ($doc, $version, $col, $kind, $label) = @_;
    my $stats = _stats($col);
    ROW: for my $row (_active($doc->{type_rules}, $version)) {
        next unless $row->{kind} eq $kind;
        for my $lim (@{ $row->{limits} }) {
            my $v = $stats->{ $lim->{stat} };
            next ROW unless defined $v;
            next ROW if exists $lim->{min} && $v < $lim->{min};
            next ROW if exists $lim->{max} && $v > $lim->{max};
        }
        my $t = $row->{template};
        $t =~ s{\{([a-z_]+)\}}{ exists $stats->{$1} ? "$stats->{$1}" : _rules("type_rules: unknown placeholder {$1}") }ge;
        return $t;
    }
    # The text names the sizes of the values, never min_value or max_value:
    # those are field values (review of Node #1114 and .NET #1122).
    my %size = (integer => [qw(precision)], decimal => [qw(precision scale)], text => [qw(max_chars)], bytes => [qw(max_bytes)]);
    my $sizes = join ', ', map { "$_ $stats->{$_}" } @{ $size{$kind} // [] };
    _err("$label: no type rule of bulk-load.json fits the $kind values of column $col->{name}"
         . (length $sizes ? " ($sizes)" : '') . '; give its type in columns', kind => 'rules');
}

# ---- the writer ------------------------------------------------------------------

# Escapes and encodes the fields of one record (escape_rules).
sub _writer {
    my ($rules) = @_;
    my $chars = join '', map { quotemeta } @{ $rules->{escaped_characters} };
    my $esc = $rules->{escape};
    return { null => $rules->{null_marker}, delim => $rules->{delimiter}, end => $rules->{record_end},
             re => qr/([$chars])/, esc => $esc, refused => $rules->{refused_characters} };
}

# The bytes of one field. $v is undef, a text, or a reference to bytes.
# die with a reason (no value in it) when the value cannot load.
sub _field {
    my ($w, $col, $v) = @_;
    return $w->{null} unless defined $v;
    my $esc = $w->{esc};
    if (!defined $ENCODINGS{ $col->{encoding} }) {    # binary
        die "the column type $col->{type} takes bytes, not text\n" unless ref $v;
        my $b = $$v;
        for my $c (@{ $w->{refused} }) {
            die sprintf("the byte 0x%02X cannot load (the server refuses it)\n", ord $c) if index($b, $c) >= 0;
        }
        $b =~ s/$w->{re}/$esc$1/g;
        return $b;
    }
    die "bytes cannot load into the column type $col->{type}\n" if ref $v;
    for my $c (@{ $w->{refused} }) {
        die sprintf("the character U+%04X cannot load (the server refuses it)\n", ord $c) if index($v, $c) >= 0;
    }
    for my $r (@{ $col->{refusals} }) {
        die "the value cannot load into $col->{type}: $r->[1]\n" if $v =~ $r->[0];
    }
    (my $t = $v) =~ s/$w->{re}/$esc$1/g;
    my $enc = $ENCODINGS{ $col->{encoding} };
    my $out = eval { Encode::encode($enc, $t, Encode::FB_CROAK() | Encode::LEAVE_SRC()) };
    return $out if defined $out;
    # Never replace a character: the caller must see the value. The text
    # names the code point and its place in the value, not the value
    # (contract 7.5 rule 8, as the Python reference).
    my ($pos, $bad) = (0, '');
    for my $ch (split //, $v) {
        $pos++;
        $bad = $ch, last unless defined eval { Encode::encode($enc, $ch, Encode::FB_CROAK() | Encode::LEAVE_SRC()) };
    }
    die sprintf("%s cannot hold the character U+%04X at character %d of the value\n", uc($col->{encoding}), ord $bad, $pos);
}

# ---- CSV reader ------------------------------------------------------------------

# True when $b (1 to 3 bytes) is the start of a UTF-8 sequence that more
# bytes can complete.
sub _utf8_prefix {
    my ($b) = @_;
    my $lead = ord $b;
    my $need = $lead >= 0xC2 && $lead <= 0xDF ? 2 : $lead >= 0xE0 && $lead <= 0xEF ? 3
             : $lead >= 0xF0 && $lead <= 0xF4 ? 4 : 0;
    return 0 unless $need && length $b < $need;
    return $b =~ /\A.[\x80-\xbf]*\z/s ? 1 : 0;
}

# An iterator over the records of a CSV file (csv_rules). Each call gives
# ($line, [fields]) or an empty list at the end. A field is undef for an
# empty field that csv_rules reads as NULL. The file is read in blocks, so
# memory stays flat for any file size.
sub _csv_reader {
    my ($path, $delim, $quote, $rules) = @_;
    open my $fh, '<:raw', $path
        or _err("load_csv: cannot open the file: $!", kind => 'operational');
    my @ends = sort { length $b <=> length $a } @{ $rules->{record_ends} };
    my $end_re = join '|', map { quotemeta } @ends;
    my $has_cr = grep { $_ eq "\r" } @ends;
    my $unq_empty = $rules->{unquoted_empty} eq 'null' ? undef : '';
    my $q_empty   = $rules->{quoted_empty} eq 'null' ? undef : '';
    my ($raw, $buf, $eof, $line_no, $first) = ('', '', 0, 0, 1);
    my $more = sub {    # read and decode the next block into $buf; false at the end
        return 0 if $eof;
        my $got = read($fh, my $chunk, 1 << 16);
        _err("load_csv: cannot read the file: $!", kind => 'operational') unless defined $got;
        if (!$got) {
            $eof = 1;
            _err("load_csv: the file ends inside a UTF-8 sequence", kind => 'data') if length $raw;
            return 0;
        }
        $raw .= $chunk;
        my $text = Encode::decode('UTF-8', $raw, Encode::FB_QUIET());
        # FB_QUIET stops at a bad byte and leaves the rest in $raw. Only the
        # start of a sequence that the next block completes may stay.
        _err('load_csv: line ' . ($line_no + 1 + (($buf . $text) =~ tr/\n//)) . ' of the file is not UTF-8',
             kind => 'data') if length $raw && !_utf8_prefix($raw);
        if ($first) { $text =~ s/\A\x{feff}// if $rules->{strip_bom}; $first = 0 }
        $buf .= $text;
        return 1;
    };
    # The next physical line and its end ('' at the end of the file).
    my $next_line = sub {
        while (1) {
            if ($buf =~ /\A(.*?)($end_re)/s) {
                my ($l, $e) = ($1, $2);
                # A CR at the end of the buffer can be the start of CR LF.
                if ($has_cr && $e eq "\r" && length($l) + 1 == length $buf && !$eof) { $more->() and next }
                substr($buf, 0, length($l) + length($e), '');
                $line_no++;
                return ($l, $e);
            }
            next if $more->();
            return () unless length $buf;
            my $l = $buf;
            $buf = '';
            $line_no++;
            return ($l, '');
        }
    };
    return sub {
        my (@fields, $field, $quoted, $after, $rec_line);
        while (1) {
            my ($l, $e) = $next_line->();
            if (!defined $l) {
                _err("load_csv: the quoted field that starts on line $rec_line has no closing quote", kind => 'data')
                    if $quoted;
                return () unless @fields || defined $field;
                push @fields, $after ? $field : (length($field // '') ? $field : $unq_empty);
                return ($rec_line, \@fields);
            }
            if (!$quoted && !@fields && !defined $field) {
                $rec_line = $line_no;
                next if $rules->{skip_empty_lines} && $l eq '';
                if (!defined $quote || index($l, $quote) < 0) {
                    # The fast path: a record on one line with no quote.
                    return ($rec_line, [ map { length $_ ? $_ : $unq_empty } split /\Q$delim\E/, $l, -1 ]);
                }
            }
            # The full path: one character at a time.
            for my $ch (split //, $l) {
                if ($quoted) {
                    if ($ch eq $quote) { $quoted = 0; $after = 1 } else { $field .= $ch }
                    next;
                }
                if ($after && $ch eq $quote) { $field .= $ch; $quoted = 1; $after = 0; next }    # "" inside
                if ($ch eq $delim) {
                    push @fields, $after ? ($field eq '' ? $q_empty : $field) : (length($field // '') ? $field : $unq_empty);
                    ($field, $after) = (undef, 0);
                    next;
                }
                _err("load_csv: line $line_no: a character follows a closing quote", kind => 'data') if $after;
                if (!defined $field && $ch eq $quote) { $field = ''; $quoted = 1; next }
                $field .= $ch;
            }
            if ($quoted) { $field .= $e; next }    # a record end inside a quoted field is data
            push @fields, $after ? ($field eq '' ? $q_empty : $field) : (length($field // '') ? $field : $unq_empty);
            return ($rec_line, \@fields);
        }
    };
}

# ---- the load --------------------------------------------------------------------

sub _check_common {
    my ($table, %o) = @_;
    _check_name('table', $table);
    _check_name('schema', $o{schema}) if defined $o{schema};
    my $create = $o{create} // 'if_missing';
    _err("create must be if_missing or never") unless !ref $create && $CREATE{$create};
    my $me = $o{max_errors} // 0;
    _err('max_errors must be an integer of 0 or more') unless !ref $me && $me =~ /\A[0-9]+\z/ && $me < 2**53;
    return ($create, 0 + $me);
}

# (schema, [[name, FORMAT_TYPE], ...] or undef when the table does not exist).
sub _resolve {
    my ($c, $doc, $version, $table, $schema, $label) = @_;
    if (!defined $schema) {
        my $res = $c->query(_statement($doc, 'current_schema', $version, {}));
        my $v = $res && $res->{rows} && $res->{rows}[0] ? $res->{rows}[0][0] : undef;
        _err("$label: the server gave no current schema", kind => 'operational') unless defined $v && length $v;
        $schema = $v;
    }
    my $rows = eval { Smart::Wire::Catalog::query($c, 'columns', schema => $schema, relation => $table) };
    if (!$rows) {
        my $e = $@;
        return ($schema, undef) if Scalar::Util::blessed($e) && $e->isa('Smart::Wire::Catalog::Error') && $e->not_found;
        die $e;
    }
    my $kind = $rows->[0]{relation_type} // '';
    _err("$label: $schema.$table is a $kind, not a table")
        unless grep { $_ eq $kind } @{ $doc->{target_relation_types} };
    return ($schema, [ map { [$_->{attname}, uc $_->{format_type}] } @$rows ]);
}

# The column list in load order. $names is undef when only the table or
# 'columns' can give them.
sub _plan {
    my ($label, $names, $given, $existing, $schema, $table) = @_;
    my %given_type = $given ? map { $_->[0] => $_->[1] } @$given : ();
    $names = [ map { $_->[0] } @$given ] if $given;
    # Review of PR #1110 (N3): two names that are one column must never
    # reach the server. Same check for a new and an existing table, before
    # any temporary file exists.
    my %seen;
    for my $n (@{ $names // [] }) {
        _err("$label: the column $n is given twice") if $seen{$n}++;
    }
    if ($existing) {
        my %type = map { $_->[0] => $_->[1] } @$existing;
        $names //= [ map { $_->[0] } @$existing ];
        my @cols;
        for my $n (@$names) {
            _err("$label: $schema.$table has no column " . _ident($n) . ' (a plain name folds to the case '
               . 'of the server; the columns are ' . join(', ', map { $_->[0] } @$existing) . ')')
                unless exists $type{$n};
            # The type of the table decides, also when columns gives one.
            push @cols, _col($n, $type{$n});
        }
        return \@cols;
    }
    _err("$label: $schema.$table does not exist, and the rows give no column names: pass columns")
        unless $names;
    return [ map { _col($_, $given_type{$_}) } @$names ];
}

# The bad rows that the server logged in the .nzlog of the load ("Found bad
# records"): row is the 1-based record of the file.
sub _bad_rows {
    my ($log, $cols, $line_of) = @_;
    return [] unless defined $log && length $log;
    my $text = Encode::decode('UTF-8', $log, Encode::FB_DEFAULT());
    my @bad;
    for my $l (split /\r?\n/, $text) {
        my ($row, $colno, $type, $reason) = $l =~ $BAD_RE or next;
        # SERVER REASON CLASS v2 (review of PR #1120): the column name and
        # type come from the driver's own columns, never from the log text,
        # which can quote the field. Only 'reason' holds server text.
        my $col = $colno >= 1 && $colno <= @$cols ? $cols->[$colno - 1] : undef;
        my %b = (row => 0 + $row, column => ($col ? $col->{name} : 0 + $colno),
                 type => ($col ? $col->{type} : undef), reason => $reason =~ s/\s+\z//r);
        $b{line} = $line_of->($row) if $line_of;
        push @bad, \%b;
    }
    return \@bad;
}

# LOG PRIVACY: row, line, column and type only; the server reason (it can
# quote the field) stays in bad_rows.
sub _describe_bad {
    my ($bad) = @_;
    my @shown = map { "row $_->{row}" . (defined $_->{line} ? " line $_->{line}" : '')
                    . " (column $_->{column}" . (defined $_->{type} ? ", $_->{type}" : '') . ')' } @$bad[0 .. ($#$bad < 9 ? $#$bad : 9)];
    my $s = join '; ', @shown;
    $s .= '; and ' . (@$bad - 10) . ' more' if @$bad > 10;
    return length $s ? "$s (the server reasons are in bad_rows)" : '';
}

# The end of an error text that tells where the rows of a failed load are.
# With a caller transaction the INSERT already ran in it (review of PR
# #1110, N4): the text names rollback(), never "nothing is loaded".
sub _kept { $_[0] ? '; the load is rolled back' : '; the INSERT ran in your open transaction: call rollback()' }

# A table that the helper created in the caller's transaction must not stay
# after a failed load.
sub _drop_created {
    my ($c, $sql, $qualified, $label) = @_;
    return unless $c->{s};    # the server rolls back the transaction of a closed session
    if ($c->transaction_status eq 'failed') {
        _warn("$label: the load failed and the transaction is aborted; rollback() removes the table "
            . "$qualified that the load created (it cannot commit)");
        return;
    }
    return unless $c->transaction_status eq 'active';
    eval { $c->query($sql); 1 }
        or _warn("$label: DROP TABLE $qualified after the failed load failed: "
               . Smart::Wire::Client::_strip_at("$@") . '; rollback() removes it');
}

# The client and the DBI handle (or undef) of the first argument.
sub _conn {
    my ($conn) = @_;
    my $c = Smart::Wire::Catalog::_client($conn);
    my $dbh = Scalar::Util::blessed($conn) && $conn->isa('DBI::db') ? $conn : undef;
    return ($c, $dbh);
}

# The private work directory (mode 0700), inside the real path of
# local_data_dir when it is set, so that the containment rules hold; else
# in the temporary directory of the system. No Windows verbatim prefix.
sub _work_dir {
    my ($c, $label) = @_;
    my $base;
    if (defined $c->{local_data_dir} && length $c->{local_data_dir}) {
        $base = Smart::Wire::Client::_load_norm_path($c->{local_data_dir})
            // _err("$label: local_data_dir cannot be resolved", kind => 'operational');
    }
    my $dir = eval { File::Temp::tempdir('smartwire-load-XXXXXXXXXX', defined $base ? (DIR => $base) : (TMPDIR => 1)) };
    _err("$label: cannot create the temporary directory: " . Smart::Wire::Client::_strip_at("$@"), kind => 'operational')
        unless defined $dir;
    chmod 0700, $dir;
    my $real = Smart::Wire::Client::_load_norm_path($dir);
    unless (defined $real) { rmdir $dir; _err("$label: cannot resolve the temporary directory", kind => 'operational') }
    return $real;
}

sub _remove_work {
    my ($work, $label) = @_;
    File::Path::remove_tree($work, { error => \my $errs, safe => 0 });
    if (($errs && @$errs) || -e $work) {
        my $why = join '; ', map { my ($k, $v) = %$_; $v } @{ $errs // [] };
        _warn("$label: cannot remove the temporary directory $work" . (length $why ? ": $why" : ''));
    }
}

sub _load {
    my ($conn, $label, $table, %a) = @_;
    my ($c, $dbh) = _conn($conn);
    my $doc = document();
    my $version = Smart::Wire::Catalog::server_version($c);
    # Owner rule (review of PR #1110): names follow the SQL identifier
    # rules. Every name is resolved before any statement of the load. The
    # fold is the one of the catalog (contract 5.1: one source for the rule).
    my $cat = Smart::Wire::Catalog::document();
    my $case;
    my $fold = sub {
        my ($n) = @_;
        $case = Smart::Wire::Catalog::identifier_case($c) if !defined $case && substr($n, 0, 1) ne '"';
        return Smart::Wire::Catalog::fold_name($cat, $case, $n);
    };
    $table = _resolve_name('table', $table, $fold);
    my $schema = defined $a{schema} ? _resolve_name('schema', $a{schema}, $fold) : undef;
    my %given_by;
    my $column = sub {
        my ($n) = @_;
        my $r = _resolve_name('a column name', $n, $fold);
        _err("$label: the column names $given_by{$r} and $n are the same name " . _ident($r))
            if exists $given_by{$r} && $given_by{$r} ne $n;
        $given_by{$r} = $n;
        return $r;
    };
    my $given = $a{given} ? [ map { [ $column->($_->[0]), $_->[1] ] } @{ $a{given} } ] : undef;
    my $names = !$given && $a{names} ? [ map { $column->($_) } @{ $a{names} } ] : undef;
    my ($existing);
    ($schema, $existing) = _resolve($c, $doc, $version, $table, $schema, $label);
    _err("$label: the table $schema.$table does not exist and create is never", kind => 'operational', sqlstate => '42P01')
        if !$existing && $a{create} eq 'never';
    my $cols = _plan($label, $names, $given, $existing, $schema, $table);
    $_->{key} = $given_by{ $_->{name} } // $_->{name} for @$cols;
    my $qualified = _ident($schema) . '.' . _ident($table);
    my $create_sql;
    if (!$existing) {
        if (grep { !defined $_->{type} } @$cols) {
            # Every value of the file or of the rows, never a sample.
            my $seen = $a{pass1}->($cols);
            for my $col (grep { !defined $_->{type} } @$cols) {
                # Review of PR #1110 (N5): the load has no row, so no rule can
                # choose the type.
                _err("$label: the load has no row, so column $col->{name} has no value to take its type "
                   . "from; give its type in columns, for example ['$col->{key}', 'INTEGER']") unless $seen;
                my $kind = _merge_kind($doc, $version, $col, $a{conflict_kind}, $label);
                $col->{type} = _type_for($doc, $version, $col, $kind, $label);
            }
        }
        $create_sql = _statement($doc, 'create_table', $version,
            { table => $qualified, columns => join(', ', map { _ident($_->{name}) . " $_->{type}" } @$cols) });
    }
    _bind_rules($_, $doc, $version) for @$cols;
    my $w = _writer($doc->{escape_rules});

    my $work = _work_dir($c, $label);
    my $result;
    my $ok = eval {
        my $data = File::Spec->catfile($work, 'rows.txt');
        my $nofollow = Smart::Wire::Client->_ext_nofollow_flag;
        sysopen(my $out, $data, O_WRONLY | O_CREAT | O_EXCL | $nofollow, 0600)
            or _err("$label: cannot create the data file: $!", kind => 'operational');
        binmode $out;
        my $sent = $a{pass2}->($cols, $w, $out);
        close $out or _err("$label: cannot write the data file: $!", kind => 'operational');
        $result = _execute($c, $dbh, $doc, $version, $label, $qualified, $cols, $create_sql, $data, $work,
                           $sent, $a{max_errors}, $a{line_of});
        1;
    };
    my $err = $@;
    # After _execute the statement has ended (the driver drains to 'Z' after
    # a cancel or a timeout), so the server writes nothing more here.
    _remove_work($work, $label);
    die $err unless $ok;
    return $result;
}

sub _execute {
    my ($c, $dbh, $doc, $version, $label, $qualified, $cols, $create_sql, $data, $work, $sent, $max_errors, $line_of) = @_;
    my $data_sql = Smart::Wire::Client::_load_norm_path($data);
    my %fill = (maxerrors => $max_errors + 1, logdir => _literal($work));
    my (%seen_opt, @opts);
    for my $r (_active($doc->{using_options}, $version)) {
        next if $seen_opt{ $r->{option} }++;
        push @opts, "$r->{option} " . _fill($r->{value}, \%fill, 'using_options');
    }
    my $insert_sql = _statement($doc, 'insert', $version, {
        table => $qualified,
        target_columns => join(', ', map { _ident($_->{name}) } @$cols),
        file => _literal($data_sql),
        external_columns => join(', ', map { _ident($_->{name}) . " $_->{type}" } @$cols),
        options => join(' ', @opts),
    });
    # With no open transaction the helper owns one for CREATE TABLE and the
    # INSERT: a failure leaves neither a table nor rows. In the caller's
    # transaction (an open one, DBI AutoCommit off, a transaction() block)
    # it never commits.
    my $caller_tx = $c->transaction_status ne 'idle' || $c->{tx_block}
                 || ($dbh && !$dbh->FETCH('AutoCommit'));
    my $own_tx = !$caller_tx;
    my $created = 0;
    my ($inserted, $bad) = (0, []);
    my $body = sub {
        if ($create_sql) { $c->query($create_sql); $created = 1 }
        return if $sent == 0;
        $c->_load_expect($data, $work);
        my $r = eval { $c->query($insert_sql); 1 };
        my $ierr = $@;
        my $x = $c->_load_expect_end;
        _warn("$label: the server log of the load is larger than the driver keeps; bad_rows is not complete")
            if $x->{nzlog_cut};
        $bad = _bad_rows($x->{nzlog}, $cols, $line_of);
        if (!$r) {
            # MAXERRORS is max_errors + 1, so only more logged bad rows than
            # max_errors identify the MAXERRORS failure (review of Rust
            # #1118). Any other server error (a cancel, a disk full) keeps
            # its own text and SQLSTATE; the logged rows go with it.
            my $state = Scalar::Util::blessed($ierr) && $ierr->can('sqlstate') ? $ierr->sqlstate : undef;
            if (@$bad > $max_errors) {
                die Smart::Wire::Load::BadRowsError->new(
                    "$label: the server refused " . scalar(@$bad) . " of $sent rows, and max_errors is $max_errors, "
                  . 'so nothing is loaded: ' . _describe_bad($bad) . _kept($own_tx),
                    kind => 'bad_rows', bad_rows => $bad, sent => $sent, sqlstate => $state, cause => $ierr);
            }
            if (Scalar::Util::blessed($ierr) && Scalar::Util::reftype($ierr) eq 'HASH') {
                $ierr->{bad_rows} = $bad;
                die $ierr;
            }
            die Smart::Wire::Load::Error->new(Smart::Wire::Client::_strip_at("$ierr") . _kept($own_tx), kind => 'operational',
                                              bad_rows => $bad, sent => $sent);
        }
        # FAILED LOAD IN CALLER TX: from here the server's INSERT succeeded.
        # When the driver refuses the result, the rows sit in the caller's
        # transaction. Text that says "call rollback()" is not enough: a
        # COMMIT would keep rows that the caller was told failed. So the
        # transaction is marked failed, and only ROLLBACK may follow.
        my $fail_tx = sub { $c->{tx_failed} = 1 if !$own_tx && $c->{in_tx} };
        # A count from a file that the driver did not send is no proof of a load.
        unless ($x->{served}) {
            $fail_tx->();
            _err("$label: the server did not read the client file of the load" . _kept($own_tx), kind => 'operational');
        }
        my $tag = $c->status_message // '';
        my ($n) = $tag =~ $TAG_RE;
        unless (defined $n) {
            $fail_tx->();
            _err("$label: the INSERT gave the command tag '$tag', not 'INSERT 0 <rows>'" . _kept($own_tx), kind => 'operational');
        }
        if ($n > $sent) {
            $fail_tx->();
            _err("$label: the server inserted $n rows, but $sent were sent" . _kept($own_tx), kind => 'operational');
        }
        $inserted = 0 + $n;
        if ($sent - $inserted > $max_errors) {
            $fail_tx->();
            # MAXERRORS should have failed the statement; a load never drops
            # a row in silence.
            die Smart::Wire::Load::BadRowsError->new(
                "$label: the server inserted $inserted of $sent rows, and max_errors is $max_errors: "
              . (_describe_bad($bad) || 'no bad row is logged') . _kept($own_tx),
                kind => 'bad_rows', bad_rows => $bad, sent => $sent);
        }
    };
    my $ok;
    if ($own_tx) {
        # transaction(): its own COMMIT and ROLLBACK never pass the guard
        # that refuses COMMIT text inside a block (TRANSACTION GUARD RULE).
        $ok = eval { $c->transaction($body); 1 };
    }
    else {
        # DBI AutoCommit off and no statement yet: open the transaction, as
        # a DBI execute does (#481).
        $c->query('BEGIN') if $c->transaction_status eq 'idle';
        $ok = eval { $body->(); 1 };
        if (!$ok && $created) {
            my $e = $@;
            _drop_created($c, _statement($doc, 'drop_table', $version, { table => $qualified }), $qualified, $label);
            $@ = $e;
        }
    }
    die $@ unless $ok;
    my $res = Smart::Wire::Load::Result->new(table => $qualified, sent => $sent, inserted => $inserted,
                                             created => $created, bad_rows => $bad);
    _info("$label: $qualified: $sent rows sent, $inserted inserted, " . $res->rejected . ' rejected');
    _warn("$label: $qualified: " . $res->rejected . " rows rejected (max_errors $max_errors): "
        . (_describe_bad($bad) || 'no bad row is logged')) if $res->rejected;
    return $res;
}

sub _row_error {
    my ($label, $where, $col, $why) = @_;
    $why =~ s/\s+\z//;
    $why =~ s/ at \S+ line \d+\.?\z//;
    _err("$label: $where, column $col->{name}: $why", kind => 'data');
}

# ---- load_rows -------------------------------------------------------------------

# Load rows from memory into a table (CATALOG-AND-LOAD.md 7.1).
#
#   load_rows($conn, $table, \@rows, columns => [...], schema => ..., create => 'if_missing',
#             max_errors => 0)
#
# $conn is a Smart::Wire::Client or a DBI handle of DBD::SmartWire. \@rows
# holds array references, or hash references. With hashes the column names
# are the keys of the first row, in sorted order (pass columns for another
# order), and every row must have exactly these keys. columns: names, or
# [name, type] pairs; for a new table a pair gives the type, a bare name
# takes the type from the type rules of bulk-load.json (every value
# counts). For an existing table the table's types decide. schema undef is
# the current schema. create: 'if_missing' (the default) or 'never'.
# max_errors: the number of bad rows that the load may leave out (default 0:
# one bad row fails the load). Returns a Smart::Wire::Load::Result.
sub load_rows {
    my ($conn, $table, $rows, %o) = @_;
    my $label = 'load_rows';
    for my $k (sort keys %o) { _err("$label: unknown option $k") unless $k =~ /\A(?:columns|schema|create|max_errors)\z/ }
    my ($create, $max_errors) = _check_common($table, %o);
    my $given = _parse_columns($o{columns});
    _err("$label: rows must be an array reference of rows") unless ref $rows eq 'ARRAY';
    my $mapping = @$rows && ref $rows->[0] eq 'HASH';
    my $names = $mapping && !$given ? [ sort keys %{ $rows->[0] } ] : undef;
    my $values_of = sub {
        my ($k, $row, $cols) = @_;
        if ($mapping) {
            _err("$label: row $k is not a hash like row 1") unless ref $row eq 'HASH';
            my @want = sort map { $_->{key} } @$cols;
            my @have = sort keys %$row;
            # An extra key would be a value that the load drops.
            _err("$label: row $k has the keys @have, and the loaded columns are @want") unless "@have" eq "@want";
            return [ map { $row->{ $_->{key} } } @$cols ];
        }
        _err("$label: row $k is not an array reference") unless ref $row eq 'ARRAY';
        _err("$label: row $k has " . scalar(@$row) . ' values, and ' . scalar(@$cols) . ' columns are loaded')
            unless @$row == @$cols;
        return $row;
    };
    my $kind_of = sub {
        my ($k, $col, $v) = @_;
        my $kind = eval { value_kind($v) };
        _row_error($label, "row $k", $col, $@) if $@;
        return $kind;
    };
    my $pass1 = sub {
        my ($cols) = @_;
        my $k = 0;
        for my $row (@$rows) {
            $k++;
            my $vals = $values_of->($k, $row, $cols);
            for my $i (0 .. $#$cols) {
                my $kind = $kind_of->($k, $cols->[$i], $vals->[$i]) // next;
                my $t = eval { _value_text($vals->[$i], $kind, 'shortest') };
                _row_error($label, "row $k", $cols->[$i], $@) unless defined $t;
                _observe($cols->[$i], $kind, $t);
            }
        }
        return $k;
    };
    my $pass2 = sub {
        my ($cols, $w, $out) = @_;
        my $k = 0;
        for my $row (@$rows) {
            $k++;
            my $vals = $values_of->($k, $row, $cols);
            my @f;
            for my $i (0 .. $#$cols) {
                my $col = $cols->[$i];
                my $kind = $kind_of->($k, $col, $vals->[$i]);
                my $b = eval { _field($w, $col, defined $kind ? _value_text($vals->[$i], $kind, $col->{float_form}) : undef) };
                _row_error($label, "row $k", $col, $@) unless defined $b;
                push @f, $b;
            }
            print {$out} join($w->{delim}, @f), $w->{end}
                or _err("$label: cannot write the data file: $!", kind => 'operational');
        }
        return $k;
    };
    return _load($conn, $label, $table, schema => $o{schema}, create => $create, max_errors => $max_errors,
                 given => $given, names => $names, pass1 => $pass1, pass2 => $pass2);
}

# ---- load_csv --------------------------------------------------------------------

# Load a CSV file into a table (CATALOG-AND-LOAD.md 7.1).
#
#   load_csv($conn, $table, $path, header => 1, delimiter => ',', quote => '"', columns => [...],
#            schema => ..., create => 'if_missing', max_errors => 0)
#
# The file is UTF-8 (csv_rules of bulk-load.json). header => 1: the first
# record names the columns; columns (names, or [name, type] pairs) replaces
# those names. An unquoted empty field is NULL and a quoted empty field
# ("") is the empty string. For a new table the type of each column comes
# from the text rules and the type rules: the helper reads EVERY row of the
# file before it decides. The values go to the server as their CSV text.
# Returns a Smart::Wire::Load::Result; a bad row names its CSV line.
sub load_csv {
    my ($conn, $table, $path, %o) = @_;
    my $label = 'load_csv';
    for my $k (sort keys %o) {
        _err("$label: unknown option $k") unless $k =~ /\A(?:header|delimiter|quote|columns|schema|create|max_errors)\z/;
    }
    my ($create, $max_errors) = _check_common($table, %o);
    my $given = _parse_columns($o{columns});
    _err("$label: the path must be text") unless defined $path && !ref $path && length $path;
    my $header = exists $o{header} ? $o{header} : 1;
    my $delim = exists $o{delimiter} ? $o{delimiter} : ',';
    my $quote = exists $o{quote} ? $o{quote} : '"';
    for ([delimiter => $delim, 0], [quote => $quote, 1]) {
        my ($what, $ch, $may_undef) = @$_;
        next if !defined $ch && $may_undef;
        _err("$label: $what must be one character, not CR or LF")
            unless defined $ch && !ref $ch && length $ch == 1 && $ch ne "\r" && $ch ne "\n";
    }
    _err("$label: the quote and the delimiter must differ") if defined $quote && $quote eq $delim;
    my $doc = document();
    my $rules = $doc->{csv_rules};
    my $records = sub {
        my $it = _csv_reader($path, $delim, $quote, $rules);
        if ($header) { my @h = $it->(); _err("$label: the file has no header line") unless @h }
        return $it;
    };
    my $names;
    my $first_line = 0;
    if ($header) {
        my ($line, $fields) = _csv_reader($path, $delim, $quote, $rules)->();
        _err("$label: the file has no header line") unless defined $line;
        if (!$given) {
            for my $n (@$fields) {
                _err("$label: the header on line $line has an empty name") unless defined $n && length $n;
            }
            $names = $fields;
        }
    }
    # SPARSE CSV LINE MAP (review of JDBC #1117): one entry per change of
    # (line - record), not one per record, so memory stays flat for any file.
    my @breaks;    # [record, line - record], in record order
    my $line_of = sub {
        my ($k) = @_;
        my ($lo, $hi, $d) = (0, $#breaks, undef);
        while ($lo <= $hi) {
            my $mid = int(($lo + $hi) / 2);
            if ($breaks[$mid][0] <= $k) { $d = $breaks[$mid][1]; $lo = $mid + 1 } else { $hi = $mid - 1 }
        }
        return defined $d ? $k + $d : undef;
    };
    my @text_rules;
    my $checked = sub {
        my ($line, $fields, $cols) = @_;
        _err("$label: line $line has " . scalar(@$fields) . ' fields, and ' . scalar(@$cols) . ' columns are loaded')
            unless @$fields == @$cols;
        return $fields;
    };
    my $pass1 = sub {
        my ($cols) = @_;
        my $version = Smart::Wire::Catalog::server_version(Smart::Wire::Catalog::_client($conn));
        @text_rules = map { [ qr/\A(?s:$_->{pattern})\z/, $_->{kind} ] } _active($doc->{text_rules}, $version)
            unless @text_rules;
        my $it = $records->();
        my $n = 0;
        while (my ($line, $fields) = $it->()) {
            $n++;
            $checked->($line, $fields, $cols);
            for my $i (0 .. $#$cols) {
                my $t = $fields->[$i];
                next unless defined $t;
                my $kind;
                for my $r (@text_rules) {
                    next unless $t =~ $r->[0] && $TEXT_CHECK{ $r->[1] }->($t);
                    $kind = $r->[1];
                    last;
                }
                _err("$label: line $line, column $cols->[$i]{name}: no text rule of bulk-load.json reads the value",
                     kind => 'rules') unless defined $kind;
                _observe($cols->[$i], $kind, $t, $t);
            }
        }
        return $n;
    };
    my $pass2 = sub {
        my ($cols, $w, $out) = @_;
        my $it = $records->();
        my ($n, $last_d) = (0, undef);
        while (my ($line, $fields) = $it->()) {
            $checked->($line, $fields, $cols);
            my @f;
            for my $i (0 .. $#$cols) {
                my $b = eval { _field($w, $cols->[$i], $fields->[$i]) };
                _row_error($label, 'row ' . ($n + 1) . " (line $line)", $cols->[$i], $@) unless defined $b;
                push @f, $b;
            }
            print {$out} join($w->{delim}, @f), $w->{end}
                or _err("$label: cannot write the data file: $!", kind => 'operational');
            $n++;
            my $d = $line - $n;
            push @breaks, [$n, $d] if !defined $last_d || $d != $last_d;
            $last_d = $d;
        }
        return $n;
    };
    return _load($conn, $label, $table, schema => $o{schema}, create => $create, max_errors => $max_errors,
                 given => $given, names => $names, pass1 => $pass1, pass2 => $pass2,
                 conflict_kind => $rules->{conflict_kind}, line_of => $line_of);
}

1;

__END__

=head1 NAME

Smart::Wire::Load - bulk load into NPS: load_rows and load_csv

=head1 SYNOPSIS

    use Smart::Wire::Load;
    my $res = Smart::Wire::Load::load_rows($c, 'orders', [[1, 'a'], [2, 'b']],
                                           columns => ['id', 'name']);
    my $res2 = Smart::Wire::Load::load_csv($c, 'orders', '/data/orders.csv');
    printf "%d inserted, %d rejected\n", $res2->inserted, $res2->rejected;

=cut
