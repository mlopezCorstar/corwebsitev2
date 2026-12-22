#!/usr/bin/env perl
# Image pipeline, step 1 of 2. Writes a browser-check scenario file that resizes and re-encodes site images
# in headless Chrome (createImageBitmap with high-quality resampling, then
# canvas.toBlob). Each check returns the encoded file as base64; write-encoded.pl
# writes the files. Re-encoding through a canvas also drops EXIF/metadata.
#
# Why Chrome: the toolchain has no image library (no ImageMagick, cwebp or Node), and
# Chrome is already needed for the browser checks. Chrome cannot encode AVIF, so
# only WebP is produced; the original JPEG stays in place as the fallback src.
#
# Usage (from the repository root, with scripts/serve.pl running on port 8086):
#   perl scripts/images/make-webp-scenarios.pl ../encode.json
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/qa/browser-check.ps1 \
#     -Scenarios ../encode.json -Out ../encode-out.json -BaseUrl http://127.0.0.1:8086
#   perl scripts/images/write-encoded.pl ../encode-out.json assets/images
# Keep the JSON outside the repository: each result holds a whole image as base64.
use strict; use warnings;
my $out = shift or die "usage: make-webp-scenarios.pl out.json\n";
# source, output stem, type, quality, widths
my @jobs = (
  ['home1.jpg',       'home1',       'image/webp', 0.72, [640, 960, 1280]],
  ['industries1.jpg', 'industries1', 'image/webp', 0.72, [640, 960, 1280]],
  ['cabling1.jpg',    'cabling1',    'image/webp', 0.65, [1200, 1800, 2400]],
  ['services1.jpg',   'services1',   'image/webp', 0.80, [480, 720, 1080, 1400]],
  ['services2.jpg',   'services2',   'image/webp', 0.80, [480, 720, 1080, 1400]],
  ['about1.jpg',      'about1',      'image/webp', 0.80, [480, 800, 1200, 1600]],
);
my $tpl = q{(async()=>{const r=await fetch('/assets/images/SRC',{cache:'no-store'});const b=await r.blob();const b0=await createImageBitmap(b);const nw=b0.width,nh=b0.height;const w=WID,h=Math.round(nh*WID/nw);const bm=await createImageBitmap(b,{resizeWidth:w,resizeHeight:h,resizeQuality:'high'});const c=document.createElement('canvas');c.width=w;c.height=h;c.getContext('2d').drawImage(bm,0,0);const o=await new Promise(res=>c.toBlob(res,'TYPE',QUAL));const u=new Uint8Array(await o.arrayBuffer());let s='';for(let i=0;i<u.length;i+=32768)s+=String.fromCharCode.apply(null,u.subarray(i,i+32768));return {file:'FILE',nw:nw,nh:nh,w:w,h:h,type:o.type,bytes:u.length,b64:btoa(s)}})()};
my @sc;
for my $j (@jobs) {
  my ($src, $stem, $type, $q, $widths) = @$j;
  my $ext = $type eq 'image/png' ? 'png' : 'webp';
  for my $w (@$widths) {
    my $file = "$stem-$w.$ext";
    (my $js = $tpl) =~ s/SRC/$src/;
    $js =~ s/WID/$w/g; $js =~ s/TYPE/$type/; $js =~ s/QUAL/$q/; $js =~ s/FILE/$file/;
    $js =~ s/\\/\\\\/g; $js =~ s/"/\\"/g;
    push @sc, qq|    { "name": "enc-$file", "url": "robots.txt", "width": 800, "height": 600, "waitMs": 300, "checks": { "img": "$js" } }|;
  }
}
open my $fh, '>', $out or die $!;
print $fh qq|{\n  "scenarios": [\n|, join(",\n", @sc), "\n  ]\n}\n";
close $fh;
print scalar(@sc), " scenarios\n";
