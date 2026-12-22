#!/usr/bin/env perl
# audit.pl — page inventory and defect scan for the Corstar static site.
#
# Usage: perl scripts/audit.pl [--out DIR]
#   Reads every tracked *.html file from the repository root (the current
#   directory) and writes:
#     DIR/page-inventory.tsv   one row per page (title, H1, meta, schema, ...)
#     DIR/link-check.tsv       every broken internal link or asset reference
#     DIR/repeated-copy.tsv    paragraphs reused on 3+ pages (boilerplate signal)
#     DIR/summary.md           counts and the most important findings
#   Default DIR is docs/baseline, which git ignores. Read-only: it never edits site files.
use strict;
use warnings;
use utf8;
use JSON::PP;
use File::Basename qw(dirname);
use File::Path qw(make_path);

my $out = 'docs/baseline';
for (my $i = 0; $i < @ARGV; $i++) { $out = $ARGV[++$i] if $ARGV[$i] eq '--out'; }
make_path($out);

my @files = grep { /\.html$/ } split /\n/, `git ls-files --cached --others --exclude-standard`;
my %exists = map { $_ => 1 } split /\n/, `git ls-files --cached --others --exclude-standard`;

sub slurp { my $f = shift; open my $h, '<:raw', $f or die "$f: $!"; local $/; my $c = <$h>; close $h; utf8::decode($c); $c }
sub text  { my $s = shift // ''; $s =~ s/<script\b.*?<\/script>//gis; $s =~ s/<[^>]+>/ /g; $s =~ s/&nbsp;/ /g; $s =~ s/&amp;/&/g; $s =~ s/&mdash;/—/g; $s =~ s/&ndash;/–/g; $s =~ s/&#?\w+;/ /g; $s =~ s/\s+/ /g; $s =~ s/^ | $//g; $s }
sub attr  { my ($tag, $name) = @_; return $tag =~ /\b\Q$name\E\s*=\s*"([^"]*)"/i ? $1 : $tag =~ /\b\Q$name\E\s*=\s*'([^']*)'/i ? $1 : undef }
sub clean { my $s = shift // ''; $s =~ s/[\t\r\n]+/ /g; $s }

# Resolve a site-relative reference to a repository path, the way GitHub Pages would.
sub resolve {
  my ($from, $ref) = @_;
  return undef if !defined $ref || $ref eq '' || $ref =~ /^(#|mailto:|tel:|javascript:|data:)/i;
  my $path;
  if ($ref =~ m{^https?://(?:www\.)?corstar\.com(/[^?#]*)?}i) { $path = $1 // '/'; }
  elsif ($ref =~ m{^[a-z]+:}i || $ref =~ m{^//}) { return undef; }   # external
  else { $path = $ref; }
  $path =~ s/[?#].*$//;
  return undef if $path eq '';
  my @parts;
  if ($path =~ m{^/}) { @parts = (); }
  else { my $d = dirname($from); @parts = $d eq '.' ? () : split m{/}, $d; }
  for my $seg (split m{/}, $path) {
    next if $seg eq '' || $seg eq '.';
    if ($seg eq '..') { pop @parts; next; }
    $seg =~ s/%20/ /g; $seg =~ s/%26/&/g;
    push @parts, $seg;
  }
  my $p = join '/', @parts;
  my $trailing = $path =~ m{/$};
  return $p eq '' ? 'index.html' : $trailing ? "$p/index.html" : $p;
}
# srcset candidates are "URL [descriptor]" separated by commas, but a data: URL
# contains a comma itself, so take each URL as one whitespace-free token.
sub srcset_urls {
  my $s = shift;
  my @u;
  while ($s =~ /\G[\s,]*(\S+)/gc) {
    (my $url = $1) =~ s/,+$//;
    push @u, $url;
    $s =~ /\G[^,]*/gc;    # skip the width/density descriptor
  }
  return @u;
}

sub target_ok {
  my $p = shift;
  return 1 if $exists{$p};
  return 1 if $exists{"$p.html"};          # GitHub Pages serves /about for /about.html
  return 1 if $exists{"$p/index.html"};
  return 0;
}

my (@rows, @broken, %para_pages);
for my $f (sort @files) {
  my $html = slurp($f);
  my %r = (path => $f);
  my $refresh = $html =~ /http-equiv="refresh"[^>]*url=([^"]+)"/i ? $1 : '';
  $r{type}  = $refresh ? 'redirect-stub' : ($f eq '404.html' ? 'error' : 'page');
  $r{redirect_to} = $refresh;
  if ($refresh) {
    my $t = resolve($f, $refresh);
    $r{redirect_ok} = defined $t ? (target_ok($t) ? 'yes' : "NO ($t)") : 'external';
  }
  ($r{title}) = $html =~ /<title>(.*?)<\/title>/is; $r{title} = text($r{title});
  $r{title_len} = length $r{title};
  my ($desc) = $html =~ /<meta\s+name="description"\s+content="([^"]*)"/i; $r{description} = $desc // '';
  $r{desc_len} = length $r{description};
  ($r{canonical}) = $html =~ /<link\s+rel="canonical"\s+href="([^"]*)"/i; $r{canonical} //= '';
  ($r{robots}) = $html =~ /<meta\s+name="robots"\s+content="([^"]*)"/i; $r{robots} //= '';
  $r{og_tags} = () = $html =~ /<meta\s+property="og:/gi;
  $r{twitter_tags} = () = $html =~ /<meta\s+name="twitter:/gi;

  my ($main) = $html =~ /<main\b[^>]*>(.*?)<\/main>/is; $main //= '';
  my @h1 = $html =~ /<h1\b[^>]*>(.*?)<\/h1>/gis;
  $r{h1_count} = scalar @h1;
  $r{h1} = join ' | ', map { text($_) } @h1;
  # <br> with no whitespace on either side makes textContent run words together.
  $r{h1_br_concat} = (grep { /\S<br\s*\/?>\S/i } @h1) ? 'yes' : '';
  $r{h1_textcontent} = join ' | ', map { my $x = $_; $x =~ s/<br\s*\/?>//gi; text($x) } grep { /\S<br\s*\/?>\S/i } @h1;

  my @ld = $html =~ /<script\s+type="application\/ld\+json">(.*?)<\/script>/gis;
  my (@types, $ld_ok);
  $ld_ok = @ld ? 'yes' : 'none';
  for my $blk (@ld) {
    my $data = eval { JSON::PP->new->relaxed(0)->decode($blk) };
    if (!$data) { $ld_ok = 'INVALID'; next; }
    my @nodes = ref $data eq 'HASH' && $data->{'@graph'} ? @{ $data->{'@graph'} } : ref $data eq 'ARRAY' ? @$data : ($data);
    for my $n (@nodes) { my $t = $n->{'@type'}; push @types, ref $t ? join('+', @$t) : ($t // '?'); }
    $r{ld_saturday} = 'yes' if $blk =~ /Saturday/;
  }
  $r{jsonld} = $ld_ok; $r{jsonld_types} = join ',', @types; $r{ld_saturday} //= '';

  # Static header navigation (what a crawler or no-JS visitor sees).
  my ($nav) = $html =~ /<header\b.*?<\/header>/is ? ($&) : ('');
  $r{nav_contact} = $nav =~ /href="[^"]*contact\.html"/i ? 'yes' : 'NO';
  $r{nav_consult} = $nav =~ /href="[^"]*consultation\.html"/i ? 'yes' : 'NO';
  $r{nav_remote}  = $nav =~ /href="[^"]*remote-support\.html"/i ? 'yes' : 'NO';

  # Primary CTAs in main content: buttons that point at contact/consultation.
  my @ctas = $main =~ /<a\b[^>]*class="[^"]*\bbtn\b[^"]*"[^>]*>/gi;
  my %dest; for (@ctas) { my $h = attr($_, 'href') // ''; $h =~ s{^(\.\./)+}{}; $dest{$h}++ if $h =~ /contact|consultation/; }
  $r{cta_to_contact} = join ' ', map { "${_}x$dest{$_}" } sort keys %dest;
  $r{cta_with_service} = (grep { /[?&]service=/ } keys %dest) ? 'yes' : '';

  my @forms = $html =~ /<form\b.*?<\/form>/gis;
  $r{forms} = scalar @forms;
  $r{form_fields} = join ';', map { my $fm = $_; join ',', map { attr($_, 'name') // '' } ($fm =~ /<(?:input|select|textarea)\b[^>]*>/gi) } @forms;

  my @imgs = $html =~ /<img\b[^>]*>/gi;
  $r{imgs} = scalar @imgs;
  $r{imgs_no_size} = scalar grep { !defined attr($_, 'width') || !defined attr($_, 'height') } @imgs;
  $r{imgs_no_alt}  = scalar grep { !defined attr($_, 'alt') } @imgs;
  my $bytes = 0; for (@imgs) { my $t = resolve($f, attr($_, 'src')); $bytes += -s $t if $t && -f $t; }
  $r{img_kb} = int($bytes / 1024);

  my $words = () = text($main) =~ /\S+/g; $r{main_words} = $words;
  $r{spelling} = join ',', grep { $html =~ /\b\Q$_\E/ } qw(Assesment Assesments assesment);

  # Paragraph fingerprints for boilerplate detection (pages only).
  # Cards generated from data/services.json (directories, related services)
  # repeat one approved summary on purpose, so they are not counted here.
  if ($r{type} eq 'page') {
    (my $authored = $main) =~ s/<!-- BEGIN:(service-directory|industry-directory|related-services)\b.*?<!-- END:\1 -->//gs;
    for my $p ($authored =~ /<(?:p|li)\b[^>]*>(.*?)<\/(?:p|li)>/gis) {
      my $t = text($p); next if length($t) < 60;
      $para_pages{$t}{$f} = 1;
    }
  }

  # Every internal reference: href, src, srcset entries.
  my @refs = ($html =~ /\b(?:href|src|data-src)\s*=\s*"([^"]*)"/gi);
  push @refs, map { srcset_urls($_) } ($html =~ /\bsrcset\s*=\s*"([^"]*)"/gi);
  my %seen;
  for my $ref (@refs) {
    next if $seen{$ref}++;
    next if $ref =~ /\$\{/;   # template literal inside inline script
    my $t = resolve($f, $ref);
    next unless defined $t;
    push @broken, [$f, $ref, $t] unless target_ok($t);
  }
  push @rows, \%r;
}

# Links that main.js injects at runtime (menus and footer lists).
my $mainjs = slurp('assets/js/main.js');
for my $pair ($mainjs =~ /\['[^']*',\s*'([^']+\.html)'\]/g) {
  my $ok = grep { target_ok("$_/$pair") } qw(services industries);
  push @broken, ['assets/js/main.js', $pair, "services|industries/$pair"] unless $ok;
}

my @cols = qw(path type redirect_to redirect_ok title title_len description desc_len canonical robots og_tags twitter_tags
              h1_count h1 h1_br_concat h1_textcontent jsonld jsonld_types ld_saturday nav_contact nav_consult nav_remote
              cta_to_contact cta_with_service forms form_fields imgs imgs_no_size imgs_no_alt img_kb main_words spelling);
open my $inv, '>:utf8', "$out/page-inventory.tsv" or die;
print $inv join("\t", @cols), "\n";
for my $r (@rows) { print $inv join("\t", map { clean($r->{$_} // '') } @cols), "\n"; }
close $inv;

open my $bl, '>:utf8', "$out/link-check.tsv" or die;
print $bl "source\treference\tresolved_path\n";
print $bl join("\t", @$_), "\n" for @broken;
close $bl;

my @repeat = sort { keys %{ $para_pages{$b} } <=> keys %{ $para_pages{$a} } }
             grep { keys %{ $para_pages{$_} } >= 3 } keys %para_pages;
open my $rp, '>:utf8', "$out/repeated-copy.tsv" or die;
print $rp "pages\tparagraph\tfiles\n";
print $rp scalar(keys %{ $para_pages{$_} }), "\t", clean($_), "\t", join(' ', sort keys %{ $para_pages{$_} }), "\n" for @repeat;
close $rp;

# Summary.
my @pages = grep { $_->{type} eq 'page' } @rows;
my @stubs = grep { $_->{type} eq 'redirect-stub' } @rows;
my %title_count; $title_count{$_->{title}}++ for @pages;
my %desc_count;  $desc_count{$_->{description}}++ for grep { $_->{description} ne '' } @pages;
my $count = sub { my $code = shift; scalar grep { $code->($_) } @pages };
open my $sm, '>:utf8', "$out/summary.md" or die;
print $sm "# Page audit summary\n\nGenerated by `perl scripts/audit.pl --out $out`.\n\n";
print $sm "| Check | Result |\n|---|---|\n";
printf $sm "| HTML files | %d (%d pages, %d redirect stubs, %d error page) |\n", scalar @rows, scalar @pages, scalar @stubs, scalar(grep { $_->{type} eq 'error' } @rows);
printf $sm "| Redirect stubs pointing at a missing page | %d |\n", scalar grep { ($_->{redirect_ok} // '') =~ /^NO/ } @stubs;
printf $sm "| Broken internal links or assets | %d |\n", scalar @broken;
printf $sm "| Pages without exactly one H1 | %d |\n", $count->(sub { $_[0]{h1_count} != 1 });
printf $sm "| H1 text that runs together around <br> | %d |\n", $count->(sub { $_[0]{h1_br_concat} });
printf $sm "| Missing meta description | %d |\n", $count->(sub { $_[0]{description} eq '' });
printf $sm "| Duplicate titles | %d |\n", scalar grep { $title_count{$_} > 1 } keys %title_count;
printf $sm "| Duplicate descriptions | %d |\n", scalar grep { $desc_count{$_} > 1 } keys %desc_count;
printf $sm "| Missing canonical | %d |\n", $count->(sub { $_[0]{canonical} eq '' });
printf $sm "| Missing Open Graph tags | %d |\n", $count->(sub { !$_[0]{og_tags} });
printf $sm "| Missing Twitter/X card tags | %d |\n", $count->(sub { !$_[0]{twitter_tags} });
printf $sm "| JSON-LD invalid | %d |\n", $count->(sub { $_[0]{jsonld} eq 'INVALID' });
printf $sm "| JSON-LD with Saturday hours | %d |\n", $count->(sub { $_[0]{ld_saturday} });
printf $sm "| Header without a Contact link (static HTML) | %d |\n", $count->(sub { $_[0]{nav_contact} eq 'NO' });
printf $sm "| Header without a Consultation link (static HTML) | %d |\n", $count->(sub { $_[0]{nav_consult} eq 'NO' });
printf $sm "| Header without Remote Support (static HTML) | %d |\n", $count->(sub { $_[0]{nav_remote} eq 'NO' });
printf $sm "| Pages whose CTAs carry service context | %d |\n", $count->(sub { $_[0]{cta_with_service} });
printf $sm "| Images without width/height | %d |\n", eval { my $n = 0; $n += $_->{imgs_no_size} for @pages; $n };
printf $sm "| Pages with 'Assesment' typo | %d |\n", $count->(sub { $_[0]{spelling} });
printf $sm "| Paragraphs repeated on 3+ pages | %d |\n", scalar @repeat;
close $sm;
print "audit: ", scalar(@rows), " files, ", scalar(@broken), " broken refs, ", scalar(@repeat), " repeated paragraphs -> $out\n";
