// The guides' sidebar (build_guide.py --sidebar writes this file into each page; the page loads nothing from outside).
//
// The window scrolls the content; the sidebar is fixed and scrolls on its own. As the content scrolls, the section being
// read is highlighted, its chapter opens (and the chapter opened that way before closes, unless you opened it yourself),
// and the sidebar scrolls to keep the highlight in view. A chapter's arrow opens or closes its sections. In a narrow
// window the sidebar hides behind the Contents button; choosing a link, clicking outside or pressing Esc hides it again.
// Without this script every section is listed and nothing is highlighted, which still works.
(function () {
  'use strict';
  var doc = document, body = doc.body;
  var nav = doc.getElementById('guide-sidebar');
  if (!nav) return;
  doc.documentElement.classList.add('js');

  var byId = {};
  Array.prototype.forEach.call(nav.querySelectorAll('a[href^="#"]'), function (a) {
    byId[decodeURIComponent(a.getAttribute('href').slice(1))] = a;
  });
  var heads = Array.prototype.filter.call(doc.querySelectorAll('main.guide h2[id], main.guide h3[id]'), function (h) {
    return byId[h.id];
  });

  // Chapters you opened or closed yourself keep that state; the rest follow the scroll.
  var chosen = {};
  function setOpen(li, open) {
    li.classList.toggle('open', open);
    var b = li.querySelector('.disclose');
    if (b) b.setAttribute('aria-expanded', open ? 'true' : 'false');
  }

  var current = null, followed = null;
  function reveal(a) {
    var r = a.getBoundingClientRect(), n = nav.getBoundingClientRect();
    if (r.top < n.top + 8) nav.scrollTop += r.top - n.top - 48;
    else if (r.bottom > n.bottom - 8) nav.scrollTop += r.bottom - n.bottom + 48;
  }
  function update() {

    var line = 96, cur = null, i;
    for (i = 0; i < heads.length; i++) {
      if (heads[i].getBoundingClientRect().top <= line) cur = heads[i];
      else break;
    }
    // At the very bottom, a short last section never reaches the line: take the last heading on screen.
    if (window.innerHeight + window.scrollY >= doc.documentElement.scrollHeight - 2) {
      for (i = heads.length - 1; i >= 0; i--) {
        if (heads[i].getBoundingClientRect().top < window.innerHeight) { cur = heads[i]; break; }
      }
    }
    if (!cur && heads.length) cur = heads[0];
    var a = cur ? byId[cur.id] : null;
    if (a === current) return;
    if (current) {
      current.classList.remove('current');
      current.removeAttribute('aria-current');
      var was = current.closest('.chapter');
      if (was) was.classList.remove('current-chapter');
    }
    current = a;
    if (!a) return;
    a.classList.add('current');
    a.setAttribute('aria-current', 'location');
    var li = a.closest('.chapter');
    if (li) {
      li.classList.add('current-chapter');
      if (followed && followed !== li && chosen[followed.dataset.id] !== true) setOpen(followed, false);
      if (chosen[li.dataset.id] !== false) setOpen(li, true);
      followed = li;
    }
    reveal(a);
  }
  // Straight from the scroll event, not via requestAnimationFrame: a hundred-odd headings is cheap to walk, and the
  // highlight must not depend on the page being drawn (rAF never fires in a web view that is not on screen).
  window.addEventListener('scroll', update, { passive: true });
  window.addEventListener('resize', update);

  // The narrow-window toggle.
  var toggle = doc.querySelector('.sidebar-toggle'), scrim = doc.querySelector('.sidebar-scrim');
  function show(open) {
    body.classList.toggle('sidebar-open', open);
    if (toggle) toggle.setAttribute('aria-expanded', open ? 'true' : 'false');
    if (open && current) reveal(current);
  }
  if (toggle) toggle.addEventListener('click', function () { show(!body.classList.contains('sidebar-open')); });
  if (scrim) scrim.addEventListener('click', function () { show(false); });
  doc.addEventListener('keydown', function (e) {
    if (e.key === 'Escape' && body.classList.contains('sidebar-open')) show(false);
  });

  nav.addEventListener('click', function (e) {
    var b = e.target.closest('.disclose');
    if (b) {
      var li = b.closest('.chapter'), open = !li.classList.contains('open');
      setOpen(li, open);
      chosen[li.dataset.id] = open;
      return;
    }
    if (e.target.closest('a')) show(false);
  });

  update();
})();
