#!/usr/bin/env perl
# scripts/build.pl - regenerate the shared parts of the static site from data/*.json
#
#   perl scripts/build.pl            write the changes into the HTML files
#   perl scripts/build.pl --check    change nothing; exit 1 if any file is out of date (for CI)
#   perl scripts/build.pl --date YYYY-MM-DD   date to stamp on pages whose content changed
#
# The site stays plain static HTML: this script runs before a commit, never on the server.
# It owns these regions of every page and rewrites them in place:
#   site-header, site-footer      <- data/navigation.json, data/services.json, data/industries.json, data/company.json
#   social-meta                   <- the page's own <title>, meta description and canonical, plus data/company.json
#   shared JSON-LD nodes          <- data/company.json (#organization, #localbusiness, #website)
#   page JSON-LD nodes            <- the page's <title>/meta description (#webpage) and data/services.json (#service);
#                                    the BreadcrumbList's last item is checked against the visible breadcrumb
#   ?v= asset fingerprints        <- MD5 of each CSS/JS file, so browsers fetch changed files
#   service-directory, industry-directory, service-options, related-services (only where a page has the markers)
# and writes these files outright:
#   sitemap.xml                   <- data/pages.json (lastmod moves only when a page's visible <main> text changes)
#   legacy redirect stubs         <- data/redirects.json
# Requires only core Perl (5.14+): JSON::PP, Digest::MD5, Encode.
use strict;
use warnings;
use utf8;
use Encode ();
use JSON::PP ();
use Digest::MD5 qw(md5_hex);
use Getopt::Long qw(GetOptions);
use POSIX qw(strftime);
use FindBin ();
use File::Path qw(make_path);
use File::Basename qw(dirname);

my ($check, $date, $quiet);
GetOptions('check' => \$check, 'date=s' => \$date, 'quiet' => \$quiet)
  or die "usage: perl scripts/build.pl [--check] [--date YYYY-MM-DD] [--quiet]\n";
$date //= strftime('%Y-%m-%d', localtime);
die "--date must be YYYY-MM-DD\n" unless $date =~ /^\d{4}-\d{2}-\d{2}$/;
chdir "$FindBin::Bin/.." or die "cannot cd to repo root: $!";

binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

# ---------------------------------------------------------------- file helpers
sub read_text {
  my ($path) = @_;
  open my $fh, '<:raw', $path or die "read $path: $!\n";
  local $/;
  my $bytes = <$fh>;
  close $fh;
  my $text = Encode::decode('UTF-8', $bytes, Encode::FB_CROAK);
  $text =~ s/\r\n?/\n/g;
  return $text;
}

my (@changed, @errors, %pending);
# Writes are staged and only flushed when the whole build succeeds, so a data
# error never leaves the site half-regenerated.
sub put_text {
  my ($path, $text) = @_;
  my $old = -e $path ? read_text($path) : undef;
  return if defined $old && $old eq $text;
  push @changed, $path;
  $pending{$path} = $text;
}
sub flush_writes {
  for my $path (@changed) {
    my $dir = dirname($path);
    make_path($dir) unless -d $dir;
    open my $fh, '>:raw', $path or die "write $path: $!\n";
    print $fh Encode::encode('UTF-8', $pending{$path});
    close $fh;
  }
}

my $json_in = JSON::PP->new->relaxed;
sub load_json { return $json_in->decode(read_text($_[0])) }

sub esc {
  my ($s) = @_;
  $s =~ s/&/&amp;/g;
  $s =~ s/</&lt;/g;
  $s =~ s/>/&gt;/g;
  $s =~ s/"/&quot;/g;
  return $s;
}
# Escape bare ampersands in text that may already contain entities.
sub esc_attr_text {
  my ($s) = @_;
  $s =~ s/&(?![A-Za-z][A-Za-z0-9]*;|#[0-9]+;|#x[0-9A-Fa-f]+;)/&amp;/g;
  $s =~ s/"/&quot;/g;
  $s =~ s/</&lt;/g;
  return $s;
}
# HTML text (tags and entities) -> plain text, for JSON-LD values. Core Perl has
# no HTML::Entities, so this knows the entities the site actually uses.
my %entity = (amp => '&', lt => '<', gt => '>', quot => '"', apos => "'", nbsp => "\x{a0}",
  mdash => "\x{2014}", ndash => "\x{2013}", rsquo => "\x{2019}", lsquo => "\x{2018}",
  rdquo => "\x{201d}", ldquo => "\x{201c}", hellip => "\x{2026}", middot => "\x{b7}", rarr => "\x{2192}", copy => "\x{a9}");
sub plain_text {
  my ($s) = @_;
  $s =~ s/<[^>]*>//g;
  $s =~ s/&#x([0-9A-Fa-f]+);/chr hex $1/ge;
  $s =~ s/&#([0-9]+);/chr $1/ge;
  $s =~ s/&([A-Za-z]+);/exists $entity{$1} ? $entity{$1} : "&$1;"/ge;
  $s =~ s/\s+/ /g;
  $s =~ s/^ | $//g;
  return $s;
}

# ---------------------------------------------------------------- data
my $company   = load_json('data/company.json');
my $svcdata   = load_json('data/services.json');
my $inddata   = load_json('data/industries.json');
my $nav       = load_json('data/navigation.json');
my $pagedata  = load_json('data/pages.json');
my $redirdata = load_json('data/redirects.json');

my (%service, %group, %industry, %page_meta);
for my $g (@{ $svcdata->{groups} }) {
  push @errors, "duplicate group id $g->{id}" if $group{ $g->{id} }++;
  $group{ $g->{id} } = $g;
}
for my $s (@{ $svcdata->{services} }) {
  push @errors, "bad service id '$s->{id}'" unless $s->{id} =~ /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
  push @errors, "duplicate service id $s->{id}" if $service{ $s->{id} };
  push @errors, "service $s->{id}: unknown group $s->{group}" unless $group{ $s->{group} };
  push @errors, "service $s->{id}: page $s->{page} does not exist" unless -f $s->{page};
  $service{ $s->{id} } = $s;
}
for my $i (@{ $inddata->{industries} }) {
  push @errors, "duplicate industry id $i->{id}" if $industry{ $i->{id} };
  push @errors, "industry $i->{id}: page $i->{page} does not exist" unless -f $i->{page};
  $industry{ $i->{id} } = $i;
}
for my $p (@{ $pagedata->{pages} }) {
  push @errors, "pages.json: $p->{path} does not exist" unless -f $p->{path};
  $page_meta{ $p->{path} } = $p;
}
for my $g (values %group) {
  push @errors, "group $g->{id}: page $g->{page} does not exist" unless -f $g->{page};
}

# Expand {"expand": "services"|"industries"|"groups"} into one entry per record,
# in data order, so new records appear in menus without editing navigation.json.
sub expand_items {
  my ($list) = @_;
  my @out;
  for my $it (@$list) {
    my $what = $it->{expand};
    if (!defined $what)           { push @out, $it; }
    elsif ($what eq 'services')   { push @out, map { +{ service  => $_->{id} } } @{ $svcdata->{services} }; }
    elsif ($what eq 'industries') { push @out, map { +{ industry => $_->{id} } } @{ $inddata->{industries} }; }
    elsif ($what eq 'groups')     { push @out, map { +{ group    => $_->{id} } } @{ $svcdata->{groups} }; }
    else { push @errors, "navigation: unknown expand '$what'"; }
  }
  return \@out;
}

# Resolve a navigation entry to [label, site-root path].
sub resolve {
  my ($it) = @_;
  if (defined $it->{service}) {
    my $s = $service{ $it->{service} } or do { push @errors, "navigation: unknown service $it->{service}"; return ['?', '']; };
    return [ $it->{label} // $s->{navLabel} // $s->{name}, $s->{page} ];
  }
  if (defined $it->{group}) {
    my $g = $group{ $it->{group} } or do { push @errors, "navigation: unknown group $it->{group}"; return ['?', '']; };
    return [ $it->{label} // $g->{label}, $g->{page} ];
  }
  if (defined $it->{industry}) {
    my $i = $industry{ $it->{industry} } or do { push @errors, "navigation: unknown industry $it->{industry}"; return ['?', '']; };
    return [ $it->{label} // $i->{navLabel} // $i->{name}, $i->{page} ];
  }
  my $path = $it->{href} // '';
  (my $file = $path) =~ s/[?#].*//;
  push @errors, "navigation: link target $path does not exist" if $file ne '' && $path !~ m{^[a-z]+:} && !-f $file;
  return [ $it->{label}, $path ];
}

sub attrs_for {
  my ($it) = @_;
  my $a = '';
  $a .= qq{ data-cta="} . esc($it->{track}) . '"' if $it->{track};
  return $a;
}

# ---------------------------------------------------------------- page regions
sub link_href {
  my ($prefix, $path) = @_;
  return $path if $path =~ m{^[a-z]+:};
  return $prefix eq '/' ? "/$path" : "$prefix$path";
}

sub button_links {
  my ($prefix, $page, $list, $size) = @_;
  my @out;
  for my $b (@$list) {
    my ($label, $path) = @{ resolve($b) };
    my $style = $b->{style} // 'primary';
    my $cur = $path eq $page ? ' aria-current="page"' : '';
    push @out, sprintf('<a href="%s" class="btn btn--%s btn--%s"%s%s>%s</a>',
      esc(link_href($prefix, $path)), $style, $size, attrs_for($b), $cur, esc($label));
  }
  return @out;
}

sub render_header {
  my ($page, $prefix) = @_;
  my $logo = $company->{logo};
  my @o;
  push @o, '<header class="nav" role="banner">';
  push @o, '    <div class="nav__inner">';
  push @o, sprintf('      <a class="nav__logo" href="/"><img src="%s" alt="%s" width="%d" height="%d"></a>',
    link_href($prefix, $logo->{path}), esc($logo->{alt}), $logo->{width}, $logo->{height});
  # The menu button comes before the menu it opens, so Tab moves from the button
  # into the links. CSS (order) still draws it at the right-hand end.
  push @o, '      <button class="nav__toggle" type="button" aria-expanded="false" aria-label="Open menu" aria-controls="nav-menu">';
  push @o, '        <span></span><span></span><span></span>';
  push @o, '      </button>';
  push @o, '      <nav aria-label="Primary navigation">';
  push @o, '        <ul class="nav__links" id="nav-menu">';
  for my $item (@{ $nav->{header}{items} }) {
    if ($item->{items}) {
      my $menu_id = "nav-menu-$item->{id}";
      my (@links, $active);
      my @entries = ($item->{lead} ? ([ $item->{lead}, 1 ]) : ());
      push @entries, map { [ $_, 0 ] } @{ expand_items($item->{items}) };
      for my $e (@entries) {
        my ($it, $lead) = @$e;
        my ($label, $path) = @{ resolve($it) };
        my $cur = $path eq $page ? ' aria-current="page"' : '';
        $active = 1 if $cur;
        push @links, sprintf('              <li><a%s href="%s"%s%s>%s</a></li>',
          ($lead ? ' class="nav__dropdown-lead"' : ''), esc(link_href($prefix, $path)), attrs_for($it), $cur, esc($label));
      }
      push @o, '          <li class="nav__item nav__item--has-dropdown">';
      push @o, sprintf('            <button class="nav__dropdown-toggle" type="button" aria-expanded="false" aria-controls="%s"%s>%s <span class="nav__caret" aria-hidden="true">&#9662;</span></button>',
        $menu_id, ($active ? ' aria-current="true"' : ''), esc($item->{label}));
      push @o, sprintf('            <ul class="nav__dropdown" id="%s">', $menu_id);
      push @o, @links;
      push @o, '            </ul>';
      push @o, '          </li>';
    } else {
      my ($label, $path) = @{ resolve($item) };
      my $cur = $path eq $page ? ' aria-current="page"' : '';
      push @o, sprintf('          <li class="nav__item"><a href="%s"%s%s>%s</a></li>',
        esc(link_href($prefix, $path)), attrs_for($item), $cur, esc($label));
    }
  }
  my @cta = button_links($prefix, $page, $nav->{header}{cta}, 'sm');
  push @o, '          <li class="nav__cta-mobile">' . join('', @cta) . '</li>';
  push @o, '        </ul>';
  push @o, '      </nav>';
  push @o, '      <div class="nav__cta">';
  push @o, map { "        $_" } @cta;
  push @o, '      </div>';
  push @o, '    </div>';
  push @o, '  </header>';
  return join("\n", @o);
}

sub footer_list {
  my ($prefix, $list) = @_;
  my @o = ('          <ul>');
  for my $it (@{ expand_items($list) }) {
    my ($label, $path) = @{ resolve($it) };
    push @o, sprintf('          <li><a href="%s"%s>%s</a></li>', esc(link_href($prefix, $path)), attrs_for($it), esc($label));
  }
  push @o, '          </ul>';
  return @o;
}

my $copyright_year = (sort map { substr($_->{lastmod} // '', 0, 4) } @{ $pagedata->{pages} })[-1];

sub render_footer {
  my ($page, $prefix) = @_;
  my ($logo, $f, $a, $fn) = ($company->{logo}, $company->{footer}, $company->{address}, $nav->{footer});
  my @o;
  push @o, '<footer class="footer" role="contentinfo">';
  push @o, '    <div class="container">';
  push @o, '      <div class="footer__grid">';
  push @o, '        <div class="footer__brand">';
  push @o, sprintf('          <a class="nav__logo" href="/"><img src="%s" alt="%s" width="%d" height="%d"></a>',
    link_href($prefix, $logo->{path}), esc($logo->{alt}), $logo->{width}, $logo->{height});
  push @o, '          <p>' . esc($f->{tagline}) . '</p>';
  push @o, sprintf('          <a class="btn btn--ghost btn--sm footer__remote-support-link" href="%s"%s>Remote Support</a>',
    esc(link_href($prefix, $company->{remoteSupport}{page})), ($fn->{remoteSupportTrack} ? qq{ data-cta="$fn->{remoteSupportTrack}"} : ''));
  push @o, '        </div>';
  push @o, '        <div class="footer__col">';
  push @o, sprintf('          <div class="footer__title"><a href="%s">Services</a></div>', link_href($prefix, 'services/index.html'));
  push @o, footer_list($prefix, $fn->{services});
  push @o, '        </div>';
  push @o, '        <div class="footer__col">';
  push @o, sprintf('          <div class="footer__title"><a href="%s">Industries</a></div>', link_href($prefix, 'industries/index.html'));
  push @o, footer_list($prefix, $fn->{industries});
  push @o, '        </div>';
  push @o, '        <div class="footer__col">';
  push @o, '          <div class="footer__title">Contact</div>';
  push @o, '          <address class="footer__nap">';
  push @o, '            <span>' . esc($company->{legalName}) . '</span><br>';
  push @o, '            <span>' . esc($a->{streetAddress}) . '</span><br>';
  push @o, '            <span>' . esc("$a->{addressLocality}, $a->{addressRegion} $a->{postalCode}") . '</span><br>';
  push @o, sprintf('            <a href="%s">%s</a><br>', esc($company->{telephoneHref}), esc($company->{telephoneDisplay}));
  push @o, sprintf('            <a href="%s">%s</a><br>', esc($company->{emailHref}), esc($company->{email}));
  push @o, sprintf('            <a href="%s" target="_blank" rel="noopener">LinkedIn</a>', esc($company->{linkedin}));
  push @o, '          </address>';
  push @o, '          <div class="footer__title footer__title--stacked">Resources</div>';
  push @o, footer_list($prefix, $fn->{resources});
  push @o, '        </div>';
  push @o, '      </div>';
  push @o, '      <div class="footer__legal">';
  for my $it (@{ $fn->{legal} }) {
    my ($label, $path) = @{ resolve($it) };
    push @o, sprintf('        <a href="%s">%s</a>', esc(link_href($prefix, $path)), esc($label));
  }
  push @o, '        <button type="button" class="footer__legal-btn" data-consent-settings hidden>Cookie Settings</button>';
  push @o, '      </div>';
  push @o, '      <div class="footer__bottom">';
  push @o, sprintf('        <p>&copy; %s %s. All rights reserved.</p>', $copyright_year, esc($f->{copyrightName}));
  push @o, '        <p>' . esc($f->{credit}) . '</p>';
  push @o, '      </div>';
  push @o, '    </div>';
  push @o, '  </footer>';
  return join("\n", @o);
}

sub render_social_meta {
  my ($html, $page) = @_;
  my ($title) = $html =~ m{<title>(.*?)</title>}s;
  my ($desc)  = $html =~ m{<meta name="description" content="([^"]*)"};
  my ($canon) = $html =~ m{<link rel="canonical" href="([^"]*)"};
  unless (defined $title && defined $desc && defined $canon) {
    push @errors, "$page: social meta needs <title>, meta description and canonical";
    return undef;
  }
  my $img = $company->{shareImage};
  my @o = (
    '<meta property="og:type" content="website">',
    '<meta property="og:site_name" content="' . esc($company->{name}) . '">',
    '<meta property="og:locale" content="en_US">',
    '<meta property="og:title" content="' . esc_attr_text($title) . '">',
    '<meta property="og:description" content="' . esc_attr_text($desc) . '">',
    '<meta property="og:url" content="' . esc_attr_text($canon) . '">',
    '<meta property="og:image" content="' . $company->{url} . $img->{path} . '">',
    '<meta property="og:image:width" content="' . $img->{width} . '">',
    '<meta property="og:image:height" content="' . $img->{height} . '">',
    '<meta property="og:image:alt" content="' . esc($img->{alt}) . '">',
    '<meta name="twitter:card" content="summary_large_image">',
  );
  return join("\n  ", @o);
}

# Replace a marked region, or (first run) the first match of $fallback, which gains markers.
sub replace_region {
  my ($html, $name, $content, $fallback, $page) = @_;
  my $begin = "<!-- BEGIN:$name";
  my $end   = "<!-- END:$name -->";
  if (index($$html, $begin) >= 0) {
    return 1 if $$html =~ s{(\Q$begin\E[^\n]*-->)(?:\n(?:(?!\Q$end\E).)*?)?\n([ \t]*)\Q$end\E}{$1\n$2$content\n$2$end}s;
    push @errors, "$page: $name markers are malformed";
    return 0;
  }
  return 0 unless $fallback;
  my $note = "<!-- BEGIN:$name (generated by scripts/build.pl; edit data/*.json instead) -->";
  return 1 if $$html =~ s{^([ \t]*)$fallback}{$1$note\n$1$content\n$1$end}m;
  # Region starts mid-line (e.g. "</main>  <footer ..."): put it on its own lines.
  return 1 if $$html =~ s{[ \t]*$fallback}{\n  $note\n  $content\n  $end}m;
  push @errors, "$page: no $name region found";
  return 0;
}

# ---------------------------------------------------------------- JSON-LD
# Objects are written with a fixed key order so diffs stay readable.
sub O { return bless [@_], 'Ordered' }
my $scalar_json = JSON::PP->new->allow_nonref;
sub enc {
  my ($v, $ind) = @_;
  if (ref $v eq 'Ordered') {
    my @kv = @$v;
    my @parts;
    for (my $i = 0; $i < @kv; $i += 2) {
      push @parts, "$ind  " . $scalar_json->encode($kv[$i]) . ': ' . enc($kv[$i + 1], "$ind  ");
    }
    return "{\n" . join(",\n", @parts) . "\n$ind}";
  }
  if (ref $v eq 'ARRAY') {
    return '[]' unless @$v;
    return "[\n" . join(",\n", map { "$ind  " . enc($_, "$ind  ") } @$v) . "\n$ind]";
  }
  return $scalar_json->encode($v);
}

my $base_url = $company->{url};
my $logo_url = $base_url . $company->{logo}{path};
sub postal { my $a = $company->{address}; O('@type' => 'PostalAddress', map { ($_ => $a->{$_}) } qw(streetAddress addressLocality addressRegion postalCode addressCountry)) }
sub area   { [ map { O('@type' => $_->{type}, name => $_->{name}) } @{ $company->{areaServed} } ] }
sub hours  {
  [ map {
      my $d = $_->{days};
      O('@type' => 'OpeningHoursSpecification', dayOfWeek => (@$d == 1 ? $d->[0] : $d), opens => $_->{opens}, closes => $_->{closes})
    } @{ $company->{openingHours} } ]
}
my %shared_node = (
  "${base_url}#organization" => O(
    '@type' => 'Organization', '@id' => "${base_url}#organization",
    name => $company->{name}, legalName => $company->{legalName}, sameAs => $company->{sameAs}, url => $base_url,
    logo => O('@type' => 'ImageObject', url => $logo_url, width => 0 + $company->{logo}{width}, height => 0 + $company->{logo}{height}),
    foundingDate => $company->{foundingDate}, description => $company->{description}, address => postal(),
    email => $company->{email}, telephone => $company->{telephone}, areaServed => area(),
    contactPoint => [ O('@type' => 'ContactPoint', telephone => $company->{telephone}, email => $company->{email},
      contactType => 'customer support', areaServed => 'US', availableLanguage => 'English') ],
  ),
  "${base_url}#localbusiness" => O(
    '@type' => [ 'LocalBusiness', 'ProfessionalService' ], '@id' => "${base_url}#localbusiness",
    name => $company->{name}, url => $base_url, image => $logo_url, logo => $logo_url,
    telephone => $company->{telephone}, email => $company->{email}, foundingDate => $company->{foundingDate},
    priceRange => $company->{priceRange},
    geo => O('@type' => 'GeoCoordinates', latitude => 0 + $company->{geo}{latitude}, longitude => 0 + $company->{geo}{longitude}),
    description => $company->{description}, address => postal(), areaServed => area(),
    parentOrganization => O('@id' => "${base_url}#organization"),
    openingHoursSpecification => hours(),
  ),
  "${base_url}#website" => O(
    '@type' => 'WebSite', '@id' => "${base_url}#website", url => $base_url, name => $company->{name},
    description => $company->{description}, publisher => O('@id' => "${base_url}#organization"), inLanguage => 'en-US',
  ),
);

# Byte spans of each element of the "@graph" array in a JSON-LD block.
sub graph_spans {
  my ($json) = @_;
  return () unless $json =~ /"\@graph"\s*:\s*\[/g;
  my $pos = pos($json);
  my $len = length $json;
  my @spans;
  while ($pos < $len) {
    pos($json) = $pos;
    $json =~ /\G[\s,]*/gc;
    $pos = pos($json);
    last if substr($json, $pos, 1) eq ']';
    return () unless substr($json, $pos, 1) eq '{';
    my ($depth, $in_str, $start) = (0, 0, $pos);
    for (my $i = $pos; $i < $len; $i++) {
      my $c = substr($json, $i, 1);
      if ($in_str) { if ($c eq '\\') { $i++; next } $in_str = 0 if $c eq '"'; next }
      if ($c eq '"') { $in_str = 1; next }
      if ($c eq '{' || $c eq '[') { $depth++ }
      elsif ($c eq '}' || $c eq ']') {
        $depth--;
        if ($depth == 0) { push @spans, [ $start, $i - $start + 1 ]; $pos = $i + 1; last }
      }
    }
  }
  return @spans;
}

# Page-specific nodes kept in step with what the visitor sees:
#   #webpage  name/description = the page's <title> and meta description
#   #service  name/serviceType = the service name in data/services.json, description = meta description
# and the BreadcrumbList's last item must match the visible breadcrumb.
my %service_by_page = map { $_->{page} => $_ } @{ $svcdata->{services} };
sub page_nodes {
  my ($html, $page, $existing) = @_;
  my ($title) = $html =~ m{<title>(.*?)</title>}s;
  my ($desc)  = $html =~ m{<meta name="description" content="([^"]*)"};
  my ($canon) = $html =~ m{<link rel="canonical" href="([^"]*)"};
  return () unless defined $title && defined $desc && defined $canon;
  ($title, $desc) = map { plain_text($_) } $title, $desc;
  my %n;
  my $ref = sub { my ($v) = @_; ref $v eq 'HASH' && $v->{'@id'} ? O('@id' => $v->{'@id'}) : $v };
  if (my $wp = $existing->{"$canon#webpage"}) {
    $n{"$canon#webpage"} = O(
      '@type' => $wp->{'@type'}, '@id' => "$canon#webpage", url => $canon, name => $title, description => $desc,
      isPartOf => $ref->($wp->{isPartOf}), about => $ref->($wp->{about}), inLanguage => $wp->{inLanguage},
      ($wp->{breadcrumb} ? (breadcrumb => $ref->($wp->{breadcrumb})) : ()),
    );
  }
  if (my $s = $service_by_page{$page}) {
    push @errors, "$page: service page has no JSON-LD Service node ($canon#service)" unless $existing->{"$canon#service"};
    $n{"$canon#service"} = O(
      '@type' => 'Service', '@id' => "$canon#service", name => $s->{name}, serviceType => $s->{name}, description => $desc,
      url => $canon, provider => O('@id' => "${base_url}#localbusiness"), areaServed => area(),
    );
  }
  # The BreadcrumbList repeats the visible trail. Linked steps become items;
  # an unlinked middle step (e.g. "Resources", which has no page) is shown but not marked up.
  # Pages without a visible trail keep their hand-written Home > Page list.
  my ($visible) = $html =~ m{<p class="breadcrumb">(.*?)</p>}s;
  if ($existing->{"$canon#breadcrumb"} && defined $visible) {
    my @parts = split m{\s+/\s+}, $visible;
    my @items;
    for my $i (0 .. $#parts) {
      if ($i == $#parts) { push @items, [ plain_text($parts[$i]), $canon ]; last }
      my ($href) = $parts[$i] =~ /href="([^"]*)"/;
      push @items, [ plain_text($parts[$i]), abs_url($page, $href) ] if defined $href;
    }
    $n{"$canon#breadcrumb"} = O(
      '@type' => 'BreadcrumbList', '@id' => "$canon#breadcrumb",
      itemListElement => [ map { O('@type' => 'ListItem', position => $_ + 1, name => $items[$_][0], item => $items[$_][1]) } 0 .. $#items ],
    );
  }
  return %n;
}
# Site-root-relative or page-relative href -> absolute URL on the canonical host.
sub abs_url {
  my ($page, $href) = @_;
  return $base_url . substr($href, 1) if $href =~ m{^/};
  my @dir = split m{/}, $page;
  pop @dir;
  for my $seg (split m{/}, $href) {
    if    ($seg eq '..') { pop @dir }
    elsif ($seg ne '.')  { push @dir, $seg }
  }
  return $base_url . join('/', @dir);
}

sub update_jsonld {
  my ($html, $page) = @_;
  return unless $$html =~ m{(<script type="application/ld\+json">\n?)(.*?)(</script>)}s;
  my ($open_end, $json) = ($+[1], $2);
  my $decoded = eval { $json_in->decode($json) };
  if (!$decoded) { push @errors, "$page: JSON-LD does not parse: $@"; return }
  my @nodes = map { [ $_, $json_in->decode(substr($json, $_->[0], $_->[1])) ] } graph_spans($json);
  my %existing = map { (($_->[1]{'@id'} // '') => $_->[1]) } @nodes;
  my %page_node = page_nodes($$html, $page, \%existing);
  my %seen;
  for my $pair (reverse @nodes) {
    my ($span, $node) = @$pair;
    my $id = $node->{'@id'} // '';
    my $new = $shared_node{$id} // $page_node{$id};
    next unless $new;
    $seen{$id} = 1;
    my $line_start = rindex($json, "\n", $span->[0]) + 1;
    my $indent = substr($json, $line_start, $span->[0] - $line_start);
    $indent = '    ' if $indent =~ /\S/;
    substr($json, $span->[0], $span->[1]) = enc($new, $indent);
  }
  $json_in->decode($json);    # dies if the rewrite broke the block
  $$html =~ s{(<script type="application/ld\+json">\n?).*?(</script>)}{$1$json$2}s;
}

# ---------------------------------------------------------------- generated directories (opt-in by markers)
# Shortest relative link from one site-root path to another (same folder -> bare file name).
sub rel_href {
  my ($from, $to, $prefix) = @_;
  my ($from_dir) = $from =~ m{^(.*/)?[^/]*$};
  my ($to_dir, $to_file) = $to =~ m{^(.*/)?([^/]*)$};
  return $to_file if ($from_dir // '') eq ($to_dir // '');
  return link_href($prefix, $to);
}

sub render_service_directory {
  my ($page, $prefix) = @_;
  my @o;
  for my $g (@{ $svcdata->{groups} }) {
    for my $s (grep { $_->{group} eq $g->{id} } @{ $svcdata->{services} }) {
      my $href = rel_href($page, $s->{page}, $prefix);
      # The group label is skipped where it would only repeat the title ("AI Deployment & Management").
      my $group = index($s->{name}, $g->{label}) == 0 ? '' : sprintf('<p class="card__group">%s</p>', esc($g->{label}));
      push @o, sprintf('<div class="card animate" data-service-group="%s"><div class="card__icon" aria-hidden="true">%s</div>%s<h2><a class="card__title-link" href="%s">%s</a></h2><p>%s</p><a href="%s" class="card__link" aria-label="Learn more about %s">Learn more</a></div>',
        esc($g->{id}), $s->{icon}, $group, esc($href), esc($s->{name}), esc($s->{summary}), esc($href), esc($s->{name}));
    }
  }
  return join("\n          ", @o);
}

sub render_industry_directory {
  my ($page, $prefix) = @_;
  my @o;
  for my $i (@{ $inddata->{industries} }) {
    push @o, sprintf('<a href="%s" class="industry-card animate"><div class="industry-card__icon" aria-hidden="true">%s</div><h2>%s</h2><p>%s</p></a>',
      esc(rel_href($page, $i->{page}, $prefix)), $i->{icon}, esc($i->{navLabel} // $i->{name}), esc($i->{summary}));
  }
  return join("\n          ", @o);
}

# Cross-links between related services. The page chooses which, in the marker:
#   <!-- BEGIN:related-services ids="managed-security,compliance" (generated ...) -->
# Name, icon, summary and link come from data/services.json, so they never drift.
sub render_related_services {
  my ($page, $prefix, $ids) = @_;
  my @o;
  for my $id (split /\s*,\s*/, $ids) {
    my $s = $service{$id};
    if (!$s) { push @errors, "$page: related-services lists unknown service '$id'"; next }
    if ($s->{page} eq $page) { push @errors, "$page: related-services links the page to itself ($id)"; next }
    my $href = rel_href($page, $s->{page}, $prefix);
    push @o, sprintf('<div class="card animate"><div class="card__icon" aria-hidden="true">%s</div><h3><a class="card__title-link" href="%s">%s</a></h3><p>%s</p><a href="%s" class="card__link" aria-label="Learn more about %s">Learn more</a></div>',
      $s->{icon}, esc($href), esc($s->{name}), esc($s->{summary}), esc($href), esc($s->{name}));
  }
  push @errors, "$page: related-services region lists no services" unless @o;
  return join("\n          ", @o);
}

sub render_service_options {
  my @o = ('<option value="">Choose the closest match (optional)</option>');
  for my $g (@{ $svcdata->{groups} }) {
    push @o, sprintf('<optgroup label="%s">', esc($g->{label}));
    push @o, map { sprintf('  <option value="%s">%s</option>', esc($_->{id}), esc($_->{name})) }
      grep { $_->{group} eq $g->{id} } @{ $svcdata->{services} };
    push @o, '</optgroup>';
  }
  push @o, '<option value="not-sure">Not sure yet</option>';
  return join("\n                ", @o);
}

# ---------------------------------------------------------------- lead links
# Links into the lead pages may only carry parameters that assets/js/leads.js
# understands, with values it will accept. A typo here would silently drop the
# service context, so it fails the build instead.
my %lead_intents = map { $_ => 1 } qw(inquiry quote assessment callback);
my %lead_params  = (service => sub { $service{ $_[0] } || $_[0] eq 'not-sure' }, intent => sub { $lead_intents{ $_[0] } });
sub check_lead_links {
  my ($html, $page) = @_;
  while ($html =~ m{href="((?:\.\./)*(?:contact|consultation)\.html)\?([^"#]*)}g) {
    my ($target, $query) = ($1, $2);
    for my $pair (split /&amp;|&/, $query) {
      my ($k, $v) = split /=/, $pair, 2;
      $v //= '';
      if    (!$lead_params{$k})          { push @errors, "$page: link to $target has unsupported parameter '$k'" }
      elsif (!$lead_params{$k}->($v))    { push @errors, "$page: link to $target has unknown $k '$v'" }
    }
  }
}

# ---------------------------------------------------------------- pages
sub main_text_hash {
  my ($html) = @_;
  my ($m) = $html =~ m{<main[^>]*>(.*)</main>}s;
  $m //= '';
  $m =~ s/<[^>]*>/ /g;
  $m =~ s/\s+/ /g;
  return md5_hex(Encode::encode('UTF-8', $m));
}

my %asset_version;
sub asset_version {
  my ($path) = @_;
  return $asset_version{$path} //= do {
    if (-f $path) { substr(md5_hex(Encode::encode('UTF-8', read_text($path))), 0, 10) }
    else { push @errors, "missing asset $path"; 'missing' }
  };
}

my $pages_changed = 0;
for my $p (@{ $pagedata->{pages} }) {
  my $page = $p->{path};
  next unless -f $page;
  my $html = read_text($page);
  my $depth = () = $page =~ m{/}g;
  my $prefix = $page eq '404.html' ? '/' : ('../' x $depth);

  replace_region(\$html, 'site-header', render_header($page, $prefix), qr{<header class="nav" role="banner">.*?</header>}s, $page);
  # The 404 page deliberately has no footer; every other page must have one.
  replace_region(\$html, 'site-footer', render_footer($page, $prefix), qr{<footer class="footer" role="contentinfo">.*?</footer>}s, $page) if $page ne '404.html';
  if ($html =~ m{<link rel="canonical"}) {
    my $meta = render_social_meta($html, $page);
    replace_region(\$html, 'social-meta', $meta,
      qr{<meta (?:property="og:|name="twitter:)[^\n]*(?:\n[ \t]*<meta (?:property="og:|name="twitter:)[^\n]*)*}, $page) if defined $meta;
  }
  update_jsonld(\$html, $page);
  replace_region(\$html, 'service-directory', render_service_directory($page, $prefix), undef, $page) if $html =~ /BEGIN:service-directory/;
  replace_region(\$html, 'industry-directory', render_industry_directory($page, $prefix), undef, $page) if $html =~ /BEGIN:industry-directory/;
  replace_region(\$html, 'service-options', render_service_options(), undef, $page) if $html =~ /BEGIN:service-options/;
  if ($html =~ /<!-- BEGIN:related-services ids="([^"]*)"/) {
    replace_region(\$html, 'related-services', render_related_services($page, $prefix, $1), undef, $page);
  }
  $html =~ s{(assets/(?:css|js)/[\w.-]+\.(?:css|js))\?v=[\w.-]+}{"$1?v=" . asset_version($1)}ge;
  check_lead_links($html, $page);

  # lastmod follows the visible main text, not the shared chrome.
  if (($p->{sitemap} // 1)) {
    my $hash = main_text_hash($html);
    if (!defined $p->{contentHash}) {
      $p->{contentHash} = $hash; $pages_changed = 1;
    } elsif ($p->{contentHash} ne $hash) {
      $p->{contentHash} = $hash; $p->{lastmod} = $date; $pages_changed = 1;
    }
  }
  put_text($page, $html);
}

# ---------------------------------------------------------------- redirect stubs
my %is_page = map { $_->{path} => 1 } @{ $pagedata->{pages} };
for my $r (@{ $redirdata->{redirects} }) {
  my ($from, $to) = @$r{qw(from to)};
  push @errors, "redirect $from: target $to is not a page in data/pages.json" unless $is_page{$to};
  push @errors, "redirect $from: source is also a real page" if $is_page{$from};
  next unless -f $to;
  my ($title) = read_text($to) =~ m{<title>(.*?)</title>}s;
  $title = esc_attr_text($title // $company->{name});
  my $url = ($to eq 'index.html' ? '' : $to);
  my $stub = <<"HTML";
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>$title</title>
  <link rel="canonical" href="$base_url$url">
  <meta http-equiv="refresh" content="0; url=/$url">
  <!-- Legacy URL. Generated by scripts/build.pl from data/redirects.json. -->
</head>
<body>
  <p>This page has moved to <a href="/$url">$title</a>.</p>
  <script>window.location.replace('/$url' + window.location.search + window.location.hash);</script>
</body>
</html>
HTML
  put_text($from, $stub);
}

# ---------------------------------------------------------------- sitemap
{
  my @o = ('<?xml version="1.0" encoding="UTF-8"?>', '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">',
    '  <!-- Generated by scripts/build.pl from data/pages.json. Every URL here is a real page that returns 200',
    '       and canonicalises to itself. Redirect stubs (data/redirects.json) and /404.html are excluded.',
    '       lastmod is the date the page\'s visible main content last changed. -->');
  for my $sec (@{ $pagedata->{sections} }) {
    my @rows = grep { ($_->{section} // '') eq $sec->{id} && ($_->{sitemap} // 1) } @{ $pagedata->{pages} };
    next unless @rows;
    push @o, '', "  <!-- $sec->{label} -->";
    for my $r (@rows) {
      my $loc = $r->{path} eq 'index.html' ? $base_url : $base_url . $r->{path};
      push @o, sprintf('  <url><loc>%s</loc><lastmod>%s</lastmod><changefreq>%s</changefreq><priority>%s</priority></url>',
        $loc, $r->{lastmod}, $r->{changefreq}, $r->{priority});
    }
  }
  push @o, '', '</urlset>', '';
  put_text('sitemap.xml', join("\n", @o));
}

# ---------------------------------------------------------------- llms.txt
# llms.txt is written by hand, but it must list every service and industry
# page, link only to real pages (by their canonical URL, not index.html),
# and carry the full street address from data/company.json.
if (-f 'llms.txt') {
  my $llms = read_text('llms.txt');
  my %linked;
  while ($llms =~ m{\Q$base_url\E([^)\s]*)}g) {
    my $path = $1;
    $linked{$path} = 1;
    push @errors, "llms.txt: link $base_url$path is not a page in data/pages.json" unless $path eq '' || $is_page{$path};
    push @errors, "llms.txt: link $base_url$path should use the canonical URL without index.html" if $path =~ m{(?:^|/)index\.html$} && $path ne 'services/index.html' && $path ne 'industries/index.html';
  }
  for my $x (@{ $svcdata->{services} }, @{ $inddata->{industries} }) {
    push @errors, "llms.txt: does not list $x->{page}" unless $linked{ $x->{page} };
  }
  my $street = $company->{address}{streetAddress};
  push @errors, "llms.txt: address must match data/company.json ($street)" unless index($llms, $street) >= 0;
  push @errors, "llms.txt: contains the 'Assesment' typo" if $llms =~ /Assesment/;
}

# ---------------------------------------------------------------- pages.json (hashes and dates)
if ($pages_changed) {
  my @rows = map {
    my $r = $_;
    '    { ' . join(', ', map {
      my $k = $_;
      exists $r->{$k} ? sprintf('"%s": %s', $k, (defined $r->{$k} ? $scalar_json->encode($r->{$k}) : 'null')) : ()
    } qw(path section sitemap changefreq priority lastmod contentHash)) . ' }'
  } @{ $pagedata->{pages} };
  my $about = $scalar_json->encode($pagedata->{_about});
  my @secs = map { sprintf('    { "id": %s, "label": %s }', $scalar_json->encode($_->{id}), $scalar_json->encode($_->{label})) } @{ $pagedata->{sections} };
  put_text('data/pages.json', "{\n  \"_about\": $about,\n  \"sections\": [\n" . join(",\n", @secs) . "\n  ],\n  \"pages\": [\n" . join(",\n", @rows) . "\n  ]\n}\n");
}

# ---------------------------------------------------------------- report
if (@errors) {
  print STDERR "ERROR: $_\n" for @errors;
  exit 2;
}
if ($check) {
  if (@changed) {
    print "Out of date (run perl scripts/build.pl):\n", map { "  $_\n" } @changed;
    exit 1;
  }
  print "Build check passed: every generated region matches data/*.json.\n" unless $quiet;
  exit 0;
}
flush_writes();
print @changed ? ("Updated " . scalar(@changed) . " file(s):\n", map { "  $_\n" } @changed) : "Nothing to update.\n" unless $quiet;
