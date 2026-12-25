Studio.panel = function (d, bottom) {
  return `<aside class="v2-panel ${bottom ? 'bottom' : ''}" ${bottom ? `style="flex-basis:${this.sheet}px"` : ''}>
    ${bottom ? '<div class="v2-grip" onpointerdown="Studio.resize(event)"></div>' : ''}
    <div class="seg">${['控制', '应用', '调试'].map((t) => `<button class="grow ${this.tab === t ? 'active' : ''}" onclick="Studio.tab='${t}';renderAll()">${t}</button>`).join('')}</div>
    <main>${this.controls?.(d) || ''}</main></aside>`;
};
Studio.resize = function (e) {
  const grip = e.currentTarget,
    panel = grip.parentElement;
  const h = panel.offsetHeight;
  grip.setPointerCapture(e.pointerId);
  grip.onpointermove = (ev) => {
    this.sheet = Math.max(135, Math.min(panel.parentElement.clientHeight * 0.55, h + e.clientY - ev.clientY));
    panel.style.flexBasis = this.sheet + 'px';
  };
  grip.onlostpointercapture = () => (grip.onpointermove = null);
};
Studio.line = function (icon, title, action, value = '', disabled = false) {
  return `<button class="v2-line" onclick="${action}" ${disabled ? 'disabled' : ''}>${iconSvg(icon)}
    <span class="grow">${title}</span><small>${value}</small>${iconSvg('chevron-right')}</button>`;
};
Studio.controls = function (d) {
  const id = d.id,
    sim = isSimulatedDev(d),
    disabled = !canControl(d);
  const command = (icon, title, op, arg = '', value = '') =>
    this.line(icon, title, `uiAction('${id}','${op}','${arg}')`, value, disabled);
  const setting = (icon, title, op, value = '') =>
    this.line(icon, title, `openSimToolsAt('${id}','${op}')`, value, disabled);
  const info = `<h4>设备信息</h4><p>${d.name} · ${d.version}<br>${framePixels(d).join(' × ')} · 低帧率预览${d.owned ? '<br>Veil 托管 · 空闲 15 分钟自动关闭' : ''}</p>`;
  if (this.tab === '应用') {
    return `<h4>应用与指令</h4>${commandComposerHTML(d, 'studio', { chips: false })}
      <h4>快速启动</h4>${command('layers', 'Veil Demo', 'launch', 'com.veil.demo')}
      ${command('settings', '设置', 'launch', isAndroidDev(d) ? 'com.android.settings' : 'com.apple.Preferences')}
      <h4>文件</h4><button class="dropzone block" data-drop-device="${id}" onclick="chooseFileForDevice('${id}')" ${disabled ? 'disabled' : ''}>
      ${iconSvg('upload')} ${d.kind === 'ios' ? '安装应用' : '安装应用或导入媒体'}</button><p>也可将文件拖到设备画面。</p>`;
  }
  if (this.tab === '调试') {
    let debug = '';
    if (d.kind === 'simulator') {
      debug = setting('pin-map', '模拟定位', 'setLocation', esc(d.location || '关闭'));
      if (d.location) debug += command('x', '清除定位', 'clearLocation');
      if (d.owned)
        debug += setting('bell', '测试推送', 'testPush') + setting('shield', '应用权限', 'appPermission');
    }
    if (d.kind === 'emulator')
      debug = this.line(
        'terminal',
        '端口反向映射',
        `openPortsModal('${id}')`,
        d.portForwards.length,
        disabled,
      );
    return info + debug + this.line('info', '环境诊断', "State.modal={type:'env'};renderModal()");
  }
  const grant =
    d.agentThreadID || d.grantedUntil > Date.now()
      ? this.line('hand', '撤销授权并接管', `takeoverDevice('${id}')`)
      : !sim || d.owned
        ? this.line('shield', '授权给当前线程', `requestGrant('${id}')`, '15 分钟', disabled)
        : '';
  const hw = isAndroidDev(d)
    ? `<h4>硬件按键</h4><div class="row">${['power', 'volumeDown', 'volumeUp', 'enter']
        .map((k, i) =>
          tool(
            ['power', 'volume-down', 'volume-up', 'keyboard'][i],
            ['电源键', '音量减', '音量加', '回车键'][i],
            `uiAction('${id}','hardwareKey','${k}')`,
            false,
            disabled,
          ),
        )
        .join('')}</div>`
    : '';
  const screen = sim
    ? `<h4>显示</h4>
    <div class="v2-line">${iconSvg('moon')}<span class="grow">深色模式</span><button role="switch" aria-label="深色模式" aria-checked="${d.dark}" class="switch ${d.dark ? 'on' : ''}" ${disabled ? 'disabled' : ''} onclick="uiAction('${id}','${d.dark ? 'appearanceLight' : 'appearanceDark'}')"></button></div>
    ${setting('type', '文字大小', 'fontSize', { small: '小', normal: '默认', large: '大', accessibility: '辅助大字' }[d.fontSize])}
    ${d.kind === 'emulator' ? setting('rotate', '屏幕旋转', 'rotation', d.rotationAuto ? '自动' : d.rotation * 90 + '°') + setting('wifi', '网络', 'network', d.wifiOn ? 'Wi-Fi' : 'Wi-Fi 已关闭') : ''}`
    : '';
  return `<h4>控制权</h4>
    <div class="v2-line">${iconSvg(d.agentThreadID ? 'bot' : 'user')}${esc(d.agentName || (disabled ? '仅观看' : '由你控制'))}${d.agentThreadID ? ' · ' + (d.agentThreadID === State.threadID ? '当前线程' : '其他线程') : ''}</div>
    ${grant}<p>${!isAndroidDev(d) ? 'iOS 画面仅供预览，可在「应用」中发送指令。' : '接管后可直接点击或滑动画面。'}</p>
    ${screen}${hw}
    <h4>协作</h4>${this.line('clock', '最近活动', 'Studio.recent=!Studio.recent;renderAll()', this.recent ? '收起' : '展开')}
    ${this.recent ? this.history(d) : ''}
    <div class="v2-line">${iconSvg('hand')}<span class="grow">显示智能体操作</span>
    <button role="switch" aria-label="显示智能体操作" aria-checked="${this.feedback}" class="switch ${this.feedback ? 'on' : ''}" onclick="Studio.feedback=!Studio.feedback;renderAll()"></button></div>
    ${info}`;
};
Studio.history = function (d) {
  const names = {
    takeover: '接管设备',
    grant: '授权当前线程',
    boot: '启动设备',
    launch: '启动应用',
    tap: '点击',
    swipe: '滑动',
    pasteText: '写入剪贴板',
    text: '输入文字',
    appearanceDark: '深色模式',
    appearanceLight: '浅色模式',
    home: '主屏幕',
    attach: '附加截图',
  };
  return (
    State.logs
      .filter((l) => l.payload.id === d.id)
      .slice(0, 10)
      .map(
        (l) =>
          `<p>${l.ts}　${l.payload.actor === 'agent' ? '智能体' : '你'}　${esc(names[l.op] || l.op)}</p>`,
      )
      .join('') || '<p>暂无操作</p>'
  );
};
Studio.activity = function (event, id) {
  const d = devById(id);
  openMenuAt(
    `<div style="padding:14px"><b>${esc(d.agentName || d.name)} · 最近活动</b>${this.history(d)}</div>`,
    Math.max(10, Math.min(innerWidth - 290, event.clientX - 130)),
    100,
    270,
    true,
  );
};
Studio.more = function (e, id) {
  const d = devById(id);
  const entries = [
    menuItem('expand', '放大', `Studio.zoom(devById('${id}'),1.25)`),
    menuItem('restore', '适应窗口　⌘0', `Studio.zoom(devById('${id}'),0)`),
    menuItem('phone', d.bare ? '显示机身' : '仅显示屏幕', `devById('${id}').bare=${!d.bare};renderAll()`),
  ];
  if (d.detached && canControl(d))
    entries.push(menuItem('app', '启动 Veil Demo', `uiAction('${id}','launch','com.veil.demo')`));
  if (canControl(d) && isSimulatedDev(d))
    entries.push('<div class="menu-sep"></div>' + menuItem('power', '关机…', `Studio.shutdown('${id}')`));
  openMenuFromEvent(e, entries.join(''));
};
// Only the prototype harness supplies these events and absolute deadlines.
Studio.scenes = function (d) {
  const entries = [];
  if (d?.state === 'ready' && !needsConsent(d)) {
    entries.push(
      menuItem('bot', '智能体开始操作', 'Studio.simulateAgent()'),
      menuItem('alert', '连接中断', 'simScenarioPreviewFail()'),
      menuItem('bell', '推送测试通知', 'simScenarioPush()'),
    );
    if (!d.detached && canControl(d))
      entries.push(menuItem('pip', '其他窗口控制设备', 'currentDevice().otherWindow=true;renderAll()'));
    if (d.owned)
      entries.push(
        menuItem('clock', '模拟空闲即将关机', 'currentDevice().idleUntil=Date.now()+60000;renderAll()'),
      );
  }
  if (d) entries.push(menuItem('x', '移除当前设备', 'Studio.remove(false)'));
  entries.push(
    menuItem('grid', '无可用设备', 'Studio.remove(true)'),
    menuItem('refresh', '重置演示', 'location.reload()'),
  );
  return entries.join('');
};
Studio.remove = function (all) {
  for (const d of State.devices) {
    if (all || d === currentDevice()) {
      d.removed = true;
      d.detached = false;
      d.grantedUntil = d.idleUntil = 0;
      if (Capture.id === d.id) Capture.id = '';
    }
  }
  State.selectedId = '';
  this.picker = this.immersive = false;
  this.query = '';
  this.filter = '全部';
  renderAll();
};
Studio.simulateAgent = function () {
  const d = currentDevice();
  if (!d || d.previewFailed || needsConsent(d)) return;
  markActive(d);
  d.otherWindow = false;
  Object.assign(d, {
    agentThreadID: State.threadID,
    agentName: 'Claude Code',
    controller: false,
    app: 'demo',
  });
  pushLog('launch', d, { actor: 'agent', argument: 'com.veil.demo' });
  renderAll();
  if (this.feedback) toast('智能体已启动 Veil Demo', 'bot');
  if (!isAndroidDev(d)) return;
  for (const [i, op] of ['tap', 'swipe'].entries()) {
    setTimeout(
      () => {
        if (!d.agentThreadID || d.previewFailed || d.removed || State.variant !== 'A2') return;
        const [w, h] = framePixels(d);
        const touch = { actor: 'agent', x: Math.floor(w * 0.5), y: Math.floor(h * 0.65) };
        if (i) Object.assign(touch, { end_x: touch.x, end_y: Math.floor(h * 0.4) });
        pushLog(op, d, touch);
        if (!this.feedback) return;
        const screen = document.querySelector(`.v2-view [data-screen-dev="${d.id}"]`);
        if (!screen) return;
        const mark = document.createElement('div');
        mark.className = i ? 'touch-swipe-line' : 'touch-ripple';
        mark.style.cssText =
          'left:50%;top:65%;background:var(--purple);' +
          (i ? 'width:' + screen.getBoundingClientRect().height / 4 + 'px;transform:rotate(-90deg)' : '');
        screen.appendChild(mark);
        setTimeout(() => mark.remove(), 650);
      },
      450 + i * 850,
    );
  }
};
Studio.deadlines = function (d) {
  const id = d.id;
  if (d.idleUntil)
    return `<div class="v2-alert">空闲关机 · <span data-clock="idleUntil"></span>
    <button class="btn sm" onclick="markActive(devById('${id}'));renderAll()">继续使用</button>
    <button class="btn sm" onclick="shutdownDevice('${id}')">立即关闭</button></div>`;
  if (d.grantedUntil > Date.now())
    return `<div class="v2-alert">授权剩余 <span data-clock="grantedUntil"></span>
    <button class="btn sm" onclick="takeoverDevice('${id}')">撤销授权</button></div>`;
  return '';
};
Studio.tick = function () {
  for (const d of State.devices) {
    if (d.grantedUntil && d.grantedUntil <= Date.now()) {
      d.grantedUntil = 0;
      d.agentThreadID = '';
      d.agentName = '';
      d.controller = d.state === 'ready';
      renderAll();
      return;
    }
    if (
      State.variant === 'A2' &&
      !d.removed &&
      d.state === 'ready' &&
      d.owned &&
      !d.idleUntil &&
      Date.now() - d.lastActive >= 14 * 60000
    ) {
      d.idleUntil = d.lastActive + 15 * 60000;
      renderAll();
      return;
    }
    if (d.idleUntil && d.idleUntil <= Date.now()) {
      d.idleUntil = 0;
      if (d.owned) shutdownDevice(d.id);
    }
  }
  document.querySelectorAll('[data-clock]').forEach((el) => {
    const d = devById(el.closest('[data-stage]').getAttribute('data-stage'));
    const seconds = Math.max(0, Math.ceil((d[el.getAttribute('data-clock')] - Date.now()) / 1000));
    el.textContent = Math.floor(seconds / 60) + ':' + String(seconds % 60).padStart(2, '0');
  });
};
setInterval(() => Studio.tick(), 1000);
