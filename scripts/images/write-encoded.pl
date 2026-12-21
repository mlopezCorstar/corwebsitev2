#!/usr/bin/env perl
# Image pipeline, step 2 of 2. Reads browser-check output from the
# make-webp-scenarios.pl scenarios, checks each file came back as the requested
# type and length, and writes it.
use strict; use warnings;
use JSON::PP; use MIME::Base64;
my ($in, $dir) = @ARGV;
die "usage: write-encoded.pl results.json outdir\n" unless $in && $dir;
open my $fh, '<:raw', $in or die $!; local $/; my $t = <$fh>; close $fh;
$t =~ s/^\xEF\xBB\xBF//;
my $d = decode_json($t);
my $bad = 0;
for my $r (@$d) {
  my $i = $r->{checks}{img};
  if (ref $i ne 'HASH') { print "FAIL $r->{name}: ", (defined $i ? $i : 'undef'), "\n"; $bad++; next }
  my $want = $i->{file} =~ /\.png$/ ? 'image/png' : 'image/webp';
  if ($i->{type} ne $want) { print "FAIL $i->{file}: got $i->{type}\n"; $bad++; next }
  my $bytes = decode_base64($i->{b64});
  die "length mismatch for $i->{file}\n" unless length($bytes) == $i->{bytes};
  open my $o, '>:raw', "$dir/$i->{file}" or die "$dir/$i->{file}: $!";
  print $o $bytes; close $o;
  printf "%-26s %5dx%-5d from %dx%d  %8d bytes\n", $i->{file}, $i->{w}, $i->{h}, $i->{nw}, $i->{nh}, $i->{bytes};
}
exit($bad ? 1 : 0);
