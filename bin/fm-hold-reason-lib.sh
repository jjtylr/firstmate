#!/usr/bin/env bash
# fm-hold-reason-lib.sh - the one reversible encoding of a captain-hold reason.
#
# tasks-axi stores a hold reason as one markdown line inside a parenthesised tag,
# so its own `hold` refuses parentheses and line breaks. A decision reason is
# ordinary prose, so bin/fm-captain-hold.sh encodes the reason where it writes
# it and every reader that shows it decodes it again, instead of banning the
# characters. Stored reasons use the reserved fm-hold-v1: prefix followed by
# base64-encoded UTF-8 text. Unmarked reasons are plain text. Readers decode only
# the hold-reason field, once, and keep line breaks in quoted output strings.
#
# A release check's hold (ripplez #1248) stores its whole hold record in the same
# field, so the hold and who placed it are one write: the reserved fm-hold-v2:
# prefix followed by base64 of one JSON object,
#   {"v":2,"holds":[{"by":"check","occurrence":<id>,"reason":<text>,"set":<UTC>},
#                   {"by":"captain","reason":<text>,"set":<UTC>}]}
# where the first entry is the check's and the optional second is the captain's
# own mark added beside it. Only bin/fm-captain-hold.sh's check-hold and
# `hold --beside-check` write it; fm_hold_reason_encode never does, so no reason
# given to the hold command can be read as a check's record. A record that does
# not parse as exactly this shape is not a record. Readers show it as its
# reasons joined by "; ". The version before this one shows the stored text
# unchanged and reads the hold as an ordinary captain hold.
#
# Source this file; it defines functions only.

# fm_hold_reason_encode <reason>: print the storable form, no trailing newline.
fm_hold_reason_encode() {
  printf '%s' "$1" | perl -MMIME::Base64=encode_base64 -0777 -ne \
    'print "fm-hold-v1:", encode_base64($_, "")'
}

# fm_hold_record_encode <record-json>: print the stored form of a release
# check's hold record, no trailing newline. The caller builds the JSON.
fm_hold_record_encode() {
  printf '%s' "$1" | perl -MMIME::Base64=encode_base64 -0777 -ne \
    'print "fm-hold-v2:", encode_base64($_, "")'
}

# fm_hold_record_decode <stored-reason>: print a release check's hold record as
# compact JSON, or fail (status 1, nothing printed) when the stored reason is not
# one. The shape checked here is the whole contract above.
fm_hold_record_decode() {
  printf '%s' "$1" | perl -MJSON::PP -MMIME::Base64=encode_base64,decode_base64 -0777 -ne '
    use strict;
    use warnings;
    exit 1 unless /\Afm-hold-v2:([A-Za-z0-9+\/]+={0,2})\z/;
    my $payload = $1;
    my $bytes = decode_base64($payload);
    exit 1 unless encode_base64($bytes, "") eq $payload;
    my $rec = eval { JSON::PP->new->utf8->decode($bytes) };
    exit 1 unless ref($rec) eq "HASH" && ($rec->{v} // "") eq "2" && ref($rec->{holds}) eq "ARRAY";
    my @h = @{$rec->{holds}};
    exit 1 unless @h >= 1 && @h <= 2;
    for my $i (0 .. $#h) {
      my $e = $h[$i];
      exit 1 unless ref($e) eq "HASH" && defined $e->{reason} && !ref($e->{reason}) && defined $e->{set} && !ref($e->{set});
      if ($i == 0) {
        exit 1 unless ($e->{by} // "") eq "check" && defined $e->{occurrence} && !ref($e->{occurrence})
          && $e->{occurrence} =~ /\A[A-Za-z0-9._:-]{1,64}\z/;
      } else {
        exit 1 unless ($e->{by} // "") eq "captain";
      }
    }
    print JSON::PP->new->utf8->canonical->encode($rec);
  '
}

# fm_hold_reason_decode_stream [toon|markdown|json] [keep-records]: decode marked
# reason fields. keep-records leaves a release check's record in its stored form
# for a reader that interprets it (bin/fm-holds-refresh.sh).
fm_hold_reason_decode_stream() {
  perl -MJSON::PP -MMIME::Base64=encode_base64,decode_base64 -MEncode=decode,FB_CROAK -e '
    use strict;
    use warnings;
    binmode STDIN, ":encoding(UTF-8)";
    binmode STDOUT, ":encoding(UTF-8)";
    my $format = shift;
    my $keep = (shift // "") eq "keep-records";
    my $json = JSON::PP->new->allow_nonref;
    sub decode_record {
      my ($value) = @_;
      return undef if $keep;
      return undef unless $value =~ /\Afm-hold-v2:([A-Za-z0-9+\/]+={0,2})\z/;
      my $payload = $1;
      my $bytes = decode_base64($payload);
      return undef unless encode_base64($bytes, "") eq $payload;
      my $rec = eval { JSON::PP->new->utf8->decode($bytes) };
      return undef unless ref($rec) eq "HASH" && ($rec->{v} // "") eq "2" && ref($rec->{holds}) eq "ARRAY"
        && @{$rec->{holds}} && !grep { ref($_) ne "HASH" || !defined $_->{reason} || ref($_->{reason}) } @{$rec->{holds}};
      return join("; ", map { $_->{reason} } @{$rec->{holds}});
    }
    sub decode_reason {
      my ($value) = @_;
      return $value unless defined $value;
      my $record = decode_record($value);
      return $record if defined $record;
      return $value unless $value =~ /^fm-hold-v1:(.*)\z/s;
      my $payload = $1;
      my $bytes = decode_base64($payload);
      return $value unless encode_base64($bytes, "") eq $payload;
      # Historical literals with valid base64 and UTF-8 remain indistinguishable
      # from encoded reasons; malformed payloads retain their stored text.
      my $decoded = eval { decode("UTF-8", $bytes, FB_CROAK) };
      return $@ ? $value : $decoded;
    }
    sub decode_field {
      my ($raw) = @_;
      my $value = $raw =~ /^"/ ? $json->decode($raw) : $raw;
      my $decoded = decode_reason($value);
      return $decoded eq $value ? $raw : $json->encode($decoded);
    }
    if ($format eq "json") {
      local $/;
      my $snapshot = $json->decode(<STDIN>);
      for my $record (@{$snapshot->{records}}) {
        $record->{hold_reason} = decode_reason($record->{hold_reason})
          if exists $record->{hold_reason};
      }
      print $json->encode($snapshot), "\n";
      exit;
    }
    my ($column, $task);
    while (my $line = <STDIN>) {
      if ($format eq "markdown") {
        $line =~ s{^([-*] .*\(hold:\s*)(fm-hold-v[12]:[A-Za-z0-9+/]*={0,2})(\).*)$}
          {$1 . decode_field($2) . $3}e;
      } elsif ($line =~ /^tasks\[\d+\]\{([^}]*)\}:\n?$/) {
        my @names = split /,/, $1;
        ($column) = grep { $names[$_] eq "hold_reason" } 0 .. $#names;
        $task = 0;
      } elsif (defined($column) && $line =~ /^  (.*)\n?$/) {
        my @fields = $1 =~ /("(?:[^"\\]|\\.)*"|[^,]+)/g;
        $fields[$column] = decode_field($fields[$column]);
        $line = "  " . join(",", @fields) . "\n";
      } elsif ($task && $line =~ /^  hold_reason: (.*)\n?$/) {
        $line = "  hold_reason: " . decode_field($1) . "\n";
      } elsif ($line !~ /^  /) {
        $column = undef;
        $task = $line eq "task:\n";
      }
      print $line;
    }
  ' "${1:-toon}" "${2:-}"
}
