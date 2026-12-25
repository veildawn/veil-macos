// A v2 shares the inventory, simulated frames and command dispatcher with A/B/C.
function tool(icon, label, action, selected = false, disabled = false) {
  return `<button class="icon-btn ${selected ? 'selected' : ''}" title="${label}" aria-label="${label}"
    ${disabled ? 'disabled' : ''} onclick="${action}">${iconSvg(icon)}</button>`;
}
function menuItem(icon, label, action) {
  return `<button class="menu-item" onclick="closePopover();${action}">${iconSvg(icon)}${label}</button>`;
}
const Studio = {
  immersive: false,
  picker: false,
  tab: '控制',
  query: '',
  filter: '全部',
  folded: new Set(['Android 模拟器']),
  sheet: 270,
  layout: '',
  feedback: true,
  recent: false,
  favorites: new Set(),
  previous: '',
  prefs: {
    narrow: { list: false, panel: false },
    medium: { list: true, panel: false },
    wide: { list: true, panel: true },
  },
  init(params) {
    if (State.variant === 'A2') {
      if (!params.has('w')) State.inspectorW = 560;
      // The demo conversation has already previewed this simulator.
      this.resume();
    }
    this.floatObserver = new ResizeObserver((entries) => {
      for (const { target } of entries) {
        if (!target.isConnected || !(target instanceof HTMLElement)) continue;
        const d = devById(target.dataset.floatWin);
        d.fw = target.offsetWidth;
        d.fh = target.offsetHeight;
      }
    });
    this.observer = new ResizeObserver(() => fitPhones());
    new ResizeObserver(() => {
      if (State.variant === 'A2' && this.layout !== this.size()) renderAll();
    }).observe(document.getElementById('inspector-body'));
    document.addEventListener('keydown', (e) => {
      if (State.variant !== 'A2' || State.popover || State.modal) return;
      if (e.key === 'Escape') {
        if (this.picker) this.picker = false;
        else if (this.immersive) this.immersive = false;
        else if (this.layout !== 'wide') this.pref.panel = false;
        renderAll();
      }
      if (e.target instanceof HTMLInputElement || e.target instanceof HTMLTextAreaElement) return;
      if (e.code === 'Space') this.space = true;
      if (e.metaKey && e.key === '0' && currentDevice()) {
        e.preventDefault();
        this.zoom(currentDevice(), 0);
      }
    });
    window.addEventListener('keyup', (e) => {
      if (e.code === 'Space') this.space = false;
    });
    window.addEventListener('blur', () => (this.space = false));
  },
  resume() {
    const sims = State.devices.filter((d) => !d.removed && isSimulatedDev(d) && d.state === 'ready');
    const chosen =
      sims.find((d) => d.agentThreadID === State.threadID) ||
      sims.find((d) => d.id === this.last) ||
      (sims.length === 1 ? sims[0] : null);
    State.selectedId = chosen?.id || '';
  },
  last: 'sim-18pro',
  leave() {
    this.picker = this.immersive = false;
    Capture.id = '';
    for (const d of State.devices) d.otherWindow = false;
    this.observer.disconnect();
    if (!currentDevice()) State.selectedId = 'sim-18pro';
  },
  size() {
    const width = document.getElementById('inspector-body').clientWidth;
    return width >= 960 ? 'wide' : width >= 660 ? 'medium' : 'narrow';
  },
  get pref() {
    return this.prefs[this.layout];
  },
  render(body) {
    this.layout = this.size();
    const d = currentDevice();
    const list = !this.immersive && (this.pref.list || !d);
    const panel =
      !this.immersive &&
      this.pref.panel &&
      d?.state === 'ready' &&
      !d.detached &&
      !needsConsent(d) &&
      Capture.id !== d.id;
    const priorPanel = body.querySelector('.v2-panel main');
    const priorScroll = this.previous === d?.id && this.previousTab === this.tab ? priorPanel?.scrollTop : 0;
    const bottom = this.layout === 'narrow' || (list && this.layout === 'medium');
    const scroll = body.querySelector('.v2-rows')?.scrollTop || 0;
    body.innerHTML = `<div class="v2-root ${this.layout} ${this.immersive ? 'immersive' : ''}">
      ${list || this.picker ? this.inventory() : ''}
      ${this.picker ? '<button class="v2-shade" aria-label="关闭设备列表" onclick="Studio.togglePicker()"></button>' : ''}
      ${
        d
          ? `<div class="v2-center">
        ${this.stage(d)}
        ${bottom && panel ? this.panel(d, true) : ''}
      </div>${!bottom && panel ? this.panel(d, false) : ''}`
          : ''
      }
    </div>`;
    const rows = body.querySelector('.v2-rows');
    if (rows) rows.scrollTop = scroll;
    const nextPanel = body.querySelector('.v2-panel main');
    if (nextPanel) {
      if (priorPanel) nextPanel.parentElement.classList.add('stable');
      nextPanel.scrollTop = priorScroll || 0;
    }
    this.previousTab = this.tab;
    this.previous = d?.id;
  },
  mount() {
    fitPhones();
    this.floatObserver.disconnect();
    document.querySelectorAll('.float-win').forEach((el) => this.floatObserver.observe(el));
    this.observer.disconnect();
    document.querySelectorAll('.v2-view,.v2-edit').forEach((view) => this.observer.observe(view));
    this.tick();
    if (Capture.id) {
      bindAnnotateCanvas();
      redrawAnnotate();
    }
    if (this.picker) document.getElementById('v2-search')?.focus();
  },
  togglePicker() {
    this.query = '';
    this.filter = '全部';
    if (this.picker || this.layout === 'narrow' || this.immersive) this.picker = !this.picker;
    else this.pref.list = !this.pref.list;
    renderAll();
  },
  inventory() {
    const devices = State.devices.filter((d) => !d.removed);
    const groups = ['运行中', '真机', 'iOS 模拟器', 'Android 模拟器'];
    const group = (d) =>
      physicalDevice(d) ? 1 : ['ready', 'starting'].includes(d.state) ? 0 : isAndroidDev(d) ? 3 : 2;
    const q = this.query.trim().toLowerCase();
    const rows = groups
      .map((title, i) => {
        const items = devices
          .filter(
            (d) =>
              group(d) === i &&
              (d.name + ' ' + d.version).toLowerCase().includes(q) &&
              (this.filter === '全部' ||
                (this.filter === '运行中'
                  ? d.state === 'ready'
                  : this.filter === (isAndroidDev(d) ? 'Android' : 'iOS'))),
          )
          .sort((a, b) => Number(this.favorites.has(b.id)) - Number(this.favorites.has(a.id)));
        if (!items.length) return '';
        const hide = !q && this.folded.has(title);
        return `<button class="v2-group" onclick="Studio.fold('${title}')">${iconSvg(hide ? 'chevron-right' : 'chevron-down')}${title}<span>${items.length}</span></button>
        ${hide ? '' : items.map((d) => this.row(d)).join('')}`;
      })
      .join('');
    const count = devices.filter((d) => d.state === 'ready').length;
    return `<aside class="v2-list ${this.picker ? 'popup' : ''}">
      <header><strong>设备列表</strong><div class="grow"></div>${tool('refresh', '刷新设备', 'refreshDevices()')}${currentDevice() ? tool('panel-left', '收起列表', 'Studio.togglePicker()') : ''}</header>
      <label class="search-box">${iconSvg('search')}<input id="v2-search" class="inp" placeholder="搜索设备或系统版本" value="${esc(this.query)}" data-focus-key="v2-picker" oninput="Studio.query=this.value;renderAll()" onkeydown="Studio.searchKey(event)"></label>
      <div class="seg">${['全部', '运行中', 'iOS', 'Android'].map((f) => `<button class="grow ${f === this.filter ? 'active' : ''}" onclick="Studio.filter='${f}';renderAll()">${f}</button>`).join('')}</div>
      <div class="v2-rows" onkeydown="Studio.searchKey(event)">${rows || `<p>${devices.length ? '没有匹配的设备' : '没有可用设备，请安装模拟器或连接真机。'}</p>`}</div>
      <footer>${iconSvg('memory')}${count} 台运行中 · ${fmtMem(devices.reduce((n, d) => n + d.memoryBytes, 0)) || '空闲'}
        <div class="grow"></div>${tool(State.envIssues.length ? 'alert' : 'info', '环境与托管', "State.modal={type:'env'};renderModal()")}</footer>
    </aside>`;
  },
  row(d) {
    const id = d.id,
      selected = id === State.selectedId;
    return `<div data-row="${id}" class="v2-row ${selected ? 'chosen' : ''}" oncontextmenu="Studio.rowMenu(event,'${id}')">
      <button class="v2-select" onclick="Studio.select('${id}')">${kindIconHTML(d, 19)}
        <span class="grow"><b class="ellipsis">${this.favorites.has(id) ? '★ ' : ''}${esc(d.name)}</b>
        <small>${isAndroidDev(d) ? '' : 'iOS '}${esc(d.version)}${d.owned ? ' · Veil 托管' : d.state === 'ready' ? '' : ' · ' + stateLabel(d)}</small></span>
        ${d.detached ? iconSvg('pip') : d.agentThreadID ? iconSvg('bot') : d.state === 'ready' ? '<i></i>' : ''}</button>
      ${d.state === 'stopped' ? tool('play', '启动 ' + d.name, `Studio.start('${id}')`) : ''}
    </div>`;
  },
  stage(d, floating = false) {
    const id = d.id,
      ready = d.state === 'ready' && !needsConsent(d);
    const detached = d.detached && !floating;
    const agent = d.agentThreadID;
    const status = d.previewFailed
      ? '预览暂停'
      : d.otherWindow
        ? '其他窗口控制中'
        : agent
          ? '智能体控制中'
          : !isAndroidDev(d)
            ? '仅预览'
            : canControl(d)
              ? '由你控制'
              : '仅观看';
    return `<section class="v2-stage" data-stage="${id}">
      <header>
        ${floating ? '' : `<button class="v2-name" aria-label="切换设备" onclick="Studio.togglePicker()">${kindIconHTML(d)}<b class="ellipsis">${d.name}</b>${iconSvg('chevron-down')}</button>`}
        ${
          ready && !detached
            ? `<button class="v2-status ${agent ? 'agent' : ''}" onclick="Studio.activity(event,'${id}')">${agent ? iconSvg('bot') : '<i></i>'}${status}</button>
        ${d.otherWindow ? `<button class="btn sm" onclick="detachDevice('${id}')">显示控制窗口</button>` : ''}
        ${agent ? `<button class="btn sm primary" onclick="takeoverDevice('${id}')">接管</button>` : ''}`
            : ''
        }
        <div class="grow"></div>
        ${!floating && !this.immersive && ready && !detached ? tool('pip', '在浮窗中打开', `detachDevice('${id}')`, false, d.otherWindow) + tool('sliders', '控制面板', 'Studio.pref.panel=!Studio.pref.panel;renderAll()', this.pref.panel) : ''}
        ${!floating && State.inspectorW === 'full' ? tool(this.immersive ? 'restore' : 'expand', this.immersive ? '退出沉浸' : '沉浸查看', 'Studio.immersive=!Studio.immersive;renderAll()') : ''}
      </header>
      ${!detached && ready ? this.deadlines(d) : ''}
      ${detached || !ready ? this.placeholder(d) : this.frame(d)}
    </section>`;
  },
  frame(d) {
    if (Capture.id === d.id) return Capture.editor();
    const id = d.id,
      locked = !canControl(d);
    const cmd = (ic, title, op) => tool(ic, title, `uiAction('${id}','${op}')`, false, locked);
    return `<div class="v2-view ${deviceIconName(d)} ${d.bare ? 'bare' : ''} ${this.previous !== id ? 'switching' : ''}" data-drop-device="${id}" ondblclick="if(!event.target.closest('.phone-screen')) Studio.zoom(devById('${id}'),0)">
      ${phoneSlotHTML(d, { bezelButtons: true, style: 'width:100%;height:100%' })}
    </div>
    ${d.previewFailed ? `<div class="v2-failed">画面已暂停 · 连接中断 <button class="btn sm" onclick="retryPreview('${id}')">重试</button></div>` : ''}
    <div class="v2-tools">
      ${isAndroidDev(d) ? cmd('back', '返回', 'back') + cmd('home', '主屏幕', 'home') + cmd('rows', '最近任务', 'recents') + '<em></em>' : ''}
      ${tool('camera', '保存截图', `Capture.save('${id}')`)}
      ${tool('pen', '批注', `Capture.start('${id}')`)}
      ${isSimulatedDev(d) ? '<em></em>' + cmd(d.dark ? 'sun' : 'moon', '切换外观', d.dark ? 'appearanceLight' : 'appearanceDark') : ''}
      ${d.kind === 'emulator' ? tool('rotate', '旋转', `uiAction('${id}','rotation','${(d.rotation + 1) % 4}')`, false, locked) : ''}
      ${tool('more', '更多', `Studio.more(event,'${id}')`)}
    </div>`;
  },
  fit(slot, bezel, d) {
    const { w, h } = logicalSize(d);
    if (d.turning && Date.now() - d.turning < 100) {
      bezel.classList.add('v2-turn');
      d.turning = 0;
    }
    const border = d.bare ? 0 : 9;
    const s =
      Math.min((slot.clientWidth - 22) / (w + 2 * border), (slot.clientHeight - 18) / (h + 2 * border)) *
      (d.zoom || 1);
    const clamp = (v, max) => Math.sign(v || 0) * Math.max(0, Math.min(Math.abs(v || 0), max / 2));
    d.dx = clamp(d.dx, (w + 2 * border) * s - slot.clientWidth);
    d.dy = clamp(d.dy, (h + 2 * border) * s - slot.clientHeight);
    Object.assign(bezel.style, {
      width: w + 2 * border + 'px',
      height: h + 2 * border + 'px',
      position: 'absolute',
      transform: `translate(${d.dx}px,${d.dy}px) scale(${s})`,
    });
  },
  fold(title) {
    if (this.folded.has(title)) this.folded.delete(title);
    else this.folded.add(title);
    renderAll();
  },
  searchKey(e) {
    if (e.isComposing) return;
    const buttons = Array.from(document.querySelectorAll('.v2-select')).filter(
      (b) => b instanceof HTMLButtonElement,
    );
    const i = buttons.indexOf(e.target);
    if (e.key === 'Enter' && i < 0 && e.target.tagName === 'INPUT') buttons[0]?.click();
    if (!['ArrowDown', 'ArrowUp'].includes(e.key)) return;
    e.preventDefault();
    buttons[Math.max(0, Math.min(buttons.length - 1, i + (e.key === 'ArrowDown' ? 1 : -1)))]?.focus();
  },
  rowMenu(e, id) {
    e.preventDefault();
    const d = devById(id);
    const entries = [
      menuItem('pin', this.favorites.has(id) ? '取消收藏' : '收藏设备', `Studio.favorite('${id}')`),
      menuItem(
        'copy',
        '复制设备标识',
        `navigator.clipboard.writeText('${id}').then(()=>toast('已复制设备标识'),()=>toast('剪贴板不可用'))`,
      ),
    ];
    if (d.state === 'stopped') entries.push(menuItem('play', '启动', `Studio.start('${id}')`));
    if (isSimulatedDev(d) && canControl(d))
      entries.push(menuItem('power', '关机…', `Studio.shutdown('${id}')`));
    openMenuAt(
      entries.join(''),
      Math.min(innerWidth - 235, e.clientX),
      Math.min(innerHeight - 200, e.clientY),
    );
  },
  favorite(id) {
    if (this.favorites.has(id)) this.favorites.delete(id);
    else this.favorites.add(id);
    renderAll();
  },
  shutdown(id) {
    const d = devById(id);
    if (isSimulatedDev(d) && canControl(d) && confirm(`关闭 ${d.name}？`)) shutdownDevice(id);
  },
  select(id) {
    const d = devById(id);
    this.picker = false;
    this.query = '';
    if (this.immersive && d.state !== 'ready') this.immersive = false;
    if (d.detached) {
      renderAll();
      bringFloatToFront(d);
      return;
    }
    if (d.state === 'ready') {
      if (!isSimulatedDev(d) && id !== State.selectedId) d.privacyOk = false;
      openDevice(id);
    } else {
      State.selectedId = id;
      renderAll();
    }
  },
  entered(d) {
    this.query = '';
    this.picker = false;
    if (isSimulatedDev(d)) this.last = d.id;
    State.studioCmdArg = '';
  },
  start(id) {
    const d = devById(id);
    if (d.state !== 'stopped') return;
    this.select(id);
    if (isAndroidDev(d) && State.adbMissingScenario) return;
    bootDevice(id);
  },
  placeholder(d) {
    const id = d.id;
    let message = d.issues.map((key) => HINTS[key]).join(' ') || '已关机';
    let actions = `<button class="btn" onclick="refreshDevices()">刷新</button>`;
    if (d.state === 'ready' && needsConsent(d)) {
      message = '查看真机画面前需要确认';
      actions = `<button class="btn primary" onclick="openDevice('${id}')">连接真机</button>`;
    } else if (d.detached) {
      message = '画面已在浮窗中打开';
      actions = `<button class="btn" onclick="bringFloatToFront(devById('${id}'))">显示浮窗</button>
        <button class="btn" onclick="dockDevice('${id}')">放回检查器</button>`;
    } else if (d.state === 'starting') {
      message = d.waiting ? '等待首帧' : '正在启动';
      actions = '<progress aria-label="连接中"></progress>';
    } else if (d.state === 'stopped' && !d.issues.length) {
      actions = `<button class="btn primary" onclick="Studio.start('${id}')">${iconSvg('play')}启动</button>`;
    }
    return `<div class="v2-empty">${kindIconHTML(d, 54)}<strong>${d.name}</strong><span>${message}</span><div class="row">${actions}</div></div>`;
  },
};
Studio.float = function (d) {
  const id = d.id;
  const { x, y } = d.floatPos;
  return `<div class="float-win ${d.pinned ? 'pinned' : ''}" data-float-win="${id}"
    style="left:${Math.min(x, innerWidth - 350)}px;top:${Math.min(y, innerHeight - 390)}px;z-index:${d.z};width:${d.fw || 370}px;height:${d.fh || 640}px">
    <div class="float-win-bar" data-float-drag="${id}">
      <button class="tl r" aria-label="关闭浮窗" onclick="Studio.closeFloat('${id}')"></button>
      <b class="ellipsis">${d.name}</b><div class="grow"></div>
      ${tool('pin', d.pinned ? '取消置顶' : '置顶', `devById('${id}').pinned=${!d.pinned};renderAll()`, d.pinned)}
      ${tool('panel-right', '放回检查器', `dockDevice('${id}')`)}
    </div>${this.stage(d, true)}</div>`;
};
Studio.closeFloat = function (id) {
  devById(id).detached = false;
  if (Capture.id === id) Capture.end();
  else renderAll();
};
Studio.zoom = function (d, factor) {
  d.zoom = Math.max(1, Math.min(4, (d.zoom || 1) * factor));
  fitPhones();
};
document.addEventListener(
  'wheel',
  (e) => {
    if (!(e.target instanceof Element) || (!e.ctrlKey && !e.metaKey)) return;
    const view = e.target.closest('.v2-view');
    if (!view) return;
    e.preventDefault();
    Studio.zoom(devById(view.getAttribute('data-drop-device')), Math.exp(-e.deltaY / 320));
  },
  { passive: false },
);
document.addEventListener(
  'pointerdown',
  (e) => {
    if (!(e.target instanceof Element) || !Studio.space) return;
    const view = e.target.closest('.v2-view');
    if (!(view instanceof HTMLElement)) return;
    e.stopPropagation();
    e.preventDefault();
    const d = devById(view.dataset.dropDevice);
    const { dx, dy } = d;
    view.setPointerCapture(e.pointerId);
    view.onpointermove = (ev) => {
      d.dx = dx + ev.clientX - e.clientX;
      d.dy = dy + ev.clientY - e.clientY;
      fitPhones();
    };
    view.onlostpointercapture = () => (view.onpointermove = null);
  },
  true,
);
