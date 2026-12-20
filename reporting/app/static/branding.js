// Adapted from reporting/SCCM/demo.js. Progressive enhancement only: every page works without it.
(function () {
  'use strict';

  document.querySelectorAll('[data-review-filter]').forEach(function (root) {
    var toggle = root.querySelector('button[data-filter-toggle]');
    var status = root.querySelector('[role="status"]');
    var rows = Array.prototype.slice.call(root.querySelectorAll('tbody tr'));
    if (!toggle || !rows.length) { return; }
    var showAll = toggle.getAttribute('data-label-all') || 'Show all';
    var showReview = toggle.textContent;
    var noun = root.getAttribute('data-review-filter') || 'rows';

    function update(filtering) {
      toggle.setAttribute('aria-pressed', String(filtering));
      toggle.textContent = filtering ? showAll : showReview;
      rows.forEach(function (row) { row.hidden = filtering && !row.hasAttribute('data-review'); });
      if (status) {
        var visible = rows.filter(function (row) { return !row.hidden; }).length;
        status.textContent = 'Showing ' + visible + ' of ' + rows.length + ' ' + noun + '.';
      }
    }

    toggle.hidden = false;
    toggle.addEventListener('click', function () {
      update(toggle.getAttribute('aria-pressed') !== 'true');
    });
    // Printed reports always include every row.
    window.addEventListener('beforeprint', function () { if (toggle.getAttribute('aria-pressed') === 'true') { update(false); } });
  });

  document.querySelectorAll('[data-print]').forEach(function (button) {
    button.hidden = false;
    button.addEventListener('click', function () { window.print(); });
  });
}());
