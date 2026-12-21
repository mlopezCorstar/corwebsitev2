/* main.js — nav toggle, lazy-load, skip link */
(function () {
  'use strict';

  /* Header and footer menus are written into each page by scripts/build.pl
     from data/navigation.json, so they work without JavaScript. */

  /* ── Typography polish ──
     Keep the final two words together in running marketing copy so headings,
     card descriptions, and calls to action do not end with a one-word orphan.
     The visible wording is unchanged; only the final break opportunity moves. */
  function preventOrphans() {
    const elements = document.querySelectorAll(
      'main h1, main h2, main h3, main h4, main p, main li'
    );

    elements.forEach((element) => {
      const textNodes = [];
      const collectTextNodes = (node) => {
        node.childNodes.forEach((child) => {
          if (child.nodeType === Node.TEXT_NODE) textNodes.push(child);
          if (child.nodeType === Node.ELEMENT_NODE) collectTextNodes(child);
        });
      };

      collectTextNodes(element);
      const finalTextNode = [...textNodes].reverse().find((node) =>
        /\S+\s+\S+\s*$/.test(node.nodeValue || '')
      );
      if (!finalTextNode) return;

      const originalValue = finalTextNode.nodeValue;
      finalTextNode.nodeValue = finalTextNode.nodeValue.replace(
        /(\S+)\s+(\S+)(\s*)$/,
        '$1\u00A0$2$3'
      );

      // Keep the last two words together when space allows, but never create
      // horizontal overflow on narrow screens or unusually long headings.
      if (element.scrollWidth > element.clientWidth + 1) {
        finalTextNode.nodeValue = originalValue;
      }
    });
  }

  /* ── Mobile nav ── */
  function initNav() {
    const toggle = document.querySelector('.nav__toggle');
    const nav    = document.querySelector('.nav');
    if (!toggle || !nav) return;

    const isOpen = () => nav.classList.contains('nav--open');
    // One place keeps the class, aria-expanded and the button's name in step.
    function setMenu(open) {
      nav.classList.toggle('nav--open', open);
      toggle.setAttribute('aria-expanded', String(open));
      toggle.setAttribute('aria-label', open ? 'Close menu' : 'Open menu');
    }

    toggle.addEventListener('click', () => setMenu(!isOpen()));

    // Dropdown menus (click + keyboard accessible; hover is handled in CSS)
    const dropdownToggles = nav.querySelectorAll('.nav__dropdown-toggle');
    function closeDropdowns(except) {
      dropdownToggles.forEach((t) => {
        if (t === except) return;
        t.setAttribute('aria-expanded', 'false');
        const panel = t.nextElementSibling;
        if (panel) panel.classList.remove('is-open');
      });
    }
    // Escape also hides a menu that hover or focus opened, and brings focus
    // back to its button rather than leaving it on a hidden link.
    function dismissDropdowns() {
      dropdownToggles.forEach((t) => {
        const item = t.parentElement;
        const panel = t.nextElementSibling;
        if (panel && panel.contains(document.activeElement)) t.focus();
        if (item.matches(':hover') || item.contains(document.activeElement)) item.classList.add('is-dismissed');
      });
      closeDropdowns(null);
    }
    dropdownToggles.forEach((toggleBtn) => {
      const item = toggleBtn.parentElement;
      const panel = toggleBtn.nextElementSibling;
      toggleBtn.addEventListener('click', (e) => {
        e.stopPropagation();
        const open = toggleBtn.getAttribute('aria-expanded') === 'true';
        item.classList.remove('is-dismissed');
        closeDropdowns(toggleBtn);
        toggleBtn.setAttribute('aria-expanded', String(!open));
        if (panel) panel.classList.toggle('is-open', !open);
      });
      item.addEventListener('mouseleave', () => {
        if (!item.contains(document.activeElement)) item.classList.remove('is-dismissed');
      });
      item.addEventListener('focusout', (e) => {
        if (!item.contains(e.relatedTarget) && !item.matches(':hover')) item.classList.remove('is-dismissed');
      });
    });

    // Close on outside click
    document.addEventListener('click', (e) => {
      if (nav.contains(e.target)) return;
      closeDropdowns(null);
      if (isOpen()) setMenu(false);
    });

    // Close the compact menu when keyboard focus moves on past it
    nav.addEventListener('focusout', (e) => {
      if (isOpen() && e.relatedTarget && !nav.contains(e.relatedTarget)) setMenu(false);
    });

    // Escape: close the compact menu (focus back on its button), else any dropdown
    document.addEventListener('keydown', (e) => {
      if (e.key !== 'Escape') return;
      if (isOpen()) {
        closeDropdowns(null);
        setMenu(false);
        toggle.focus();
      } else {
        dismissDropdowns();
      }
    });

    // Mark active page link (leaf links + their parent dropdown trigger)
    const here = window.location.pathname.replace(/index\.html$/, '').replace(/\/$/, '');
    const links = nav.querySelectorAll('.nav__links a');
    links.forEach((link) => {
      const href = link.getAttribute('href');
      if (!href || href.startsWith('#') || href.startsWith('tel:')) return;
      const linkPath = new URL(link.href).pathname.replace(/index\.html$/, '').replace(/\/$/, '');
      if (linkPath && linkPath === here) {
        link.setAttribute('aria-current', 'page');
        // Reflect active state on the parent dropdown trigger, if any
        const parentItem = link.closest('.nav__item--has-dropdown');
        if (parentItem) {
          const trigger = parentItem.querySelector('.nav__dropdown-toggle');
          if (trigger) trigger.setAttribute('aria-current', 'true');
        }
      }
    });
  }

  /* ── Lazy-load images ── */
  function initLazyLoad() {
    const imgs = document.querySelectorAll('img[data-src]');
    if (!imgs.length) return;
    const io = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) {
          const img = entry.target;
          img.src = img.dataset.src;
          if (img.dataset.srcset) img.srcset = img.dataset.srcset;
          img.removeAttribute('data-src');
          io.unobserve(img);
        }
      });
    }, { rootMargin: '200px' });
    imgs.forEach((img) => io.observe(img));
  }

  /* ── Stats counter ── */
  function initCounters() {
    const stats = document.querySelectorAll(
      '.trust-stat__number[data-target], .trust-stat__number[data-animate-value]'
    );
    if (!stats.length) return;

    if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;

    const io = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (!entry.isIntersecting) return;
        const el     = entry.target;
        const value  = el.dataset.animateValue || '';
        const target = parseInt(el.dataset.target, 10);
        const suffix = el.dataset.suffix || '';
        const dur    = 1200;
        const start  = performance.now();

        el.setAttribute('data-counted', '');

        /* Text-only values use the same observed entry fade as the counters. */
        if (value && !/\d/.test(value)) {
          io.unobserve(el);
          return;
        }

        function step(now) {
          const elapsed = Math.min((now - start) / dur, 1);
          const ease    = 1 - Math.pow(1 - elapsed, 3);
          el.textContent = value
            ? value.replace(/\d+/g, (number) => Math.round(ease * parseInt(number, 10)))
            : Math.round(ease * target) + suffix;

          if (elapsed === 1 && value) el.textContent = value;
          if (elapsed < 1) requestAnimationFrame(step);
        }
        requestAnimationFrame(step);
        io.unobserve(el);
      });
    }, { threshold: 0.3 });
    stats.forEach((el) => io.observe(el));
  }

  document.addEventListener('DOMContentLoaded', () => {
    preventOrphans();
    initNav();
    initLazyLoad();
    initCounters();
  });
})();
