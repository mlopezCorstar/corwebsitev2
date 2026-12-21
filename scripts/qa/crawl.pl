#!/usr/bin/env perl
# scripts/qa/crawl.pl - HTTP crawl of a running preview (or the live site) plus an
# optional outbound-link check. Core Perl only (HTTP::Tiny).
#
#   perl scripts/serve.pl --port 8080 &
#   perl scripts/qa/crawl.pl --base http://127.0.0.1:8080/            internal crawl
#   perl scripts/qa/crawl.pl --base http://127.0.0.1:8080/ --external  also check outbound links
#   perl scripts/qa/crawl.pl ... --json out.json                       machine-readable results
#
# Starts at "/", every sitemap URL and every legacy redirect path, follows href, src,
# srcset and meta-refresh targets on the same host, and records the exact HTTP status.
# Also checks that "#fragment" links point at an existing id, that each page's canonical
# URL maps to a page that answers 200 and is not a redirect stub, and that redirect
# stubs land on a 200 page.
#
# Outbound links are fetched one at a time with a pause per host. Results are split into
# "ok", "broken" (404/410, or a DNS failure) and "unverified" (429, 403, 5xx, time-outs:
# rate limits, bot protection or network trouble, so check those by hand). Exit status
# is 1 when an internal link is broken or an outbound link is definitely broken.
# Read-only: GET requests only; it never submits a form.
use strict; use warnings;
use HTTP::Tiny;
use Getopt::Long qw(GetOptions);
use JSON::PP;
use FindBin;

my ($base, $external, $json_out) = ('http://127.0.0.1:8080/', 0, '');
GetOptions('base=s' => \$base, 'external' => \$external, 'json=s' => \$json_out)
  or die "usage: perl scripts/qa/crawl.pl --base URL [--external] [--json FILE]\n";
$base =~ s{/*$}{/};
my ($origin) = $base =~ m{^(https?://[^/]+)} or die "bad --base\n";
my $root = "$FindBin::Bin/../..";
my $site = 'https://corstar.com/';

my $http = HTTP::Tiny->new(agent => 'corstar-site-link-check/1.0', timeout => 20, max_redirect => 0);

sub slurp { my $p = shift; open my $f, '<:raw', $p or return ''; local $/; <$f> }
my $redirects = decode_json(slurp("$root/data/redirects.json"))->{redirects};
my %stub = map { ($_->{from} => $_->{to}) } @$redirects;

# Seed: home page, sitemap URLs (mapped to the preview) and legacy paths.
my @queue = ('/');
for my $loc (slurp("$root/sitemap.xml") =~ m{<loc>([^<]+)</loc>}g) {
  (my $p = $loc) =~ s{^\Q$site\E}{/}; push @queue, $p;
}
push @queue, map { "/$_->{from}" } @$redirects;
s{/index\.html$}{/} for @queue;

my (%status, %from, %ids, %canon, %refresh, %ext);
my %seen;
sub norm {
  my ($ref, $page) = @_;
  return if $ref =~ /^(?:mailto|tel|javascript|data):/i || $ref eq '';
  if ($ref =~ m{^(?:https?:)?//}i) {
    my $abs = $ref =~ m{^//} ? "https:$ref" : $ref;
    if ($abs =~ m{^\Q$origin\E(/.*)?$}) { $ref = $1 // '/' }
    elsif ($abs =~ m{^https?://(?:www\.)?corstar\.com(/[^?#]*)?}i) { (my $p = $1 // '/') =~ s{/index\.html$}{/}; return ('site', $p) }
    else { return ('ext', $abs) }
  }
  my ($path, $frag) = $ref =~ /^([^#]*)(?:#(.*))?$/;
  $path =~ s/\?.*//;
  if ($path eq '') { $path = $page }
  elsif ($path !~ m{^/}) {
    (my $dir = $page) =~ s{[^/]*$}{};
    $path = "$dir$path";
  }
  1 while $path =~ s{/\./}{/} || $path =~ s{/[^/]+/\.\./}{/};
  $path =~ s{/index\.html$}{/};
  return ('int', $path, $frag);
}

while (defined(my $p = shift @queue)) {
  next if $seen{$p}++;
  my $res = $http->get($origin . $p);
  $status{$p} = $res->{status};
  if ($res->{status} =~ /^30/) { my $loc = $res->{headers}{location} // ''; $status{$p} .= " -> $loc"; push @queue, $loc if $loc =~ m{^/}; next }
  next unless $res->{status} == 200 && ($res->{headers}{'content-type'} // '') =~ /html/;
  my $html = $res->{content};
  $ids{$p} = { map { $_ => 1 } $html =~ /\bid="([^"]+)"/g };
  if (my ($c) = $html =~ /<link rel="canonical" href="([^"]+)"/) { $canon{$p} = $c }
  if (my ($r) = $html =~ /http-equiv="refresh" content="\d+;\s*url=([^"]+)"/i) { $refresh{$p} = $r }
  my @refs = $html =~ /\b(?:href|src)="([^"]*)"/g;
  for my $set ($html =~ /\bsrcset="([^"]*)"/g) { push @refs, grep { length } map { (split ' ', $_)[0] // '' } split /,\s+/, $set }
  push @refs, $refresh{$p} if $refresh{$p};
  for my $ref (@refs) {
    my ($kind, $target, $frag) = norm($ref, $p) or next;
    if ($kind eq 'ext') { push @{ $ext{$target} }, $p; next }
    if ($kind eq 'site') { push @{ $from{"(absolute) $target"} }, $p; push @queue, $target; next }
    push @{ $from{$target} }, $p;
    push @{ $from{"$target#$frag"} }, $p if defined $frag && length $frag;
    push @queue, $target;
  }
}

my (@bad, @warn);
for my $p (sort keys %status) {
  push @bad, "$p answered $status{$p} (linked from: " . join(', ', sort keys %{{ map { $_ => 1 } @{ $from{$p} // ['seed'] } }}) . ')'
    unless $status{$p} =~ /^(200|301)/ || ($p eq '/404.html');
}
for my $k (sort keys %from) {
  my ($p, $frag) = $k =~ /^(.*)#(.*)$/ or next;
  next unless $ids{$p};
  push @bad, "$k: no element with id \"$frag\" (linked from: " . join(', ', sort keys %{{ map { $_ => 1 } @{ $from{$k} } }}) . ')'
    unless $ids{$p}{$frag};
}
for my $p (sort keys %canon) {
  (my $c = $canon{$p}) =~ s{^\Q$site\E}{/} or do { push @bad, "$p: canonical $canon{$p} is not on $site"; next };
  $c =~ s{/index\.html$}{/};
  if ($refresh{$p}) {      # a legacy stub: its canonical must be its destination
    my ($kind, $dest) = norm($refresh{$p}, $p);
    push @bad, "$p: redirect stub lands on $dest which answered " . ($status{$dest} // 'nothing') unless ($status{$dest} // '') eq '200';
    push @bad, "$p: stub canonical $c differs from its destination $dest" if $c ne $dest;
    next;
  }
  push @bad, "$p: canonical $c is a different page" if $c ne $p && !($p eq '/404.html');
}

my %out = (base => $base, internal => { map { ($_ => $status{$_}) } keys %status }, problems => [@bad]);
printf "internal: %d URL(s) fetched, %d page(s) parsed, %d legacy stub(s), %d problem(s)\n",
  scalar(keys %status), scalar(keys %ids), scalar(keys %refresh), scalar @bad;
print "  FAIL $_\n" for @bad;

my $ext_broken = 0;
if ($external) {
  my (%res, %last);
  my $eh = HTTP::Tiny->new(agent => 'Mozilla/5.0 (compatible; corstar-site-link-check/1.0)', timeout => 20, max_redirect => 5);
  for my $u (sort keys %ext) {
    my ($host) = $u =~ m{^https?://([^/:?#]+)}i;
    my $wait = 1.5 - (time - ($last{$host} // 0)); select(undef, undef, undef, $wait) if $wait > 0;
    my $r = $eh->get($u); $last{$host} = time;
    my $s = $r->{status};
    my $class = $s =~ /^[23]/ ? 'ok' : ($s == 404 || $s == 410 || ($s == 599 && ($r->{content} // '') =~ /resolve|getaddrinfo|No such host/i)) ? 'broken' : 'unverified';
    my $why = $s == 599 ? ($r->{content} // '') =~ s/\s+/ /gr : $r->{reason};
    $res{$u} = { status => $s, class => $class, note => substr($why // '', 0, 80), pages => [sort keys %{{ map { $_ => 1 } @{ $ext{$u} } }}] };
    $ext_broken++ if $class eq 'broken';
  }
  my %n; $n{ $_->{class} }++ for values %res;
  printf "outbound: %d URL(s): %d ok, %d broken, %d unverified (rate limit, bot protection or network)\n",
    scalar(keys %res), $n{ok} // 0, $n{broken} // 0, $n{unverified} // 0;
  for my $u (sort { $res{$a}{class} cmp $res{$b}{class} || $a cmp $b } keys %res) {
    next if $res{$u}{class} eq 'ok';
    printf "  %-10s %s %s - %s (on %d page(s))\n", uc $res{$u}{class}, $res{$u}{status}, $u, $res{$u}{note}, scalar @{ $res{$u}{pages} };
  }
  $out{external} = \%res;
}
if ($json_out) { open my $o, '>:raw', $json_out or die $!; print $o JSON::PP->new->utf8->canonical->pretty->encode(\%out); }
exit((@bad || $ext_broken) ? 1 : 0);
