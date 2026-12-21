#!/usr/bin/env perl
# scripts/serve.pl - local preview server that behaves like GitHub Pages for this site.
#
#   perl scripts/serve.pl [--port 8080]     then open http://localhost:8080/
#
# Serves files from the repository root, maps "/dir/" to "/dir/index.html", answers unknown
# paths with 404.html and a 404 status, and only listens on 127.0.0.1. Core Perl only.
use strict;
use warnings;
use IO::Socket::INET;
use Getopt::Long qw(GetOptions);
use FindBin ();

my $port = 8080;
GetOptions('port=i' => \$port) or die "usage: perl scripts/serve.pl [--port N]\n";
my $root = "$FindBin::Bin/..";

my %type = (
  html => 'text/html; charset=utf-8', css => 'text/css; charset=utf-8', js => 'text/javascript; charset=utf-8',
  json => 'application/json', xml => 'application/xml', txt => 'text/plain; charset=utf-8', svg => 'image/svg+xml',
  png => 'image/png', jpg => 'image/jpeg', jpeg => 'image/jpeg', webp => 'image/webp', avif => 'image/avif',
  gif => 'image/gif', ico => 'image/x-icon', woff2 => 'font/woff2', woff => 'font/woff', pdf => 'application/pdf',
);

my $server = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => $port, Listen => 20, ReuseAddr => 1)
  or die "cannot listen on 127.0.0.1:$port: $!\n";
print "Serving $root at http://localhost:$port/ (Ctrl+C to stop)\n";
$| = 1;

sub slurp { my ($p) = @_; open my $fh, '<:raw', $p or return; local $/; my $b = <$fh>; return $b }

while (my $c = $server->accept) {
  $c->autoflush(1);
  my $request = <$c> // '';
  while (my $line = <$c>) { last if $line =~ /^\r?\n$/ }
  my ($method, $target) = $request =~ m{^(GET|HEAD) (\S+) HTTP/} or do { print $c "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"; close $c; next };
  (my $path = $target) =~ s/[?#].*//;
  $path =~ s/%([0-9A-Fa-f]{2})/chr(hex $1)/ge;
  my $status = '200 OK';
  my $file;
  if ($path =~ m{(^|/)\.\.(/|$)}) {
    $file = undef;
  } else {
    $file = "$root$path";
    $file .= 'index.html' if $path =~ m{/$};
    if (-d $file) {    # "/dir" -> redirect to "/dir/" like GitHub Pages
      print $c "HTTP/1.1 301 Moved Permanently\r\nLocation: $path/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
      close $c;
      next;
    }
  }
  if (!defined $file || !-f $file) { $file = "$root/404.html"; $status = '404 Not Found' }
  my $body = slurp($file) // '';
  my ($ext) = $file =~ /\.([A-Za-z0-9]+)$/;
  my $ct = $type{ lc($ext // '') } // 'application/octet-stream';
  print $c "HTTP/1.1 $status\r\nContent-Type: $ct\r\nContent-Length: " . length($body) . "\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n";
  print $c $body if $method eq 'GET';
  close $c;
  printf "%s %s %s\n", $method, $target, substr($status, 0, 3);
}
