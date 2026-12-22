#!/usr/bin/env perl
# scripts/verify.pl - the one local command to run before a release. Core Perl only.
#
#   perl scripts/verify.pl                    static checks (no network, no browser)
#   perl scripts/verify.pl --browser http://127.0.0.1:8080
#                                             also crawl that preview over HTTP (scripts/qa/crawl.pl)
#                                             and run every scripts/qa/scenarios-*.json suite in
#                                             headless Chrome against it; start it first with
#                                             perl scripts/serve.pl --port 8080
#                                             add --out DIR to keep each suite's JSON results
#                                             (browser-<suite>.json) instead of a temp folder
#   perl scripts/verify.pl --list-claims      print the response-time claims found on the pages
#                                             (to review them before updating known-claims.json)
#
# Fails (exit 1) on:
#   - build output out of date, or a build error (unknown service/industry/group ids, lead links
#     with unsupported parameters or unknown service ids, llms.txt drift)   [scripts/build.pl --check]
#   - broken internal links or assets, redirect stubs pointing at missing pages [scripts/audit.pl]
#   - a page without lang, charset, viewport, title, description (50-160 chars), canonical,
#     og:title/description/url/image/type, twitter:card, exactly one H1, or a #webpage JSON-LD node
#   - invalid JSON-LD; canonical, og:url or WebPage url that differs from the page's own URL;
#     duplicate canonicals, titles or descriptions
#   - sitemap.xml listing a missing, duplicate or non-canonical URL, or missing an indexable page
#   - placeholder content ({{ }}, lorem ipsum, TODO, TBD, FIXME, "coming soon", example.com,
#     555-01xx numbers outside form placeholder attributes)
#   - opening hours, phone numbers or email addresses that differ from data/company.json
#   - a response-time/SLA sentence (on a page, or in a message a site script shows, such as the
#     form success message) that is not registered in scripts/qa/known-claims.json
#   - a missing conversion path: header Contact/Consultation/Remote Support links, footer phone and
#     email, the lead forms and their fields, the consent-gated scheduler and its direct link, the
#     Remote Support portal link
#   - analytics, CRM or scheduler code loaded outside assets/js/consent.js (consent bypass or
#     double firing), or anything that looks like a private API token in a tracked file
#   - an <img> without width, height or alt
# Warnings (exit 0) list claims that are registered but still await owner approval.
use strict;
use warnings;
use utf8;
use JSON::PP;
use Encode ();
use FindBin ();
use File::Spec;
use File::Temp qw(tempdir);
use Getopt::Long qw(GetOptions);

binmode STDOUT, ':utf8';
my ($browser, $list_claims, $keep) = ('', 0, '');
GetOptions('browser=s' => \$browser, 'list-claims' => \$list_claims, 'out=s' => \$keep)
  or die "usage: perl scripts/verify.pl [--browser URL [--out DIR]] [--list-claims]\n";
if ($keep) {    # keep the browser suite results (JSON) in DIR instead of a deleted temp folder
  $keep = File::Spec->rel2abs($keep);
  -d $keep or mkdir $keep or die "cannot create $keep: $!\n";
}
chdir "$FindBin::Bin/.." or die "cannot cd to repo root: $!\n";

my (@fail, @warn);
sub fail { push @fail, join('', @_) }
sub warn_ { push @warn, join('', @_) }
sub slurp { my $f = shift; open my $h, '<:raw', $f or die "$f: $!\n"; local $/; my $c = <$h>; close $h; utf8::decode($c); $c }
sub attr  { my ($tag, $n) = @_; $tag =~ /\b\Q$n\E\s*=\s*"([^"]*)"/i ? $1 : undef }
my %ent = (nbsp => ' ', amp => '&', ndash => '–', mdash => '—', rsquo => '’', lsquo => '‘', rdquo => '”',
           ldquo => '“', middot => '·', hellip => '…', rarr => '→', quot => '"', lt => '<', gt => '>', apos => "'");
# Visible text. With $blocks set, the end of each block element becomes U+E000 so a caller can
# split the text into blocks as well as sentences.
sub text {
  my ($s, $blocks) = @_;
  $s //= '';
  my $brk = $blocks ? "\x{E000}" : ' ';
  $s =~ s/<(script|style|template)\b.*?<\/\1>//gis;
  $s =~ s/<br\s*\/?>/$brk/gi;
  $s =~ s/<\/(?:p|li|h[1-6]|div|td|th|dt|dd|section|article|button|header|footer|nav|main|ul|ol)>/$brk/gi;
  $s =~ s/<\/span>/ /gi;
  $s =~ s/<[^>]+>//g;
  $s =~ s/&#x([0-9a-f]+);/chr hex $1/gei; $s =~ s/&#(\d+);/chr $1/ge;
  $s =~ s/&(\w+);/exists $ent{$1} ? $ent{$1} : "&$1;"/ge;
  $s =~ s/\x{a0}/ /g; $s =~ s/[ \t\r\n\f]+/ /g; $s =~ s/ ?\x{E000} ?/\x{E000}/g; $s =~ s/^ | $//g;
  return $s;
}

my @tracked = split /\n/, `git ls-files --cached --others --exclude-standard`;
my %tracked = map { $_ => 1 } @tracked;
my $company = JSON::PP->new->decode(slurp("data/company.json"));
my $known   = -f "scripts/qa/known-claims.json" ? JSON::PP->new->decode(slurp("scripts/qa/known-claims.json")) : {};
my $base    = 'https://corstar.com/';
my @html    = sort grep { /\.html$/ } @tracked;
my (%page, %stub);
for my $f (@html) { my $h = slurp($f); if ($h =~ /http-equiv="refresh"/i) { $stub{$f} = $h } else { $page{$f} = $h } }

# ---------------------------------------------------------------- response-time claims
my $time_re = qr/\b\d+\s*(?:(?:–|-|to)\s*\d+\s*)?-?\s*(?:min(?:ute)?s?|hours?|business\s+(?:hours?|days?))\b|\b(?:one|two|four)\s+business\s+(?:hours?|days?)\b|\b\d+min\b/i;
my $sla_re  = qr/respon|addressed|resolv|dispatch|on-?site|turnaround|answer(?:ed)?\s+within|follow[\s-]*up|get\s+back\s+to\s+you|repl(?:y|ies)\s+within|call\s+you\s+back|\bRTO\b|\bRPO\b/i;
my @claims;
# Text that scripts put on the page (e.g. the form success message) counts too.
my %scripts;
for my $f (grep { m{^assets/js/[^/]+\.js$} } @tracked) {
  my $js = slurp($f);
  $js =~ s{^\s*//.*$}{}mg; $js =~ s{/\*.*?\*/}{}gs;              # comments are not visible text
  my @lit;
  while ($js =~ /(['"`])((?:\\.|(?!\1)[^\\])*)\1/gs) { (my $s = $2) =~ s/\\(.)/$1/g; push @lit, $s }
  $scripts{$f} = join "\x{E000}", @lit;
}
for my $f ((sort keys %page), (sort keys %scripts)) {
  next if $f eq '404.html';
  my $src = $page{$f} // $scripts{$f};
  my @parts = grep { /\S/ } split /\x{E000}+|(?<=[.!?]) +/, text($src, 1);
  # A statistic such as "30min" sits in its own block above its label: read them together.
  for (my $i = 0; $i < $#parts; $i++) { splice(@parts, $i, 2, "$parts[$i] $parts[$i + 1]") if $parts[$i] =~ /^\d+\s*(?:min(?:ute)?s?|hours?|hrs?)$/i }
  for my $sent (@parts) {
    push @claims, [$f, $sent] if $sent =~ $time_re && $sent =~ $sla_re;
  }
}
if ($list_claims) { print "$_->[0]\t$_->[1]\n" for @claims; exit 0 }

# ---------------------------------------------------------------- 1. build --check
my $bout = `"$^X" scripts/build.pl --check --quiet 2>&1`;
if ($?) { fail("build.pl --check: $_") for grep { /\S/ } split /\n/, $bout; fail('build.pl --check exited non-zero') unless $bout =~ /\S/ }

# ---------------------------------------------------------------- 2. audit (links, stubs)
my $tmp = tempdir('corstar-verify-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $aout = `"$^X" scripts/audit.pl --out "$tmp" 2>&1`;
fail("audit.pl failed: $aout") if $?;
if (open my $lc, '<:utf8', "$tmp/link-check.tsv") {
  <$lc>; while (my $l = <$lc>) { chomp $l; my ($src, $ref, $res) = split /\t/, $l; fail("broken link in $src: $ref ($res)") }
}
if (open my $inv, '<:utf8', "$tmp/page-inventory.tsv") {
  my @c = split /\t/, scalar(<$inv>) =~ s/\r?\n$//r; my %ix; @ix{@c} = 0 .. $#c;
  while (my $l = <$inv>) { chomp $l; my @v = split /\t/, $l, -1; fail("redirect stub $v[$ix{path}] points at a missing page: $v[$ix{redirect_ok}]") if ($v[$ix{redirect_ok}] // '') =~ /^NO/ }
}

# ---------------------------------------------------------------- 3. metadata, JSON-LD, images
my (%canon_of, %by_canon, %by_title, %by_desc, @indexable);
for my $f (sort keys %page) {
  my $h = $page{$f};
  my $is404 = $f eq '404.html';
  my $want = $f eq 'index.html' ? $base : $base . $f;
  fail("$f: <html> has no lang") unless $h =~ /<html\b[^>]*\blang="[a-z]{2}/i;
  fail("$f: no meta charset") unless $h =~ /<meta\s+charset=/i;
  fail("$f: no meta viewport") unless $h =~ /<meta\s+name="viewport"/i;
  my ($title) = $h =~ /<title>(.*?)<\/title>/is; $title = text($title);
  fail("$f: empty <title>") if $title eq '';
  my ($desc) = $h =~ /<meta\s+name="description"\s+content="([^"]*)"/i; $desc = text($desc);
  fail("$f: meta description missing or not 50-160 characters (" . length($desc) . ")") if length($desc) < 50 || length($desc) > 160;
  my @h1 = $h =~ /<h1\b/gi; fail("$f: " . scalar(@h1) . " H1 elements (want 1)") unless @h1 == 1;
  my $robots = $h =~ /<meta\s+name="robots"\s+content="([^"]*)"/i ? $1 : '';
  if ($is404) { fail("404.html must be noindex") unless $robots =~ /noindex/; }
  else {
    my ($canon) = $h =~ /<link\s+rel="canonical"\s+href="([^"]*)"/i;
    if (!$canon) { fail("$f: no canonical") }
    elsif ($canon ne $want) { fail("$f: canonical $canon, expected $want") }
    else { $canon_of{$f} = $canon; push @{ $by_canon{$canon} }, $f }
    for my $p (qw(og:title og:description og:url og:image og:type)) { fail("$f: missing $p") unless $h =~ /<meta\s+property="\Q$p\E"\s+content="[^"]+"/i }
    my ($ogurl) = $h =~ /<meta\s+property="og:url"\s+content="([^"]*)"/i;
    fail("$f: og:url $ogurl differs from canonical") if $ogurl && $canon && $ogurl ne $canon;
    my ($ogimg) = $h =~ /<meta\s+property="og:image"\s+content="([^"]*)"/i;
    if ($ogimg) { (my $p = $ogimg) =~ s{^\Q$base\E}{}; $p =~ s/%20/ /g; fail("$f: og:image $ogimg is not a file in the site") unless $ogimg =~ /^\Q$base\E/ && $tracked{$p} }
    fail("$f: missing twitter:card") unless $h =~ /<meta\s+name="twitter:card"\s+content="[^"]+"/i;
    push @{ $by_title{$title} }, $f; push @{ $by_desc{$desc} }, $f;
    push @indexable, $f unless $robots =~ /noindex/;
    my $webpage = 0;
    for my $blk ($h =~ /<script\s+type="application\/ld\+json">(.*?)<\/script>/gis) {
      my $d = eval { JSON::PP->new->decode($blk) };
      if (!$d) { fail("$f: invalid JSON-LD (" . ($@ =~ s/\s+at \S+ line.*//sr) . ")"); next }
      my @nodes = ref $d eq 'HASH' && $d->{'@graph'} ? @{ $d->{'@graph'} } : ref $d eq 'ARRAY' ? @$d : ($d);
      for my $n (grep { ref $_ eq 'HASH' } @nodes) {
        next unless ($n->{'@id'} // '') =~ /#webpage$/;
        $webpage++;
        fail("$f: WebPage url $n->{url} differs from canonical") if $canon && ($n->{url} // '') ne $canon;
      }
    }
    fail("$f: no #webpage JSON-LD node") unless $webpage;
  }
  for my $img ($h =~ /<img\b[^>]*>/gi) {
    my $src = attr($img, 'src') // '?';
    fail("$f: <img src=\"$src\"> has no width/height") unless defined attr($img, 'width') && defined attr($img, 'height');
    fail("$f: <img src=\"$src\"> has no alt attribute") unless defined attr($img, 'alt');
  }
}
for my $c (sort keys %by_canon) { fail("duplicate canonical $c: @{ $by_canon{$c} }") if @{ $by_canon{$c} } > 1 }
for my $t (sort keys %by_title) { fail("duplicate title '$t': @{ $by_title{$t} }") if @{ $by_title{$t} } > 1 }
for my $d (sort keys %by_desc)  { fail("duplicate description on @{ $by_desc{$d} }") if @{ $by_desc{$d} } > 1 }

# ---------------------------------------------------------------- 4. sitemap
{
  my $sm = slurp('sitemap.xml');
  my @locs = $sm =~ /<loc>([^<]+)<\/loc>/g;
  my (%seen, %file_of); $file_of{ $canon_of{$_} } = $_ for keys %canon_of;
  for my $l (@locs) {
    fail("sitemap: duplicate $l") if $seen{$l}++;
    fail("sitemap: $l is not the canonical URL of any page") unless $file_of{$l};
  }
  for my $f (@indexable) { fail("sitemap: indexable page $f ($canon_of{$f}) is missing") if $canon_of{$f} && !$seen{ $canon_of{$f} } }
}

# ---------------------------------------------------------------- 5. placeholders
my @content = ((sort keys %page), (sort keys %stub), grep { $tracked{$_} } ('llms.txt', 'sitemap.xml', 'robots.txt', glob('data/*.json')));
for my $f (@content) {
  my $c = slurp($f);
  (my $scan = $c) =~ s/<!--.*?-->//gs;
  for my $re (qr/\{\{\s*[\w.]+\s*\}\}/, qr/lorem ipsum/i, qr/\bTODO\b/, qr/\bFIXME\b/, qr/\bTBD\b/, qr/coming soon/i, qr/\bexample\.(?:com|org)\b/i) {
    while ($scan =~ /$re/g) { my $at = substr($scan, $-[0] < 40 ? 0 : $-[0] - 40, 90); $at =~ s/\s+/ /g; fail("$f: placeholder content near '$at'") }
  }
  (my $noph = $scan) =~ s/\bplaceholder="[^"]*"//g;
  fail("$f: fictional 555-01xx number outside a form placeholder") if $noph =~ /555[-. ]01\d\d/;
}

# ---------------------------------------------------------------- 6. company facts
my $tel_digits = $company->{telephone} =~ s/\D//gr;              # 19143472700
my %hours_ok = map { lc($_->{display} =~ s/\s+//gr) => 1 } @{ $company->{openingHours} };
my %email_ok = map { lc($_) => 1 } ($company->{email}, @{ $known->{emails} || [] });
sub norm_time { my ($h, $m, $ap) = @_; sprintf('%d:%02d%s', $h, $m // 0, lc $ap) }
for my $f (sort keys %page) {
  my $h = $page{$f};
  my $t = text($h);
  while ($t =~ /\b(\d{1,2})(?::(\d\d))?\s?([ap])\.?m\.?\s*(?:–|-|to)\s*(\d{1,2})(?::(\d\d))?\s?([ap])\.?m\.?/gi) {
    my $range = norm_time($1, $2, $3 . 'm') . '–' . norm_time($4, $5, $6 . 'm');
    fail("$f: hours '$&' do not match data/company.json openingHours") unless $hours_ok{ lc $range };
  }
  fail("$f: weekend hours listed ('$&') but data/company.json has none")
    if !grep({ grep { /Saturday|Sunday/ } @{ $_->{days} } } @{ $company->{openingHours} }) && $t =~ /\b(?:Saturday|Sunday)s?\b[^.]{0,40}?\d{1,2}(?::\d\d)?\s?[ap]\.?m/i;
  (my $noph = $h) =~ s/\bplaceholder="[^"]*"//g;
  for my $num (text($noph) =~ /(?<![\d-])(\(?\d{3}\)?[ .-]\d{3}[ .-]\d{4})(?![\d-])/g) {
    my $d = '1' . ($num =~ s/\D//gr);
    fail("$f: phone number $num differs from data/company.json") unless $d eq $tel_digits;
  }
  for my $tel ($h =~ /href="tel:([^"]+)"/gi) { fail("$f: tel: link $tel differs from data/company.json") unless ($tel =~ s/\D//gr) eq $tel_digits }
  for my $m ($h =~ /href="mailto:([^"?]+)/gi) { fail("$f: mailto $m is not a known company address") unless $email_ok{ lc $m } }
}
my %reg = map { ("$_->{page}\t" . ($_->{text} =~ s/\s+/ /gr)) => $_ } @{ $known->{responseTimes} || [] };
my %found;
for my $c (@claims) {
  my $k = "$c->[0]\t$c->[1]";
  $found{$k} = 1;
  if (my $r = $reg{$k}) { warn_("$c->[0]: response-time claim awaiting owner approval ($r->{ref}): \"$c->[1]\"") if $r->{ref} && $r->{status} ne 'approved' }
  else { fail("$c->[0]: response-time claim not in scripts/qa/known-claims.json (check it against the approved SLA, then register it): \"$c->[1]\"") }
}
for my $k (sort keys %reg) { warn_("known-claims.json entry no longer on the site: " . ($k =~ s/\t/: /r)) unless $found{$k} }

# ---------------------------------------------------------------- 7. conversion paths
my $book   = $company->{bookings}{url};
my $portal = $company->{remoteSupport}{portal};
for my $f (sort keys %page) {
  my $h = $page{$f};
  my ($hdr) = $h =~ /<header\b.*?<\/header>/is ? ($&) : ('');
  for my $p (qw(contact.html consultation.html remote-support.html)) { fail("$f: header has no link to $p") unless $hdr =~ /href="[^"]*\Q$p\E"/ }
  # The two header buttons exist twice: in the desktop bar and inside the mobile menu.
  my ($desk) = $hdr =~ /<div class="nav__cta">(.*?)<\/div>/s;
  my ($mob)  = $hdr =~ /<li class="nav__cta-mobile">(.*?)<\/li>/s;
  for ([desktop => $desk], [mobile => $mob]) {
    my ($where, $blk) = @$_;
    for my $p (qw(consultation.html remote-support.html)) { fail("$f: $where header buttons have no link to $p") unless defined $blk && $blk =~ /href="[^"]*\Q$p\E"/ }
  }
  # The site footer, not a <footer> inside a testimonial quote. The 404 page has
  # no site footer by design (header only), so it is exempt.
  my ($ftr) = $h =~ /<footer\b[^>]*role="contentinfo".*?<\/footer>/is ? ($&) : ('');
  if ($f ne '404.html') {
    fail("$f: footer has no tel: link") unless $ftr =~ /href="tel:/;
    fail("$f: footer has no mailto: link") unless $ftr =~ /href="mailto:/;
  }
  fail("$f: the scheduler URL is in an active src attribute (must wait for consent)") if $h =~ /(?<![\w-])src="\Q$book\E/;
  for my $s ($h =~ /<script\b[^>]*\bsrc="([^"]+)"/gi) {
    fail("$f: third-party script $s is loaded outside consent.js") if $s =~ m{^(?:https?:)?//}i;
  }
  for my $form ($h =~ /<form\b.*?<\/form>/gis) {
    next unless $form =~ /data-lead-form/;
    my %names = map { (attr($_, 'name') // '') => 1 } $form =~ /<(?:input|select|textarea)\b[^>]*>/gi;
    # service_interest is optional on general forms (docs/lead-flow.md); contact.html must have it.
    for my $n (qw(name email message botcheck access_key subject form_id conversion_type source_page submission_id)) { fail("$f: lead form has no '$n' field") unless $names{$n} }
    fail("$f: contact form has no service_interest select") if $f eq 'contact.html' && $form !~ /<select\b[^>]*name="service_interest"/;
    fail("$f: lead form does not post to Web3Forms") unless $form =~ /<form\b[^>]*action="https:\/\/api\.web3forms\.com\/submit"/;
  }
}
fail('contact.html: no lead form') unless ($page{'contact.html'} // '') =~ /<form\b[^>]*data-lead-form/;
{
  my $c = $page{'consultation.html'} // '';
  fail('consultation.html: no consent-gated scheduler placeholder') unless $c =~ /data-consent-embed="appointmentScheduling"\s+data-src="\Q$book\E"/;
  fail('consultation.html: no direct link to the scheduler') unless $c =~ /<a\b[^>]*href="\Q$book\E"/;
  fail('consultation.html: scheduler iframe in static HTML') if $c =~ /<iframe\b/i;
  fail('remote-support.html: no link to the Remote Support portal') unless ($page{'remote-support.html'} // '') =~ /href="\Q$portal\E"/;
}

# ---------------------------------------------------------------- 8. tracking IDs and secrets
{
  my %ids = ('G-KRHBHXTBMJ' => 'Google Analytics', '246992600' => 'HubSpot portal');
  for my $f (grep { /\.(?:html|js)$/ } @tracked) {
    next if $f =~ m{^(?:docs|scripts)/};
    my $c = slurp($f);
    for my $id (keys %ids) { fail("$f: $ids{$id} id $id appears outside assets/js/consent.js (double firing risk)") if $f ne 'assets/js/consent.js' && index($c, $id) >= 0 }
    fail("$f: Google tag or HubSpot loader outside consent.js") if $f ne 'assets/js/consent.js' && $c =~ /googletagmanager\.com\/gtag|js\.hs-scripts\.com|js\.hs-analytics\.net/;
  }
  my $secret = qr/\bpat-(?:na|eu)\d-[0-9a-f]{8}-|hapi[k]ey=|\bAKIA[0-9A-Z]{16}\b|-----BEGIN [A-Z ]*PRIVATE KEY-----|\bxox[abprs]-[0-9A-Za-z-]{10,}|\bghp_[A-Za-z0-9]{30,}|\bgithub_pat_[A-Za-z0-9_]{30,}|\bsk-[A-Za-z0-9]{32,}|Bearer\s+[A-Za-z0-9._-]{30,}/;
  for my $f (@tracked) {
    next if $f =~ /\.(?:png|jpe?g|webp|gif|ico|woff2?|pdf)$/i || !-f $f;
    my $c = slurp($f);
    fail("$f: looks like it contains a private API token or key") if $c =~ $secret;
  }
}

# ---------------------------------------------------------------- 9. browser suites (optional)
if ($browser) {
  # HTTP crawl of the preview: exact status of every internal URL, fragments, canonicals, stubs.
  print "crawl $browser ...\n";
  fail('crawl found broken internal links or canonical problems (see the lines above)')
    if system($^X, 'scripts/qa/crawl.pl', '--base', $browser) != 0;
  # scripts/qa/live-*.json are opt-in checks that contact real services; they are not run here.
  my @suites = sort glob('scripts/qa/scenarios-*.json');
  for my $s (@suites) {
    (my $name = $s) =~ s{.*/scenarios-|\.json$}{}g;
    my $out = File::Spec->catfile($keep || $tmp, "browser-$name.json");
    print "browser suite $name ...\n";
    my $r = system('powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'scripts/qa/browser-check.ps1',
                   '-Scenarios', $s, '-Out', $out, '-BaseUrl', $browser);
    fail("browser suite $s failed (see the lines above)") if $r != 0;
  }
}

# ---------------------------------------------------------------- report
print "WARN  $_\n" for @warn;
print "FAIL  $_\n" for @fail;
printf "verify: %d page(s), %d redirect stub(s), %d failure(s), %d warning(s)%s\n",
  scalar(keys %page), scalar(keys %stub), scalar(@fail), scalar(@warn), $browser ? " (browser suites against $browser)" : '';
exit(@fail ? 1 : 0);
