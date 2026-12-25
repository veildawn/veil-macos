// Boot prototype harness (plain scripts so file:// double-click works without CORS)

(function initPrototype() {
  const params = new URLSearchParams(location.search);
  const valid = ['A2', 'A', 'B', 'C'];
  if (!valid.includes(State.variant)) State.variant = 'A';
  if (params.get('w') === 'full') State.inspectorW = 'full';
  else if (params.get('w') && !isNaN(Number(params.get('w')))) State.inspectorW = Number(params.get('w'));
  if (params.get('mode') === 'wall') State.viewB = 'wall';
  if (params.get('mode') === 'focus') State.viewB = 'focus';
  if (params.get('mode') === 'library') State.viewC = 'library';
  if (params.get('compare') === '1') {
    State.viewB = 'focus';
    State.selectedId = 'sim-18pro';
    State.pinnedId = 'emu-pixel9';
    devById('emu-pixel9').agentThreadID = '';
    devById('emu-pixel9').controller = true;
  }

  Studio.init(params);
  bindTouchGestures();
  bindGlobalDismiss();

  document.getElementById('ps-prev').addEventListener('click', () => cycleVariant(-1));
  document.getElementById('ps-next').addEventListener('click', () => cycleVariant(1));
  document.querySelectorAll('#ps-tabs button').forEach(b => {
    b.addEventListener('click', () => setVariant(b.getAttribute('data-v')));
  });
  document.querySelectorAll('#proto-switcher [data-w]').forEach(b => {
    b.addEventListener('click', () => {
      const w = b.getAttribute('data-w') === 'full' ? 'full' : Number(b.getAttribute('data-w'));
      toggleInspectorWidth(w);
    });
  });
  document.getElementById('ps-theme').addEventListener('click', () => {
    State.theme = State.theme === 'dark' ? 'light' : 'dark';
    renderAll();
  });
  document.getElementById('ps-state-btn').addEventListener('click', (e) => {
    e.stopPropagation();
    State.showStatePanel = !State.showStatePanel;
    renderStatePanel();
  });
  document.getElementById('ps-scenario-btn').addEventListener('click', (e) => {
    openScenarioMenu(e);
  });

  // Render an initial VP log entry representing the running iPhone preview session
  pushLog('boot', devById('sim-18pro'), {}, '示例初始状态：iPhone 18 Pro 已由 Veil 启动并就绪');

  renderAll();

  if (window.ResizeObserver) {
    const ro = new ResizeObserver(() => fitPhones());
    ro.observe(document.getElementById('inspector'));
  }

  if (State.variant !== 'A2' && params.get('clean') !== '1') {
    setTimeout(() => {
      toast('原型就绪：按 ← / → 或底部 A B C 切换方案；右上角 ↙↘ 或底部「全宽」切换宽屏布局', 'sliders', 5200);
    }, 500);
  }
})();
