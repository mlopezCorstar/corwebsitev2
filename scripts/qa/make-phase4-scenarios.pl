#!/usr/bin/env perl
# scripts/qa/make-phase4-scenarios.pl - writes scripts/qa/scenarios-phase4.json.
#
# Phase 4 browser checks: a sweep of every page in data/pages.json (plus 404.html)
# at 375px and 1440px, and targeted tests for the menu, dropdowns, skip link,
# cookie dialog, no-JavaScript fallbacks, reduced motion, focus indicators and
# responsive images. Re-run this after adding pages:
#   perl scripts/qa/make-phase4-scenarios.pl
# then run the suite against a local preview: perl scripts/verify.pl --browser URL
# Core Perl only. Nothing here submits a form, books a meeting or starts a session.
use strict; use warnings;
use FindBin;
use JSON::PP;
chdir "$FindBin::Bin/../.." or die "chdir: $!";

my $pages = do { local $/; open my $f, '<:raw', 'data/pages.json' or die $!; decode_json(<$f>) };
my %seen;    # 404.html is usually listed in data/pages.json already; sweep each page once
my @paths = grep { !$seen{$_}++ } ((map { $_->{path} } @{ $pages->{pages} }), '404.html');

# Shared in-page helpers (run after each load when JavaScript is on).
my $helpers = <<'JS';
window.__a11y = window.__a11y || (function () {
  var TARGETS = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[tabindex]:not([tabindex="-1"])';
  function vis(e) {
    var r = e.getBoundingClientRect();
    if (r.width === 0 && r.height === 0) return false;
    var cs = getComputedStyle(e);
    return cs.visibility !== 'hidden' && cs.display !== 'none';
  }
  function name(e) {
    var v = e.getAttribute('aria-label');
    if (v && v.trim()) return v.trim();
    var lb = e.getAttribute('aria-labelledby');
    if (lb) return lb.split(/\s+/).map(function (id) { var n = document.getElementById(id); return n ? n.textContent : ''; }).join(' ').trim();
    if (e.labels && e.labels.length) return Array.prototype.map.call(e.labels, function (l) { return l.textContent; }).join(' ').trim();
    var t = (e.innerText || e.textContent || '').trim();
    if (!t) { var im = e.querySelector && e.querySelector('img[alt]'); if (im) t = im.alt.trim(); }
    if (!t && e.title) t = e.title.trim();
    if (!t && e.type === 'submit' && e.value) t = e.value;
    return t;
  }
  function rgb(s) { var m = s.match(/[\d.]+/g); return m ? m.map(Number) : null; }
  function lum(c) {
    var a = c.slice(0, 3).map(function (v) { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); });
    return 0.2126 * a[0] + 0.7152 * a[1] + 0.0722 * a[2];
  }
  // Effective background colour behind an element, or null when an image or
  // gradient is involved (those need a human check).
  function background(el) {
    var layers = [], e = el, fade = 1;
    while (e && e.nodeType === 1) {
      var cs = getComputedStyle(e);
      if (cs.backgroundImage && cs.backgroundImage !== 'none') return null;
      var c = rgb(cs.backgroundColor);
      if (c && (c.length < 4 || c[3] > 0)) { layers.push(c); if (c.length < 4 || c[3] >= 1) break; }
      e = e.parentElement;
    }
    var base = [255, 255, 255];
    for (var i = layers.length - 1; i >= 0; i--) {
      var l = layers[i], a = l.length < 4 ? 1 : l[3];
      base = base.map(function (v, k) { return l[k] * a + v * (1 - a); });
    }
    return { color: base, owner: e };
  }
  return {
    overflow: function () { return document.documentElement.scrollWidth - innerWidth; },
    // Text drawn past the left or right edge of the screen. The page can still report no sideways
    // scrolling when a parent has overflow: hidden, so measure the text itself. Text inside a
    // container that scrolls sideways on purpose, and visually hidden text, is ignored.
    textOffscreen: function () {
      var out = [], seen = new Set(), n, vw = document.documentElement.clientWidth;
      var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      while ((n = w.nextNode())) {
        if (!n.nodeValue.trim()) continue;
        var el = n.parentElement;
        if (seen.has(el) || !vis(el) || el.closest('.sr-only,.skip-link,[aria-hidden="true"]')) continue;
        var scroller = false;
        for (var p = el; p && p !== document.body; p = p.parentElement) {
          var ox = getComputedStyle(p).overflowX;
          if (ox === 'auto' || ox === 'scroll') { scroller = true; break; }
        }
        if (scroller) continue;
        var rg = document.createRange(); rg.selectNodeContents(n);
        var r = rg.getBoundingClientRect();
        if (r.width > 0 && (r.right > vw + 1 || r.left < -1)) {
          seen.add(el);
          out.push(el.tagName + '.' + String(el.className).split(' ')[0] + ' "' + n.nodeValue.trim().slice(0, 30) + '" ' + Math.round(r.left) + '..' + Math.round(r.right));
        }
      }
      return out;
    },
    lazyAboveFold: function () {
      return Array.prototype.filter.call(document.querySelectorAll('img[loading=lazy]'), function (i) {
        var r = i.getBoundingClientRect();
        return vis(i) && r.top < innerHeight && r.bottom > 0;
      }).map(function (i) { return (i.currentSrc || i.src).split('/').pop(); });
    },
    eagerAll: function () {
      document.querySelectorAll('img[loading=lazy]').forEach(function (i) { i.loading = 'eager'; });
      return new Promise(function (r) { setTimeout(function () { r(true); }, 1500); });
    },
    broken: function () {
      return Array.prototype.filter.call(document.images, function (i) {
        return i.complete && i.naturalWidth === 0 && !/^data:/.test(i.currentSrc || i.src);
      }).map(function (i) { return i.getAttribute('src'); });
    },
    unnamed: function () {
      return Array.prototype.filter.call(document.querySelectorAll(TARGETS), function (e) { return vis(e) && !name(e); })
        .map(function (e) { return e.outerHTML.slice(0, 90); });
    },
    dupIds: function () {
      var c = {};
      document.querySelectorAll('[id]').forEach(function (e) { c[e.id] = (c[e.id] || 0) + 1; });
      return Object.keys(c).filter(function (k) { return c[k] > 1; });
    },
    // WCAG 2.2 SC 2.5.8 (AA): 24x24 CSS px, or the spacing / inline exceptions.
    // Fixed overlays (cookie banner, chat button) are compared only with each
    // other: they float over whatever content happens to be underneath.
    smallTargets: function () {
      var all = Array.prototype.filter.call(document.querySelectorAll(TARGETS), vis);
      var rects = all.map(function (e) { return e.getBoundingClientRect(); });
      var layer = all.map(function (e) {
        for (var p = e; p && p.nodeType === 1; p = p.parentElement) if (getComputedStyle(p).position === 'fixed') return p;
        return null;
      });
      var out = [];
      all.forEach(function (e, i) {
        var r = rects[i];
        if (r.width >= 24 && r.height >= 24) return;
        if (getComputedStyle(e).display === 'inline') {
          var p = e.parentElement, pt = (p.innerText || '').trim(), et = (e.innerText || '').trim();
          if (pt.length > et.length + 3) return;           // a link inside a sentence
        }
        var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
        var clash = all.some(function (o, j) {
          if (j === i || o.contains(e) || e.contains(o) || layer[j] !== layer[i]) return false;
          var q = rects[j];
          var dx = Math.max(q.left - cx, 0, cx - q.right), dy = Math.max(q.top - cy, 0, cy - q.bottom);
          if (dx * dx + dy * dy < 144) return true;
          if (q.width < 24 || q.height < 24) {
            var ox = q.left + q.width / 2, oy = q.top + q.height / 2;
            if ((ox - cx) * (ox - cx) + (oy - cy) * (oy - cy) < 576) return true;
          }
          return false;
        });
        if (clash) out.push(e.tagName + ' "' + (name(e) || '').slice(0, 30) + '" ' + Math.round(r.width) + 'x' + Math.round(r.height));
      });
      return out;
    },
    // Text contrast against a solid background (WCAG 1.4.3). Text over images
    // or gradients is counted separately for manual review.
    contrast: function () {
      var out = [], seen = new Set(), skipped = 0, n;
      var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      while ((n = w.nextNode())) {
        if (!n.nodeValue.trim()) continue;
        var el = n.parentElement;
        if (seen.has(el)) continue;
        seen.add(el);
        if (!vis(el) || el.closest('.sr-only,[aria-hidden="true"]')) continue;
        var bg = background(el);
        if (!bg) { skipped++; continue; }
        var fade = 1, e = el;
        while (e && e !== bg.owner) { fade *= +getComputedStyle(e).opacity; e = e.parentElement; }
        if (fade < 0.1) continue;                         // not drawn (e.g. before a reveal)
        var cs = getComputedStyle(el), fg = rgb(cs.color);
        var fa = (fg.length < 4 ? 1 : fg[3]) * fade;
        var f = fg.slice(0, 3).map(function (v, k) { return v * fa + bg.color[k] * (1 - fa); });
        var L1 = lum(f), L2 = lum(bg.color);
        var ratio = (Math.max(L1, L2) + 0.05) / (Math.min(L1, L2) + 0.05);
        var size = parseFloat(cs.fontSize), bold = +cs.fontWeight >= 700;
        var need = (size >= 24 || (bold && size >= 18.66)) ? 3 : 4.5;
        if (ratio < need) out.push(el.tagName + '.' + String(el.className).split(' ')[0] + ' "' + n.nodeValue.trim().slice(0, 30) + '" ' + ratio.toFixed(2) + ' < ' + need);
      }
      return { fails: out, overImageOrGradient: skipped };
    },
    skipLink: function () {
      var a = document.querySelector('a.skip-link');
      if (!a) return 'missing';
      var id = (a.getAttribute('href') || '').replace(/^#/, '');
      if (!document.getElementById(id)) return 'no target #' + id;
      a.focus();
      return new Promise(function (r) {
        setTimeout(function () {
          var b = a.getBoundingClientRect();
          var shown = b.top >= 0 && b.bottom <= innerHeight && b.width > 0;
          a.blur();
          r(shown ? 'ok' : 'not visible on focus');
        }, 400);
      });
    },
    // Tabbable elements in document order, visible ones only.
    tabbables: function () {
      return Array.prototype.filter.call(document.querySelectorAll(TARGETS), function (e) {
        return vis(e) && !e.disabled && e.tabIndex >= 0;
      });
    },
    esc: function (target) {
      (target || document.activeElement || document.body).dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
      return true;
    },
    tab: function (shift) {
      (document.activeElement || document.body).dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', shiftKey: !!shift, bubbles: true, cancelable: true }));
      return true;
    },
    // Visible focus indicator (WCAG 2.4.7) for one element.
    focusShows: function (e) {
      if (!e) return 'missing';
      e.focus();
      var cs = getComputedStyle(e);
      var ok = (cs.outlineStyle !== 'none' && parseFloat(cs.outlineWidth) > 0) || cs.boxShadow !== 'none';
      e.blur();
      return ok;
    }
  };
})();
JS
$helpers =~ s/\n\s+/\n/g;   # keep line breaks: the helpers contain // comments

my $SWEEP_CHECKS = {
  overflowX     => '__a11y.overflow()',
  textOffscreen => '__a11y.textOffscreen()',
  # Recorded by the step before eagerAll() turns every lazy image eager (after that no image matches
  # img[loading=lazy], so checking here would always pass).
  lazyAboveFold => 'window.__lazyAbove',
  brokenImages  => '__a11y.broken()',
  unnamed       => '__a11y.unnamed()',
  duplicateIds  => '__a11y.dupIds()',
  smallTargets  => '__a11y.smallTargets()',
  contrastFails => '__a11y.contrast().fails',
  # Not compared: how many text blocks sit on a photo or gradient (contrast needs a person there).
  contrastManual => '__a11y.contrast().overImageOrGradient',
  skipLink      => '__a11y.skipLink()',
};
my $SWEEP_EXPECT = { overflowX => 0, textOffscreen => [], lazyAboveFold => [], brokenImages => [], unnamed => [], duplicateIds => [],
                     smallTargets => [], contrastFails => [], skipLink => 'ok' };

my @sc;
for my $p (@paths) {
  (my $n = $p) =~ s/\.html$//; $n =~ s{/}{-}g;
  for my $v ([375, 812, JSON::PP::true, 2], [1440, 900, JSON::PP::false, 1]) {
    push @sc, { name => "p4-sweep-$n-$v->[0]", url => $p, width => $v->[0], height => $v->[1], mobile => $v->[2], dpr => $v->[3],
                reducedMotion => JSON::PP::true, waitMs => 1200,
                steps => ['(function(){window.__lazyAbove = __a11y.lazyAboveFold(); return __a11y.eagerAll()})()'], checks => $SWEEP_CHECKS, expect => $SWEEP_EXPECT,
                ($p eq '404.html' ? (allowConsoleErrors => JSON::PP::false) : ()) };
  }
}

my $T = JSON::PP::true; my $F = JSON::PP::false;
my $menu = "document.querySelector('.nav')";
my $tog  = "document.querySelector('.nav__toggle')";
push @sc,
  # ---- compact menu (375 and 1024) ------------------------------------------------
  { name => 'p4-menu-375-open-and-tab-order', url => 'index.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $T,
    steps => ["$tog.click()"],
    checks => { open => "$menu.classList.contains('nav--open')", expanded => "$tog.getAttribute('aria-expanded')",
                label => "$tog.getAttribute('aria-label')",
                nextAfterButtonIsInMenu => "(function(){var t=__a11y.tabbables();var i=t.indexOf($tog);return i>=0&&!!t[i+1]&&!!t[i+1].closest('#nav-menu')})()",
                buttonOnRight => "(function(){var b=$tog.getBoundingClientRect(),l=document.querySelector('.nav__logo').getBoundingClientRect();return b.left>l.right&&b.right<=innerWidth&&b.right>innerWidth-60})()",
                overflowX => '__a11y.overflow()' },
    expect => { open => $T, expanded => 'true', label => 'Close menu', nextAfterButtonIsInMenu => $T, buttonOnRight => $T, overflowX => 0 } },
  { name => 'p4-menu-375-escape', url => 'index.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $T,
    steps => ["$tog.click()", "document.querySelector('#nav-menu a').focus()", '__a11y.esc()'],
    checks => { open => "$menu.classList.contains('nav--open')", expanded => "$tog.getAttribute('aria-expanded')",
                label => "$tog.getAttribute('aria-label')", focusOnButton => "document.activeElement === $tog" },
    expect => { open => $F, expanded => 'false', label => 'Open menu', focusOnButton => $T } },
  { name => 'p4-menu-375-outside-click', url => 'index.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $T,
    steps => ["$tog.click()", "document.querySelector('main').click()"],
    checks => { open => "$menu.classList.contains('nav--open')", expanded => "$tog.getAttribute('aria-expanded')", label => "$tog.getAttribute('aria-label')" },
    expect => { open => $F, expanded => 'false', label => 'Open menu' } },
  { name => 'p4-menu-375-focus-moves-past', url => 'contact.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $T,
    steps => ["$tog.click()", "document.querySelector('#nav-menu .nav__cta-mobile a:last-child').focus()",
              "document.querySelector('main a[href], main input:not([type=hidden])').focus()"],
    checks => { open => "$menu.classList.contains('nav--open')", label => "$tog.getAttribute('aria-label')" },
    expect => { open => $F, label => 'Open menu' } },
  { name => 'p4-menu-1024-compact', url => 'services/index.html', width => 1024, height => 768, dpr => 1, reducedMotion => $T,
    steps => ["$tog.click()"],
    checks => { toggleShown => "getComputedStyle($tog).display !== 'none'", menuShown => "getComputedStyle(document.getElementById('nav-menu')).display",
                buttonOnRight => "(function(){var b=$tog.getBoundingClientRect(),l=document.querySelector('.nav__logo').getBoundingClientRect();return b.left>l.right&&b.right<=innerWidth&&b.right>innerWidth-80})()",
                overflowX => '__a11y.overflow()' },
    expect => { toggleShown => $T, menuShown => 'flex', buttonOnRight => $T, overflowX => 0 } },

  # ---- desktop dropdowns ------------------------------------------------------------
  { name => 'p4-dropdown-1440-focus-then-escape', url => 'about.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T,
    # Keyboard order: the toggle receives focus first (:focus-within opens the panel); a link
    # inside a still-hidden panel cannot take focus, so focusing it directly proves nothing.
    steps => ["document.querySelector('[aria-controls=nav-menu-services]').focus(); document.querySelector('#nav-menu-services a').focus(); document.activeElement === document.querySelector('#nav-menu-services a')",
              "window.__r = { shownOnFocus: getComputedStyle(document.getElementById('nav-menu-services')).visibility }",
              '__a11y.esc()',
              "window.__r.afterEscape = getComputedStyle(document.getElementById('nav-menu-services')).visibility; window.__r.focusOnToggle = document.activeElement === document.querySelector('[aria-controls=nav-menu-services]'); true",
              "document.querySelector('#nav-menu > li > a').focus()"],
    checks => { shownOnFocus => '__r.shownOnFocus', hiddenAfterEscape => '__r.afterEscape', focusBackOnToggle => '__r.focusOnToggle',
                dismissClearedWhenFocusLeaves => "!document.querySelector('.nav__item--has-dropdown.is-dismissed')" },
    expect => { shownOnFocus => 'visible', hiddenAfterEscape => 'hidden', focusBackOnToggle => $T, dismissClearedWhenFocusLeaves => $T } },
  { name => 'p4-dropdown-1440-click-then-escape', url => 'about.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T,
    steps => ["document.querySelector('[aria-controls=nav-menu-industries]').click()",
              "window.__r = { expanded: document.querySelector('[aria-controls=nav-menu-industries]').getAttribute('aria-expanded'), shown: getComputedStyle(document.getElementById('nav-menu-industries')).visibility }",
              '__a11y.esc(document.body)'],
    checks => { expandedOnClick => '__r.expanded', shownOnClick => '__r.shown',
                expandedAfterEscape => "document.querySelector('[aria-controls=nav-menu-industries]').getAttribute('aria-expanded')",
                hiddenAfterEscape => "getComputedStyle(document.getElementById('nav-menu-industries')).visibility" },
    expect => { expandedOnClick => 'true', shownOnClick => 'visible', expandedAfterEscape => 'false', hiddenAfterEscape => 'hidden' } },

  # ---- skip link, focus indicators, cookie dialog -----------------------------------------
  { name => 'p4-skip-link-activates', url => 'services/managed-it-services.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T,
    steps => ["document.querySelector('.skip-link').click()"],
    checks => { hash => 'location.hash', target => "!!document.querySelector('main#main-content, #main-content')" },
    expect => { hash => '#main-content', target => $T } },
  { name => 'p4-focus-indicators', url => 'contact.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T,
    checks => { navLink => "__a11y.focusShows(document.querySelector('#nav-menu > li > a'))",
                dropdownButton => "__a11y.focusShows(document.querySelector('.nav__dropdown-toggle'))",
                headerButton => "__a11y.focusShows(document.querySelector('.nav__cta a'))",
                formInput => "__a11y.focusShows(document.querySelector('#contact-form input[name=name]'))",
                formSelect => "__a11y.focusShows(document.querySelector('#contact-form select'))",
                submit => "__a11y.focusShows(document.querySelector('#contact-form button[type=submit]'))",
                footerLink => "__a11y.focusShows(document.querySelector('footer[role=contentinfo] a[href]'))" },
    expect => { navLink => $T, dropdownButton => $T, headerButton => $T, formInput => $T, formSelect => $T, submit => $T, footerLink => $T } },
  { name => 'p4-focus-indicators-faq', url => 'faq.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $T,
    checks => { accordion => "__a11y.focusShows(document.querySelector('.accordion__trigger'))",
                menuButton => "__a11y.focusShows(document.querySelector('.nav__toggle'))" },
    expect => { accordion => $T, menuButton => $T } },
  { name => 'p4-faq-accordion-375', url => 'faq.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $T,
    steps => ["document.querySelector('.accordion__trigger').click()"],
    checks => { expanded => "document.querySelector('.accordion__trigger').getAttribute('aria-expanded')",
                panelOpen => "document.querySelector('.accordion__trigger').nextElementSibling.getBoundingClientRect().height > 20",
                othersClosed => "Array.prototype.slice.call(document.querySelectorAll('.accordion__trigger'),1).every(function(t){return t.getAttribute('aria-expanded')==='false'})",
                faqSchema => "Array.prototype.some.call(document.querySelectorAll('script[type=\"application/ld+json\"]'),function(s){return /FAQPage/.test(s.textContent)})" },
    expect => { expanded => 'true', panelOpen => $T, othersClosed => $T, faqSchema => $T } },
  { name => 'p4-cookie-dialog-focus', url => 'index.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T,
    steps => ["document.querySelector('.consent-banner [data-consent=settings]').click()",
              "window.__r = { modal: !!document.querySelector('.consent-dialog [role=dialog][aria-modal=true]'), focusOnTitle: document.activeElement && document.activeElement.id === 'consent-dialog-title' }; true",
              "(function(){var d=document.querySelector('.consent-dialog');var f=d.querySelectorAll('button, [href], input:not([disabled]), select, textarea, [tabindex]:not([tabindex=\"-1\"])');f[f.length-1].focus();__a11y.tab();window.__r.wrapsToFirst=document.activeElement===f[0];__a11y.tab(true);window.__r.wrapsToLast=document.activeElement===f[f.length-1];return true})()",
              '__a11y.esc()'],
    checks => { modal => '__r.modal', focusOnTitle => '__r.focusOnTitle', tabWrapsForward => '__r.wrapsToFirst', tabWrapsBack => '__r.wrapsToLast',
                closedOnEscape => "!document.querySelector('.consent-dialog')",
                focusReturned => "!!document.activeElement && document.activeElement.matches('[data-consent=settings]')",
                noOptionalScripts => "!document.querySelector('script[src*=\"googletagmanager\"], script[src*=\"hs-scripts\"]')" },
    expect => { modal => $T, focusOnTitle => $T, tabWrapsForward => $T, tabWrapsBack => $T, closedOnEscape => $T, focusReturned => $T, noOptionalScripts => $T } },
  # Accept, then withdraw in Cookie Settings. Fake _ga / __hstc / hubspotutk cookies stand in for the ones
  # GA and HubSpot would set (their hosts are blocked). Results are carried across a reload in window.name.
  { name => 'p4-consent-accept-then-withdraw', url => 'index.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T, waitMs => 1500, allowConsoleErrors => $T,
    steps => ["document.querySelector('[data-consent=accept]').click(); true",
              "window.__r = { gaScript: !!document.querySelector('script[src*=\"googletagmanager.com/gtag/js\"]'), storedAccept: JSON.parse(localStorage.getItem('corstar_consent_v1')).analytics }; document.cookie = '_ga=GA1.1.qa-fake; path=/'; document.cookie = '__hstc=qa-fake; path=/'; document.cookie = 'hubspotutk=qa-fake; path=/'; window.__r.fakeCookiesSet = /_ga=/.test(document.cookie); true",
              "var b = document.querySelector('[data-consent-settings]'); window.__r.settingsVisible = !b.hidden; b.click(); true",
              "document.getElementById('consent-analytics').checked = false; document.getElementById('consent-liveChat').checked = false; document.querySelector('[data-consent=save]').click(); true",
              "var dl = (window.dataLayer || []).filter(function (e) { return e && e[0] === 'consent'; }); window.__r.lastConsent = dl.length ? dl[dl.length - 1][2].analytics_storage : null; window.__r.cookiesAfter = document.cookie.split(';').map(function (c) { return c.trim().split('=')[0]; }).filter(function (n) { return /^(_ga|__hs|hubspotutk)/.test(n); }).length; window.__r.stored = JSON.parse(localStorage.getItem('corstar_consent_v1')); window.__r.storageKeys = Object.keys(localStorage).join(',') + '|' + sessionStorage.length; window.name = JSON.stringify(window.__r); setTimeout(function () { location.reload(); }, 0); true"],
    checks => { acceptLoadsGA => 'JSON.parse(window.name).gaScript', acceptStored => 'JSON.parse(window.name).storedAccept',
                fakeCookiesSet => 'JSON.parse(window.name).fakeCookiesSet', settingsLinkVisible => 'JSON.parse(window.name).settingsVisible',
                consentModeDenied => 'JSON.parse(window.name).lastConsent', analyticsCookiesCleared => 'JSON.parse(window.name).cookiesAfter',
                withdrawStored => 'JSON.parse(window.name).stored.analytics === false && JSON.parse(window.name).stored.liveChat === false',
                onlyConsentRecordStored => 'JSON.parse(window.name).storageKeys',
                reloadedNoGA => "!document.querySelector('script[src*=\"googletagmanager.com\"]') && !document.querySelector('script[src*=\"hs-scripts.com\"]')",
                reloadedNoBanner => "!document.querySelector('.consent-banner')" },
    expect => { acceptLoadsGA => $T, acceptStored => $T, fakeCookiesSet => $T, settingsLinkVisible => $T, consentModeDenied => 'denied',
                analyticsCookiesCleared => 0, withdrawStored => $T, onlyConsentRecordStored => 'corstar_consent_v1|0', reloadedNoGA => $T, reloadedNoBanner => $T } },

  # ---- no JavaScript --------------------------------------------------------------------
  { name => 'p4-nojs-home-375', url => 'index.html', width => 375, height => 812, mobile => $T, dpr => 2, javascript => $F,
    checks => { menuShown => "getComputedStyle(document.getElementById('nav-menu')).display", toggleHidden => "getComputedStyle(document.querySelector('.nav__toggle')).display",
                consultationVisible => "document.querySelector('.nav__cta-mobile a[href*=consultation]').getBoundingClientRect().height > 0",
                hiddenRevealBlocks => "Array.prototype.filter.call(document.querySelectorAll('.animate'),function(e){return getComputedStyle(e).opacity !== '1'}).length",
                heroNotDownloaded => "performance.getEntriesByType('resource').filter(function(r){return /home1/.test(r.name)}).length",
                overflowX => 'document.documentElement.scrollWidth - innerWidth' },
    expect => { menuShown => 'flex', toggleHidden => 'none', consultationVisible => $T, hiddenRevealBlocks => 0, heroNotDownloaded => 0, overflowX => 0 } },
  { name => 'p4-nojs-home-1440', url => 'index.html', width => 1440, height => 900, dpr => 1, javascript => $F,
    checks => { toggleHidden => "getComputedStyle(document.querySelector('.nav__toggle')).display",
                headerButtons => "document.querySelectorAll('.nav__cta a').length",
                hiddenRevealBlocks => "Array.prototype.filter.call(document.querySelectorAll('.animate'),function(e){return getComputedStyle(e).opacity !== '1'}).length",
                overflowX => 'document.documentElement.scrollWidth - innerWidth' },
    expect => { toggleHidden => 'none', headerButtons => 2, hiddenRevealBlocks => 0, overflowX => 0 } },
  { name => 'p4-nojs-faq-answers-visible', url => 'faq.html', width => 375, height => 812, mobile => $T, dpr => 2, javascript => $F,
    checks => { collapsedAnswers => "Array.prototype.filter.call(document.querySelectorAll('.accordion__panel'),function(p){return p.getBoundingClientRect().height < 10}).length",
                answers => "document.querySelectorAll('.accordion__panel').length > 0" },
    expect => { collapsedAnswers => 0, answers => $T } },
  { name => 'p4-nojs-contact-browser-validation', url => 'contact.html', width => 375, height => 812, mobile => $T, dpr => 2, javascript => $F,
    checks => { browserValidates => "!document.getElementById('contact-form').noValidate",
                emptyFormInvalid => "!document.getElementById('contact-form').checkValidity()",
                nameMissing => "document.querySelector('#contact-form [name=name]').validity.valueMissing" },
    expect => { browserValidates => $T, emptyFormInvalid => $T, nameMissing => $T } },
  { name => 'p4-js-contact-script-validates', url => 'contact.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T,
    checks => { scriptValidates => "document.getElementById('contact-form').noValidate",
                everyLeadFormHandled => "Array.prototype.every.call(document.querySelectorAll('form[data-lead-form]'),function(f){return f.noValidate && f.dataset.formReady === 'true'})" },
    expect => { scriptValidates => $T, everyLeadFormHandled => $T } },

  # ---- motion ----------------------------------------------------------------------------
  { name => 'p4-motion-on-reveals-everything', url => 'index.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $F,
    steps => ["new Promise(function(r){var y=0;(function step(){scrollTo(0,y);y+=innerHeight/2;if(y<document.documentElement.scrollHeight+innerHeight)setTimeout(step,80);else setTimeout(function(){scrollTo(0,0);r(true)},600)})()})"],
    checks => { reduce => "matchMedia('(prefers-reduced-motion: reduce)').matches",
                notRevealed => "document.querySelectorAll('.animate:not(.is-visible)').length", overflowX => 'document.documentElement.scrollWidth - innerWidth' },
    expect => { reduce => $F, notRevealed => 0, overflowX => 0 } },
  { name => 'p4-motion-reduced-no-hidden-content', url => 'index.html', width => 375, height => 812, mobile => $T, dpr => 2, reducedMotion => $T,
    checks => { reduce => "matchMedia('(prefers-reduced-motion: reduce)').matches",
                hiddenRevealBlocks => "Array.prototype.filter.call(document.querySelectorAll('.animate'),function(e){return getComputedStyle(e).opacity !== '1'}).length",
                heroAnimation => "getComputedStyle(document.querySelector('.hero__headline')).animationName" },
    expect => { reduce => $T, hiddenRevealBlocks => 0, heroAnimation => 'none' } },

  # ---- responsive images (cache off so each test sees a real choice) ------------------------
  { name => 'p4-img-home-375-no-hero-download', url => 'index.html', width => 375, height => 812, mobile => $T, dpr => 3, noCache => $T, reducedMotion => $T,
    checks => { heroRequests => "performance.getEntriesByType('resource').filter(function(r){return /home1/.test(r.name)}).length",
                # object-fit: contain letterboxes the art inside its box, so compare the drawn art, not the box.
                badgesKeepShape => "Array.prototype.every.call(document.querySelectorAll('img[src*=badge-]'),function(i){var r=i.getBoundingClientRect();if(!(i.hasAttribute('width')&&i.hasAttribute('height')&&r.height>0&&i.naturalWidth>0))return false;if(getComputedStyle(i).objectFit==='contain')return true;return Math.abs(r.width/r.height - i.naturalWidth/i.naturalHeight) < 0.05})",
                badgeArt => "Array.prototype.map.call(document.querySelectorAll('img[src*=badge-]'),function(i){var r=i.getBoundingClientRect(),nr=i.naturalWidth/i.naturalHeight,w=r.width,h=r.height;if(getComputedStyle(i).objectFit==='contain'){if(w/h>nr){w=h*nr}else{h=w/nr}}return i.getAttribute('src').split('/').pop()+' '+Math.round(w)+'x'+Math.round(h)})",
                # The OpenAI lockup is a single line of lettering: below ~14px tall it is not readable.
                badgeLetteringReadable => "Array.prototype.every.call(document.querySelectorAll('img[src*=badge-]'),function(i){var r=i.getBoundingClientRect(),nr=i.naturalWidth/i.naturalHeight,w=r.width,h=r.height;if(w/h>nr){w=h*nr}else{h=w/nr}return h>=14})",
                badgesInView => "(function(){var a=document.querySelectorAll('img[src*=badge-]');return Array.prototype.every.call(a,function(i){var r=i.getBoundingClientRect();return r.left>=0&&r.right<=document.documentElement.clientWidth})})()",
                cabling => "(document.querySelector('img[src*=cabling1]')||{}).currentSrc ? document.querySelector('img[src*=cabling1]').currentSrc.split('/').pop() : 'not loaded'" },
    steps => ["new Promise(function(r){document.querySelectorAll('img[src*=badge-]').forEach(function(b){b.loading='eager'});var i=document.querySelector('img[src*=cabling1]');i.loading='eager';i.scrollIntoView();setTimeout(function(){r(true)},1500)})"],
    expect => { heroRequests => 0, badgesKeepShape => $T, badgeLetteringReadable => $T, badgesInView => $T, cabling => 'cabling1-2400.webp' } },
  { name => 'p4-img-home-1440', url => 'index.html', width => 1440, height => 900, dpr => 1, noCache => $T, reducedMotion => $T,
    checks => { hero => "document.querySelector('.hero__media').currentSrc.split('/').pop()", heroEager => "!document.querySelector('.hero__media').hasAttribute('loading')",
                heroPriority => "document.querySelector('.hero__media').getAttribute('fetchpriority')" },
    expect => { hero => 'home1-640.webp', heroEager => $T, heroPriority => 'high' } },
  { name => 'p4-img-services-1440', url => 'services/index.html', width => 1440, height => 900, dpr => 1, noCache => $T, reducedMotion => $T,
    steps => ["new Promise(function(r){document.querySelectorAll('img[loading=lazy]').forEach(function(i){i.loading='eager'});setTimeout(function(){r(true)},1500)})"],
    checks => { first => "document.querySelector('.services-layout__media--a').currentSrc.split('/').pop()",
                firstEager => "!document.querySelector('.services-layout__media--a').hasAttribute('loading')",
                second => "document.querySelector('img[src*=services2]').currentSrc.split('/').pop()",
                sourcesTakeNoSpace => "Array.prototype.every.call(document.querySelectorAll('picture > source'),function(s){return getComputedStyle(s).display === 'none'})" },
    expect => { first => 'services1-720.webp', firstEager => $T, second => 'services2-1080.webp', sourcesTakeNoSpace => $T } },
  { name => 'p4-img-about-375', url => 'about.html', width => 375, height => 812, mobile => $T, dpr => 3, noCache => $T, reducedMotion => $T,
    steps => ["new Promise(function(r){var i=document.querySelector('img[src*=about1]');i.loading='eager';i.scrollIntoView();setTimeout(function(){r(true)},1500)})"],
    checks => { about => "document.querySelector('img[src*=about1]').currentSrc.split('/').pop()" },
    expect => { about => 'about1-1200.webp' } },
  { name => 'p4-img-industries-375-no-hero-download', url => 'industries/index.html', width => 375, height => 812, mobile => $T, dpr => 3, noCache => $T, reducedMotion => $T,
    checks => { heroRequests => "performance.getEntriesByType('resource').filter(function(r){return /industries1/.test(r.name)}).length" },
    expect => { heroRequests => 0 } };

my $doc = {
  _about => 'Phase 4 checks: every page at 375px and 1440px (no sideways scrolling, no lazy images in the first screen, no broken images, named controls, unique ids, 24px targets, text contrast on solid backgrounds, skip link) plus menu, dropdown, cookie dialog, no-JavaScript, reduced-motion, focus-indicator and responsive-image tests. Generated by scripts/qa/make-phase4-scenarios.pl. Automated checks do not by themselves establish WCAG 2.2 AA conformance; manual review is still needed. Third-party hosts are blocked; nothing is submitted.',
  blockHosts => [qw(web3forms.com googletagmanager.com google-analytics.com analytics.google.com doubleclick.net hs-scripts.com hs-analytics.net hs-banner.com hscollectedforms.net hsforms.com hsforms.net hubspot.com hubapi.com usemessages.com hs-sites.com office.com office365.com cloud.microsoft microsoft.com live.com office.net microsoftonline.com beyondtrustcloud.com)],
  helpers => $helpers,
  scenarios => \@sc,
};
open my $o, '>:raw', 'scripts/qa/scenarios-phase4.json' or die $!;
print $o JSON::PP->new->utf8->canonical->pretty->indent_length(2)->encode($doc);
close $o;
printf "wrote scripts/qa/scenarios-phase4.json (%d scenarios)\n", scalar @sc;

# A separate, opt-in file that lets Microsoft Bookings really load (everything
# else third-party stays blocked). It stops at the calendar view: nothing inside
# the scheduler is clicked, so no booking can be made. Run it only when a real
# request to Microsoft is acceptable.
my $live = {
  _about => 'Opt-in live check: rejects optional cookies, then presses "Load the scheduler" and lets Microsoft Bookings load for real. Nothing inside the scheduler is touched, so no appointment is created. Analytics, HubSpot, Web3Forms and BeyondTrust stay blocked. Review requestHosts / thirdPartyResponses in the output and the screenshot. Microsoft refuses to show the scheduler inside a page served from 127.0.0.1 (grey frame, and a csp.microsoft.com report in requestHosts) for main and the branch alike; the service list only renders on the corstar.com origin, so the visual check needs -BaseUrl https://corstar.com (the live site, view only) or the published branch.',
  blockHosts => [qw(web3forms.com googletagmanager.com google-analytics.com analytics.google.com doubleclick.net hs-scripts.com hs-analytics.net hs-banner.com hscollectedforms.net hsforms.com hsforms.net hubspot.com hubapi.com usemessages.com hs-sites.com beyondtrustcloud.com)],
  scenarios => [
    { name => 'p4-live-booking-after-reject', url => 'consultation.html', width => 1440, height => 900, dpr => 1, reducedMotion => $T, waitMs => 1500,
      steps => ["document.querySelector('[data-consent=\"reject\"]').click(); window.__saved = JSON.stringify(localStorage); true",
                "document.querySelector('[data-consent=\"load-once\"]').click(); true",
                "new Promise(function(r){setTimeout(function(){var f=document.querySelector('.consultation-frame iframe');if(f)f.scrollIntoView({block:'start'});r(true)},12000)})"],
      checks => { iframeHost => "(function(){var i=document.querySelector('.consultation-frame iframe');return i?new URL(i.src).host:null})()",
                  frameLoaded => "(function(){var e=performance.getEntriesByType('resource').filter(function(r){return r.initiatorType==='iframe'&&/outlook\\.office\\.com\\/book/.test(r.name)});return e.length?(e[0].responseStatus||'loaded'):'no entry'})()",
                  savedChoiceUnchanged => 'JSON.stringify(localStorage) === window.__saved',
                  analyticsConsent => "window.CorstarConsent.get('analytics')",
                  noAnalyticsScript => "!document.querySelector('script[src*=\"googletagmanager\"], script[src*=\"hs-scripts\"]')" },
      expect => { iframeHost => 'outlook.office.com', savedChoiceUnchanged => $T, analyticsConsent => $F, noAnalyticsScript => $T },
      allowConsoleErrors => $T },
  ],
};
open $o, '>:raw', 'scripts/qa/live-booking-check.json' or die $!;
print $o JSON::PP->new->utf8->canonical->pretty->indent_length(2)->encode($live);
close $o;
print "wrote scripts/qa/live-booking-check.json (1 scenario, opt-in, loads Microsoft Bookings; not run by verify.pl)\n";
