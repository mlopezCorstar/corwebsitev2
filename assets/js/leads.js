/* leads.js — contextual contact routing, lead context for the Web3Forms
   forms, and consent-gated conversion events. Contract: docs/lead-flow.md.

   Privacy rules this file keeps:
   - It stores nothing: no cookies, localStorage or sessionStorage.
   - It reads only allowlisted URL parameters (service, intent, utm_*), checks
     each one against a strict pattern, and writes values with .value or
     .textContent, never as HTML. It never redirects.
   - Analytics events go out only while the visitor allows Analytics
     (CorstarConsent.get('analytics')). Otherwise they are dropped, not
     queued, so nothing is replayed if consent is given later.
   - Event parameters are ids and site paths, never what a visitor typed.
   - A scheduler load is reported as an intent signal only. There is no
     booking_confirmed event: a confirmed booking can only come from an
     authorized Microsoft Bookings integration (see docs/lead-flow.md). */
(function () {
  'use strict';
  if (window.CorstarLeads) return;              // never initialise twice

  var INTENTS = {
    inquiry: 'inquiry',
    quote: 'quote_request',
    assessment: 'assessment_request',
    callback: 'callback_request'
  };
  var INTENT_PHRASES = {
    quote: 'Requesting a quote',
    assessment: 'Requesting an assessment',
    callback: 'Requesting a callback'
  };
  var PAGE_INTENTS = {
    'contact.html': 'inquiry',
    'consultation.html': 'consultation',
    'remote-support.html': 'remote_support'
  };
  var UTM_KEYS = ['utm_source', 'utm_medium', 'utm_campaign', 'utm_content', 'utm_term'];
  var ID_PATTERN = /^[a-z0-9]+(?:-[a-z0-9]+){0,6}$/;
  var CTA_PATTERN = /^[a-z0-9_]{1,40}$/;
  var UTM_PATTERN = /^[A-Za-z0-9 ._~+:\/-]{1,100}$/;
  var PATH_PATTERN = /^\/[A-Za-z0-9._~\/-]{0,200}$/;

  function has(obj, key) { return Object.prototype.hasOwnProperty.call(obj, key); }

  function query() {
    try { return new URLSearchParams(window.location.search); }
    catch (e) { return { get: function () { return null; } }; }
  }

  /* A site path with no query or hash; "/x/index.html" folds to "/x/". */
  function sitePath(pathname) {
    var p = String(pathname || '').replace(/\/index\.html$/, '/');
    return PATH_PATTERN.test(p) ? p : 'unknown';
  }

  function referrerUrl() {
    if (!document.referrer) return null;
    try { return new URL(document.referrer); } catch (e) { return null; }
  }

  /* ── Context for this page view (computed once, never stored) ── */
  var params = query();
  var here = sitePath(window.location.pathname);
  var ref = referrerUrl();
  var internal = !!(ref && ref.origin === window.location.origin);

  var context = {
    // The on-site page that led here, or this page when the visit started here.
    source_page: internal ? sitePath(ref.pathname) : here,
    // Known only when the visit started on this page; nothing carries it across pages.
    landing_page: internal ? 'unknown' : here,
    // The other site's origin only (browsers send no more by default).
    referrer: !document.referrer ? 'none'
      : internal ? 'internal'
      : (ref && /^https?:$/.test(ref.protocol) ? ref.origin : 'unknown')
  };

  var intentParam = params.get('intent');
  var intentKey = intentParam && has(INTENTS, intentParam) ? intentParam : null;
  var serviceParam = params.get('service');
  var requestedService = serviceParam && ID_PATTERN.test(serviceParam) ? serviceParam : null;

  var utm = {};
  UTM_KEYS.forEach(function (key) {
    var value = (params.get(key) || '').trim();
    if (value && UTM_PATTERN.test(value)) utm[key] = value;
  });

  /* ── Analytics, only with consent ── */
  function analyticsAllowed() {
    var c = window.CorstarConsent;
    return !!(c && typeof c.get === 'function' && c.get('analytics') === true);
  }

  function track(name, eventParams) {
    if (!analyticsAllowed() || typeof window.gtag !== 'function') return false;
    window.gtag('event', name, eventParams);
    return true;
  }

  /* ── Forms ── */
  function newSubmissionId() {
    var c = window.crypto;
    if (c && typeof c.randomUUID === 'function') return c.randomUUID();
    if (c && typeof c.getRandomValues === 'function') {
      var bytes = new Uint8Array(16);
      c.getRandomValues(bytes);
      return Array.prototype.map.call(bytes, function (b) { return (b + 256).toString(16).slice(1); }).join('');
    }
    return 'unavailable';
  }

  function setField(form, name, value) {
    var input = form.querySelector('input[type="hidden"][name="' + name + '"]');
    if (!input) {
      input = document.createElement('input');
      input.type = 'hidden';
      input.name = name;
      form.appendChild(input);
    }
    input.value = value;
  }

  function fieldValue(form, name) {
    var el = form.elements[name];
    return el && typeof el.value === 'string' ? el.value : '';
  }

  function prepareForm(form) {
    if (form.dataset.leadReady) return;
    form.dataset.leadReady = 'true';

    setField(form, 'source_page', context.source_page);
    setField(form, 'landing_page', context.landing_page);
    setField(form, 'referrer', context.referrer);
    Object.keys(utm).forEach(function (key) { setField(form, key, utm[key]); });
    setField(form, 'submission_id', newSubmissionId());
    if (intentKey) setField(form, 'conversion_type', INTENTS[intentKey]);

    // Preselect ?service= only when it is one of the form's own options.
    var select = form.querySelector('select[name="service_interest"]');
    var chosen = null;
    if (select && requestedService) {
      chosen = Array.prototype.find.call(select.options, function (o) {
        return o.value === requestedService;
      }) || null;
      if (chosen) chosen.selected = true;
    }

    var note = form.querySelector('[data-lead-context]');
    if (note && (chosen || INTENT_PHRASES[intentKey])) {
      var lead = INTENT_PHRASES[intentKey] || 'Asking';
      note.textContent = chosen
        ? lead + (INTENT_PHRASES[intentKey] ? ' for ' : ' about ') + chosen.textContent.trim() + '. You can change the service below.'
        : lead + '.';
      note.hidden = false;
    }

    var subject = form.querySelector('input[type="hidden"][name="subject"]');
    var baseSubject = subject ? subject.value : '';

    // Label the email subject with allowlisted ids so the inbox can sort leads.
    form.addEventListener('corstar:lead-before-submit', function () {
      if (!subject) return;
      var service = fieldValue(form, 'service_interest');
      var tags = [fieldValue(form, 'conversion_type') || 'inquiry'];
      if (service && ID_PATTERN.test(service)) tags.push(service);
      subject.value = baseSubject + ' [' + tags.join(' · ') + ']';
    });

    form.addEventListener('corstar:lead-submitted', function () {
      var type = fieldValue(form, 'conversion_type') || 'inquiry';
      var service = fieldValue(form, 'service_interest');
      var formId = fieldValue(form, 'form_id');
      track(type === 'quote_request' ? 'quote_request_success' : 'contact_form_success', {
        form_id: CTA_PATTERN.test(formId.replace(/-/g, '_')) ? formId : 'unknown',
        conversion_type: type,
        service_id: service && ID_PATTERN.test(service) ? service : 'none',
        page_path: here
      });
      // The next message from this page is a new lead with its own id.
      setField(form, 'submission_id', newSubmissionId());
      // The form is about to be reset, so the preselected service goes too.
      if (note) note.hidden = true;
    });
  }

  /* ── CTA clicks ── */
  function describeCta(link) {
    var href = link.getAttribute('href') || '';
    var tracked = link.getAttribute('data-cta');
    var id = tracked && CTA_PATTERN.test(tracked) ? tracked : null;

    if (/^tel:/i.test(href)) return { cta_id: id || 'phone_link', cta_intent: 'phone', destination: 'tel' };
    if (/^mailto:/i.test(href)) return { cta_id: id || 'email_link', cta_intent: 'email', destination: 'mailto' };

    var url;
    try { url = new URL(link.href); } catch (e) { return null; }
    if (url.origin !== window.location.origin) {
      // Off-site links report only that they left the site, never the URL.
      var declared = link.getAttribute('data-cta-intent');
      return id ? {
        cta_id: id,
        cta_intent: declared && CTA_PATTERN.test(declared) ? declared : 'external',
        destination: 'external'
      } : null;
    }
    var file = url.pathname.split('/').pop() || 'index.html';
    var pageIntent = PAGE_INTENTS[file];
    if (!pageIntent && !id) return null;

    var intent = url.searchParams.get('intent');
    var service = url.searchParams.get('service');
    return {
      cta_id: id || 'inline_link',
      cta_intent: intent && has(INTENTS, intent) ? intent : (pageIntent || 'navigation'),
      service_id: service && ID_PATTERN.test(service) ? service : 'none',
      destination: sitePath(url.pathname)
    };
  }

  document.addEventListener('click', function (e) {
    if (!analyticsAllowed()) return;
    var link = e.target && e.target.closest ? e.target.closest('a[href]') : null;
    if (!link) return;
    var cta = describeCta(link);
    if (!cta) return;
    cta.page_path = here;
    if (!cta.service_id) cta.service_id = 'none';
    track('cta_click', cta);
  }, true);

  /* ── Scheduler loads ──
     consent.js announces each load. Both scripts are deferred and consent.js
     runs first, so for a returning visitor with a saved choice the scheduler
     can load before this listener exists; init() picks those up. Each iframe
     is reported at most once. */
  function reportScheduler(host) {
    if (!host || host.getAttribute('data-consent-embed') !== 'appointmentScheduling') return;
    var frame = host.querySelector('iframe');
    if (!frame || frame.corstarLeadSeen) return;
    frame.corstarLeadSeen = true;
    track('booking_scheduler_load', {
      load_mode: host.hasAttribute('data-one-time') ? 'one_time' : 'saved_preference',
      page_path: here
    });
  }

  document.addEventListener('corstar:embed-loaded', function (e) {
    reportScheduler(e.target && e.target.closest ? e.target.closest('[data-consent-embed]') : null);
  });

  function init() {
    Array.prototype.forEach.call(document.querySelectorAll('form[data-lead-form]'), prepareForm);
    Array.prototype.forEach.call(document.querySelectorAll('[data-consent-embed="appointmentScheduling"]'), reportScheduler);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }

  window.CorstarLeads = { context: context, version: 1 };
})();
