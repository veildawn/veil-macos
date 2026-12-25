// Shared feature-complete UI fragments (each variant arranges them differently)

function opOptionsFor(d) {
  const opts = [];
  if (d.kind !== 'ios') opts.push({ v: 'openURL', label: '打开链接', icon: 'link', ph: 'HTTP 或 HTTPS 链接' });
  opts.push({ v: 'launch', label: '启动应用', icon: 'play', ph: '应用标识符，如 com.veil.demo' });
  if (d.kind !== 'ios') opts.push({ v: 'terminate', label: '终止应用', icon: 'stop', ph: '应用标识符，如 com.veil.demo' });
  if (isAndroidDev(d)) opts.push({ v: 'text', label: '输入文字', icon: 'type', ph: '英文字母、数字及空格' });
  if (d.kind === 'simulator') opts.push({ v: 'pasteText', label: '写入剪贴板', icon: 'clipboard', ph: 'UTF-8 / 中日韩文本' });
  return opts;
}

function ensureCmdOp(d, prefix) {
  const opts = opOptionsFor(d);
  const key = prefix + 'CmdOp';
  if (!opts.some(o => o.v === State[key])) State[key] = opts[0].v;
  return State[key];
}

function commandComposerHTML(d, prefix, opts = {}) {
  const curOp = ensureCmdOp(d, prefix);
  const argKey = prefix + 'CmdArg';
  const curArg = State[argKey] || '';
  const opDef = opOptionsFor(d).find(o => o.v === curOp);
  const canSend = canControl(d) && curArg.trim().length > 0;
  return `<div class="cmd-composer" style="display:flex;flex-direction:column;gap:7px">
    ${opts.showLabel ? `<div class="row" style="justify-content:space-between"><span class="form-label">远程指令</span><span class="muted small">${canControl(d) ? '已连接控制权' : (d.agentThreadID ? '智能体控制中' : '需要控制权')}</span></div>` : ''}
    <div class="row" style="gap:6px;align-items:stretch">
      <select class="inp" style="width:auto;flex-shrink:0;max-width:118px;padding:0 6px" data-focus-key="${prefix}-cmd-op" onchange="State['${argKey}']='';State['${prefix}CmdOp']=this.value;renderAll()">
        ${opOptionsFor(d).map(o => `<option value="${o.v}" ${o.v === curOp ? 'selected' : ''}>${o.label}</option>`).join('')}
      </select>
      <input class="inp grow" data-focus-key="${prefix}-cmd-arg" value="${esc(curArg)}" placeholder="${opDef ? opDef.ph : ''}"
        oninput="State['${argKey}']=this.value;document.getElementById('${prefix}-send-${d.id}').disabled=!this.value.trim()||${canControl(d) ? 'false' : 'true'}"
        onkeydown="if(event.key==='Enter')runComposerCmd('${prefix}','${d.id}')">
      <button class="btn primary" id="${prefix}-send-${d.id}" ${canSend ? '' : 'disabled'} onclick="runComposerCmd('${prefix}','${d.id}')" title="发送 (mobileAction)">发送</button>
    </div>
    ${opts.chips === false ? '' : `<div class="row" style="flex-wrap:wrap;gap:5px">
      ${curOp === 'launch' || curOp === 'terminate' ? `
        <button class="pill" style="cursor:pointer;height:22px" onclick="quickFillCmd('${prefix}','${argKey}','com.veil.demo')">com.veil.demo</button>
        <button class="pill" style="cursor:pointer;height:22px" onclick="quickFillCmd('${prefix}','${argKey}','${isAndroidDev(d) ? 'com.android.settings' : 'com.apple.Preferences'}')">${isAndroidDev(d) ? '设置' : '系统设置'}</button>
      ` : curOp === 'openURL' ? `
        <button class="pill" style="cursor:pointer;height:22px" onclick="quickFillCmd('${prefix}','${argKey}','https://developer.apple.com')">developer.apple.com</button>
        <button class="pill" style="cursor:pointer;height:22px" onclick="quickFillCmd('${prefix}','${argKey}','http://localhost:3000')">localhost:3000</button>
      ` : curOp === 'pasteText' ? `
        <button class="pill" style="cursor:pointer;height:22px" onclick="quickFillCmd('${prefix}','${argKey}','你好，来自 Veil 的剪贴板 ✨')">中文测试文本</button>
      ` : `
        <button class="pill" style="cursor:pointer;height:22px" onclick="quickFillCmd('${prefix}','${argKey}','Hello Veil 123')">Hello Veil 123</button>
      `}
    </div>`}
  </div>`;
}

function quickFillCmd(prefix, argKey, val) {
  State[argKey] = val;
  renderAll();
  requestAnimationFrame(() => {
    const el = document.querySelector(`[data-focus-key="${prefix}-cmd-arg"]`);
    if (el instanceof HTMLElement) el.focus();
  });
}

function runComposerCmd(prefix, devId) {
  const op = ensureCmdOp(devById(devId), prefix);
  const arg = (State[prefix + 'CmdArg'] || '').trim();
  if (!arg) return;
  const ok = sendCommand(devId, op, arg);
  if (ok) {
    State[prefix + 'CmdArg'] = '';
    renderAll();
  }
}

function appearanceMenu(e, devId) {
  openMenuFromEvent(e, `
    <div class="menu-head">外观 (appearance)</div>
    <button class="menu-item" onclick="closePopover();uiAction('${devId}','appearanceLight')">${iconSvg('sun')}浅色外观</button>
    <button class="menu-item" onclick="closePopover();uiAction('${devId}','appearanceDark')">${iconSvg('moon')}深色外观</button>
  `, 168);
}

function deviceToolsMenu(e, devId) {
  const d = devById(devId);
  const dis = canControl(d) ? '' : 'disabled';
  const simToolsAllowed = isSimulatedDev(d);
  openMenuFromEvent(e, `
    <div class="menu-head">设备工具</div>
    ${simToolsAllowed ? `
      <button class="menu-item" ${dis} onclick="closePopover();uiAction('${devId}','appearanceLight')">${iconSvg('sun')}浅色外观</button>
      <button class="menu-item" ${dis} onclick="closePopover();uiAction('${devId}','appearanceDark')">${iconSvg('moon')}深色外观</button>
      <div class="menu-sep"></div>
      <button class="menu-item" ${dis} onclick="closePopover();openSimTools('${devId}')">${iconSvg('sliders')}模拟器工具…<span class="shortcut">字号/定位/推送</span></button>
    ` : ''}
    ${d.kind === 'emulator' ? `<button class="menu-item" ${dis} onclick="closePopover();openPortsModal('${devId}')">${iconSvg('terminal')}端口反向映射<span class="shortcut">${d.portForwards.length} 个</span></button>` : ''}
    ${simToolsAllowed && d.kind !== 'emulator' ? '' : ''}
    ${!simToolsAllowed ? `
      <button class="menu-item" ${dis} onclick="closePopover();uiAction('${devId}','appearanceLight')">${iconSvg('sun')}浅色外观</button>
      <button class="menu-item" ${dis} onclick="closePopover();uiAction('${devId}','appearanceDark')">${iconSvg('moon')}深色外观</button>
    ` : ''}
    <div class="menu-sep"></div>
    <button class="menu-item" onclick="closePopover();chooseFileForDevice('${devId}')" ${canControl(d) ? '' : 'disabled'}>${iconSvg('upload')}选择文件安装 / 导入…</button>
    <button class="menu-item" onclick="closePopover();saveScreenshot('${devId}')">${iconSvg('camera')}保存截图</button>
    <button class="menu-item" onclick="closePopover();openAnnotate('${devId}')">${iconSvg('crop')}批注截图</button>
    ${d.owned ? `<div class="menu-sep"></div><button class="menu-item destructive" onclick="closePopover();shutdownDevice('${devId}')">${iconSvg('power')}关闭模拟器</button>` : ''}
  `, 244);
}

function viewerIconActionsHTML(d, opts = {}) {
  const can = canControl(d);
  return `<div class="row" style="gap:4px">
    <button class="icon-btn" title="保存截图 (mobile.save)" onclick="saveScreenshot('${d.id}')"><svg><use href="#i-camera"/></svg></button>
    <button class="icon-btn" title="批注截图 (capture.title)" onclick="openAnnotate('${d.id}')"><svg><use href="#i-crop"/></svg></button>
    ${isSimulatedDev(d) || isAndroidDev(d) ? `<button class="icon-btn" title="切换浅色 / 深色外观" ${can ? '' : 'disabled'} onclick="uiAction('${d.id}','${d.dark ? 'appearanceLight' : 'appearanceDark'}')"><svg><use href="#i-${d.dark ? 'moon' : 'sun'}"/></svg></button>` : ''}
    ${isSimulatedDev(d) || d.kind === 'emulator' ? `<button class="icon-btn" title="设备工具与模拟器设置" data-menu-trigger onclick="deviceToolsMenu(event,'${d.id}')"><svg><use href="#i-sliders"/></svg></button>` : ''}
    <button class="icon-btn ${d.detached ? 'selected' : ''}" title="在浮窗中打开 (surface.window.detach)" onclick="detachDevice('${d.id}')"><svg><use href="#i-detach"/></svg></button>
  </div>`;
}

function grantControlButtonHTML(d, full = false) {
  // Mirrors MobileViewer.swift lines 60-65: shown when (owned && simulated) || physical
  const eligible = (d.owned && isSimulatedDev(d)) || !isSimulatedDev(d);
  if (!eligible) return '';
  if (d.agentThreadID || d.previewFailed) return `<button class="btn ${full ? 'block ' : ''}primary" onclick="takeoverDevice('${d.id}')">接管设备</button>`;
  if (!canControl(d)) return '';
  const label = isSimulatedDev(d) ? '将模拟器交给当前线程' : '临时授予智能体控制权限';
  return `<button class="btn ${full ? 'block ' : ''}outline" onclick="requestGrant('${d.id}')" title="${isSimulatedDev(d) ? '15 分钟内允许当前线程智能体查看和操作' : '真机授权（不含安装与系统修改）'}"><svg><use href="#i-shield"/></svg>${full ? label : '授权智能体'}</button>`;
}

function statusPillsHTML(d, opts = {}) {
  const ownerPill = d.agentThreadID
    ? `<span class="pill purple"><svg><use href="#i-bot"/></svg>${opts.short ? 'AI' : '智能体控制中'}</span>`
    : (canControl(d) ? `<span class="pill green"><svg><use href="#i-hand"/></svg>${opts.short ? '你控制' : '由你控制'}</span>` : `<span class="pill"><svg><use href="#i-eye"/></svg>仅观看</span>`);
  return `<div class="row" style="flex-wrap:${opts.nowrap ? 'nowrap' : 'wrap'};gap:5px;${opts.nowrap ? 'flex-shrink:0' : ''}">
    <span class="pill ${d.state === 'ready' ? 'green' : ''}"><span class="sdot ${d.state}"></span>${stateLabel(d)}</span>
    ${ownerPill}
    ${!opts.omitNoTouch && !isAndroidDev(d) && d.state === 'ready' ? `<span class="pill" title="公共 SDK 预览不支持向 iOS 发送触摸"><svg><use href="#i-info"/></svg>不支持触摸</span>` : ''}
    ${d.owned ? `<span class="pill blue">Veil 托管</span>` : ''}
    ${d.memoryBytes && opts.ram !== false ? `<span class="pill num">${fmtMem(d.memoryBytes)}</span>` : ''}
    ${d.grantedUntil > Date.now() ? `<span class="pill purple">已授权 ${Math.max(1, Math.ceil((d.grantedUntil - Date.now()) / 60000))} 分钟</span>` : ''}
  </div>`;
}

// Standard inventory row (used inside drawers / library views)
function inventoryRowHTML(d, opts = {}) {
  const compact = opts.compact;
  const sel = State.selectedId === d.id;
  const isRun = d.state === 'ready';
  const primary = d.state === 'stopped'
    ? `<button class="btn sm ${compact ? 'outline' : ''}" onclick="event.stopPropagation();bootDevice('${d.id}')">${compact ? '<svg style="width:11px;height:11px"><use href="#i-play"/></svg>' : '<svg><use href="#i-play"/></svg>'}启动</button>`
    : isRun
      ? (sel && compact
          ? `<span class="pill blue" style="height:22px">当前</span>`
          : `<button class="btn sm ${sel ? 'primary' : ''}" onclick="event.stopPropagation();openDevice('${d.id}')">${compact ? (d.detached ? '浮窗' : '打开') : (d.detached ? '显示浮窗' : '查看画面')}</button>`)
      : d.state === 'starting'
        ? `<span class="pill amber num">启动中 ${Math.round(d.bootProgress)}%</span>`
        : `<button class="btn sm ghost" onclick="event.stopPropagation();refreshDevices(true)">刷新</button>`;
  const subParts = [];
  if (d.version) subParts.push(`<span>${esc(d.version)}</span>`);
  subParts.push(`<span>${stateLabel(d)}</span>`);
  if (d.owned) subParts.push(`<span class="accent">Veil 启动</span>`);
  if (d.memoryBytes && isRun) subParts.push(`<span class="num">${fmtMem(d.memoryBytes)}</span>`);
  if (compact && isRun && d.agentThreadID) subParts.push('<span style="color:var(--purple)">AI 控制中</span>');

  const issueHtml = (d.issues && d.issues.length)
    ? `<div style="margin-top:5px;display:flex;flex-direction:column;gap:3px">${d.issues.map(k => `<div class="small muted row" style="align-items:flex-start;gap:5px;white-space:normal;line-height:1.4"><svg style="width:12px;height:12px;margin-top:2px;flex-shrink:0;color:var(--warn)"><use href="#i-info"/></svg><span>${esc(HINTS[k] || k)}</span></div>`).join('')}</div>`
    : '';

  return `<div class="inv-row ${sel && isRun ? 'sel' : ''}" style="padding:${compact ? '8px 10px' : '10px 11px'};border-radius:10px;background:${sel && isRun ? 'var(--accent-soft)' : 'transparent'};border:1px solid ${sel && isRun ? 'rgba(79,143,247,.25)' : 'transparent'}" onmouseenter="this.style.background='${sel && isRun ? 'var(--accent-soft)' : 'var(--row-hover)'}'" onmouseleave="this.style.background='${sel && isRun ? 'var(--accent-soft)' : 'transparent'}'">
    <div class="row" style="align-items:flex-start;gap:9px;cursor:pointer" onclick="${isRun ? `openDevice('${d.id}')` : (d.state === 'stopped' ? `bootDevice('${d.id}')` : '')}">
      <div style="width:30px;height:34px;border-radius:8px;background:var(--surface);display:grid;place-items:center;flex-shrink:0;color:${isRun ? 'var(--ok)' : 'var(--text-3)'};margin-top:1px">${kindIconHTML(d, 18)}</div>
      <div class="grow">
        <div class="row" style="gap:6px">
          <span class="ellipsis" style="font-weight:500;font-size:12.5px;color:var(--text)">${esc(d.name)}</span>
          ${!isSimulatedDev(d) ? `<span class="pill" style="height:17px;font-size:10px;padding:0 5px">真机</span>` : ''}
        </div>
        <div class="muted" style="font-size:11px;margin-top:2px;display:flex;flex-wrap:wrap;column-gap:7px">${subParts.join('')}</div>
      </div>
      <div class="row" style="gap:4px;flex-shrink:0" onclick="event.stopPropagation()">
        ${primary}
        ${d.owned && isRun ? `<button class="icon-btn sm" title="关闭设备 (mobile.stop)" onclick="shutdownDevice('${d.id}')"><svg style="color:var(--danger)"><use href="#i-power"/></svg></button>` : ''}
      </div>
    </div>
    ${issueHtml}
  </div>`;
}

function canControlBusy() { return false; }

// Grouped inventory list used in A sidebar, C library, etc.
function groupedInventoryHTML(opts = {}) {
  const q = (State.search || '').toLowerCase().trim();
  const f = State.filter || 'all';
  let list = State.devices.filter(d => {
    if (q && !d.name.toLowerCase().includes(q) && !(d.version || '').toLowerCase().includes(q)) return false;
    if (f === 'running' && d.state !== 'ready') return false;
    if (f === 'ios' && isAndroidDev(d)) return false;
    if (f === 'android' && !isAndroidDev(d)) return false;
    return true;
  });
  // Lead with running devices when showing everything so live screens are never buried
  let out = '';
  if (f === 'all' || f === 'running') {
    const running = list.filter(d => d.state === 'ready' || d.state === 'starting');
    if (running.length) out += `<div class="group-head">正在运行 · ${running.length}</div>` + running.map(d => inventoryRowHTML(d, opts)).join('');
  }
  KIND_ORDER.forEach(kind => {
    if (f === 'running') return;
    const rows = list.filter(d => d.kind === kind && d.state !== 'ready' && d.state !== 'starting');
    if (!rows.length) return;
    out += `<div class="group-head">${KIND_TITLES[kind]} · ${rows.length}</div>` + rows.map(d => inventoryRowHTML(d, opts)).join('');
  });
  if (!out) out = `<div class="empty-box" style="height:auto;padding:28px 10px"><svg><use href="#i-search"/></svg><div class="empty-title">没有匹配的设备</div><div class="small">试试调整筛选条件或清除搜索</div></div>`;
  return out;
}

// Global inventory issues + environment summary
function globalIssuesHTML() {
  if (!State.envIssues.length) return '';
  return `<div class="banner" style="background:var(--surface);display:flex;flex-direction:column;gap:8px">
    ${State.envIssues.map(iss => `<div class="row" style="align-items:flex-start;gap:8px;color:var(--text-2)">
      <svg class="ic" style="margin-top:2px;color:var(--warn);flex-shrink:0"><use href="#i-info"/></svg>
      <span style="font-size:11.5px;line-height:1.45">${esc(HINTS[iss] || iss)}</span>
    </div>`).join('')}
  </div>`;
}

function runningSummaryHTML() {
  const running = State.devices.filter(d => d.state === 'ready');
  const owned = running.filter(d => d.owned);
  const mem = running.reduce((s, d) => s + (d.memoryBytes || 0), 0);
  return { count: running.length, owned: owned.length, mem };
}

function openSimToolsAt(devId, op) {
  openSimTools(devId);
  if (simToolOpsFor(devById(devId)).some(o => o.v === op)) SimTool.op = op;
  renderModal();
}

// Rich tabbed control panel used by Variant A right drawer & Variant B inspector tabs
function controlPanelTabsHTML(d, ns, tabProp) {
  const tab = State[tabProp] || 'control';
  const dis = canControl(d) ? '' : 'disabled';
  let content = '';

  if (tab === 'control') {
    content = `
      <div class="panel-sec">
        <div class="panel-sec-title">控制权与共享</div>
        ${statusPillsHTML(d)}
        ${d.agentThreadID ? `<div class="small muted" style="margin-top:7px;line-height:1.5">${esc(d.agentName || '智能体')} 正在此设备上执行操作。接管后智能体输入会立即暂停。</div>` : ''}
        <div style="margin-top:9px">${grantControlButtonHTML(d, true)}</div>
        ${isSimulatedDev(d) && d.owned ? `<div class="muted small" style="margin-top:7px;line-height:1.45">授权后 15 分钟内智能体可操作；输入密码等私人信息前请先接管。</div>` : ''}
      </div>
      <div class="hr"></div>
      <div class="panel-sec">
        <div class="panel-sec-title">外观与屏幕</div>
        <div class="row" style="gap:6px">
          <button class="btn grow ${d.dark ? 'primary' : ''}" ${dis} onclick="uiAction('${d.id}','appearanceDark')">${iconSvg('moon')}深色</button>
          <button class="btn grow ${!d.dark ? 'primary' : ''}" ${dis} onclick="uiAction('${d.id}','appearanceLight')">${iconSvg('sun')}浅色</button>
        </div>
        ${!isAndroidDev(d) ? `<div class="banner small" style="margin-top:10px;background:var(--surface);color:var(--text-2);line-height:1.5"><svg class="ic" style="display:inline;vertical-align:-2px;margin-right:4px"><use href="#i-info"/></svg>此预览不支持 iOS 触摸输入（mobile.noTouch）。请使用「应用与指令」标签启动 App 或打开链接。</div>` : `<div class="muted small" style="margin-top:8px">直接在设备画面上点击或滑动即可发送触摸。</div>`}
      </div>
      <div class="hr"></div>
      ${isAndroidDev(d) ? `<div class="panel-sec">
        <div class="panel-sec-title">硬件按键</div>
        <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:6px">
          <button class="btn sm" ${dis} onclick="uiAction('${d.id}','back')">返回</button>
          <button class="btn sm" ${dis} onclick="uiAction('${d.id}','home')">主屏幕</button>
          <button class="btn sm" ${dis} onclick="uiAction('${d.id}','recents')">最近任务</button>
          <button class="btn sm" ${dis} onclick="uiAction('${d.id}','hardwareKey','power')">电源键</button>
          <button class="btn sm" ${dis} onclick="uiAction('${d.id}','hardwareKey','volumeUp')">音量 +</button>
          <button class="btn sm" ${dis} onclick="uiAction('${d.id}','hardwareKey','volumeDown')">音量 -</button>
        </div>
        <button class="btn sm ghost block" style="margin-top:4px" ${dis} onclick="uiAction('${d.id}','hardwareKey','enter')">回车键 (Enter)</button>
      </div>
      <div class="hr"></div>` : ''}
      <div class="panel-sec">
        <div class="panel-sec-title">应用安装与媒体导入</div>
        <div class="dropzone" data-drop-device="${d.id}" onclick="${canControl(d) ? `chooseFileForDevice('${d.id}')` : `toast('请先获得控制权再安装或导入文件','lock')`}" style="${canControl(d) ? '' : 'opacity:.5'}">
          <svg style="width:20px;height:20px;color:var(--text-3)"><use href="#i-upload"/></svg>
          <div style="font-size:12px;font-weight:500;margin-top:4px">选择文件或将文件拖到画面</div>
          <div class="muted small" style="margin-top:2px">.app / .ipa / .apk 安装 · 图片与视频导入</div>
        </div>
      </div>`;
  } else if (tab === 'actions') {
    const bundles = isAndroidDev(d) ? [
      ['Veil Demo', 'com.veil.demo', 'layers'], ['系统设置', 'com.android.settings', 'settings'],
      ['Chrome 浏览器', 'com.android.chrome', 'globe'], ['地图', 'com.google.android.apps.maps', 'pin-map'],
    ] : [
      ['Veil Demo', 'com.veil.demo', 'layers'], ['系统设置', 'com.apple.Preferences', 'settings'],
      ['Safari 浏览器', 'com.apple.mobilesafari', 'globe'], ['地图', 'com.apple.Maps', 'pin-map'],
    ];
    content = `
      <div class="panel-sec">
        ${commandComposerHTML(d, ns, { showLabel: true })}
      </div>
      <div class="hr"></div>
      <div class="panel-sec">
        <div class="panel-sec-title">快捷启动应用</div>
        <div style="display:flex;flex-direction:column;gap:5px">
          ${bundles.map(([name, b, ic]) => `<div class="row" style="padding:6px 8px;border-radius:8px;background:var(--sidebar)">
            <svg class="ic" style="color:var(--accent-bright)"><use href="#i-${ic}"/></svg>
            <div class="grow"><div style="font-size:12px;font-weight:500">${name}</div><div class="mono muted" style="font-size:10.5px">${b}</div></div>
            <button class="btn sm" ${dis} onclick="uiAction('${d.id}','launch','${b}')">启动</button>
          </div>`).join('')}
        </div>
      </div>`;
  } else if (tab === 'tools') {
    if (isSimulatedDev(d)) {
      content = `
        <div class="panel-sec">
          <div class="row" style="justify-content:space-between;margin-bottom:8px"><span class="panel-sec-title" style="margin:0">文字大小</span><button class="btn sm ghost" onclick="openSimToolsAt('${d.id}','fontSize')">全部工具…</button></div>
          <div class="seg compact" style="width:100%;display:flex">${[['small', '小'], ['normal', '默认'], ['large', '大'], ['accessibility', '大字']].map(([v, l]) => `<button class="grow ${d.fontSize === v ? 'active' : ''}" ${dis} onclick="uiAction('${d.id}','fontSize','${v}')">${l}</button>`).join('')}</div>
        </div>
        ${d.kind === 'simulator' ? `
          <div class="hr"></div>
          <div class="panel-sec">
            <div class="panel-sec-title">模拟定位</div>
            <div class="row" style="gap:5px">
              <input class="inp mono grow" data-focus-key="loc-${ns}-${d.id}" placeholder="纬度,经度 (25.04,121.56)" value="${d.location ? esc(d.location) : ''}">
              <button class="btn sm primary" ${dis} onclick="const v=document.querySelector('[data-focus-key=\\'loc-${ns}-${d.id}\\']').value.trim();if(/^-?\\d+(\\.\\d+)?,\\s*-?\\d+(\\.\\d+)?$/.test(v)){uiAction('${d.id}','setLocation',v.replace(/\\s+/g,''))}else{toast('格式示例：31.2304,121.4737','alert')}">设置</button>
            </div>
            ${d.location ? `<div class="row" style="justify-content:space-between;margin-top:6px"><span class="small ok">已模拟：${esc(d.location)}</span><button class="btn sm ghost" ${dis} onclick="uiAction('${d.id}','clearLocation')">清除</button></div>` : ''}
          </div>
          <div class="hr"></div>
          <div class="panel-sec">
            <div class="row" style="justify-content:space-between;margin-bottom:8px"><span class="panel-sec-title" style="margin:0">推送与应用权限</span><button class="btn sm ghost" ${dis} onclick="openSimToolsAt('${d.id}','testPush')">自定义推送…</button></div>
            <button class="btn sm block outline" ${dis} onclick="sendQuickPush('${d.id}')"><svg><use href="#i-bell"/></svg>发送测试推送到 Veil Demo</button>
            ${d.owned ? `<div class="muted small" style="margin:10px 0 5px">权限服务（修改可能导致应用退出）</div>
            <div style="display:flex;flex-direction:column;gap:5px">
              ${Object.entries(PERM_LABEL).slice(0, 4).map(([k, label]) => `<div class="row" style="justify-content:space-between"><span style="font-size:12px">${label}</span>
                <select class="inp" style="width:104px;height:25px;font-size:11.5px;padding:0 5px" ${dis} onchange="uiAction('${d.id}','appPermission',this.value,{permissionService:'${k}'})">
                  ${['reset', 'grant', 'revoke'].map(v => `<option value="${v}" ${d.perms[k] === v ? 'selected' : ''}>${PERM_DECISION_LABEL[v]}</option>`).join('')}
                </select></div>`).join('')}
            </div>` : '<div class="muted small" style="margin-top:6px">推送与权限工具仅对 Veil 托管的模拟器开放。</div>'}
          </div>` : `
          <div class="hr"></div>
          <div class="panel-sec">
            <div class="panel-sec-title">屏幕旋转</div>
            <div class="seg compact" style="display:flex;width:100%">${[['free', '自动'], ['0', '0°'], ['1', '90°'], ['2', '180°'], ['3', '270°']].map(([v, l]) => `<button class="grow ${(v === 'free' ? d.rotationAuto : (!d.rotationAuto && d.rotation === Number(v))) ? 'active' : ''}" ${dis} onclick="uiAction('${d.id}','rotation','${v}')">${l}</button>`).join('')}</div>
          </div>
          <div class="hr"></div>
          <div class="panel-sec">
            <div class="panel-sec-title">网络模拟</div>
            <div class="row" style="justify-content:space-between;padding:4px 0"><span style="font-size:12px">无线局域网 (Wi-Fi)</span><button class="switch ${d.wifiOn ? 'on' : ''}" ${dis} onclick="uiAction('${d.id}','network','${d.wifiOn ? 'wifiOff' : 'wifiOn'}')"></button></div>
            <div class="row" style="justify-content:space-between;padding:4px 0"><span style="font-size:12px">蜂窝数据</span><button class="switch ${d.dataOn ? 'on' : ''}" ${dis} onclick="uiAction('${d.id}','network','${d.dataOn ? 'dataOff' : 'dataOn'}')"></button></div>
          </div>
          <div class="hr"></div>
          <div class="panel-sec">
            <div class="row" style="justify-content:space-between;margin-bottom:7px"><span class="panel-sec-title" style="margin:0">端口反向映射</span><button class="btn sm ghost" onclick="openPortsModal('${d.id}')">管理…</button></div>
            <div class="row" style="flex-wrap:wrap">${d.portForwards.map(p => `<span class="port-chip">${p}<button onclick="uiAction('${d.id}','reverseRemove','',{port:${p}})"><svg><use href="#i-x"/></svg></button></span>`).join('') || '<span class="muted small">暂无映射端口</span>'}</div>
          </div>`}`;
    } else {
      content = `<div class="panel-sec">
        <div class="panel-sec-title">真机工具说明</div>
        <p class="small text-2" style="line-height:1.6">真机支持实时画面、截图批注、文件安装与硬件按键；模拟定位、测试推送负载、旋转与权限模拟仅适用于模拟器 / 模拟设备。</p>
        <div class="row" style="margin-top:10px;gap:6px">
          <button class="btn sm grow" onclick="saveScreenshot('${d.id}')">保存截图</button>
          <button class="btn sm grow" onclick="openAnnotate('${d.id}')">批注截图</button>
        </div>
      </div>`;
    }
  }

  return `
    <div class="panel-tabs seg" style="margin:10px 12px 4px;flex-shrink:0;display:flex">
      <button class="grow ${tab === 'control' ? 'active' : ''}" onclick="State['${tabProp}']='control';renderAll()">控制</button>
      <button class="grow ${tab === 'actions' ? 'active' : ''}" onclick="State['${tabProp}']='actions';renderAll()">应用与指令</button>
      <button class="grow ${tab === 'tools' ? 'active' : ''}" onclick="State['${tabProp}']='tools';renderAll()">工具</button>
    </div>
    <div class="panel-scroll">${content}</div>`;
}

function sendQuickPush(devId) {
  const d = devById(devId);
  const nextBadge = (d.badges['com.veil.demo'] || 0) + 1;
  const payload = JSON.stringify({ aps: { badge: nextBadge, alert: { title: '模拟推送', body: '来自设备工具栏的通知' } } });
  uiAction(devId, 'testPush', payload, { bundleID: 'com.veil.demo' });
}
