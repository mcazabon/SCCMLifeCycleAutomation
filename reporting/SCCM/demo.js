document.querySelectorAll('[data-lifecycle-demo]').forEach(function (root) {
  const toggle = root.querySelector('button');
  const rows = Array.from(root.querySelectorAll('tbody tr'));
  toggle.addEventListener('click', function () {
    const filtering = toggle.getAttribute('aria-pressed') !== 'true';
    toggle.setAttribute('aria-pressed', String(filtering));
    toggle.textContent = filtering ? 'Show all devices' : 'Show review queue';
    rows.forEach(row => { row.hidden = filtering && !row.hasAttribute('data-review'); });
    root.querySelector('[role="status"]').textContent =
      'Showing ' + rows.filter(row => !row.hidden).length + ' of ' + rows.length + ' sample devices.';
  });
});
