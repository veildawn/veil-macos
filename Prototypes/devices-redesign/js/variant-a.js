// Variant A — 主从分栏舞台 (Master–Detail Split Stage)
// Structure: persistent master column + stage + optional right control inspector.
// Narrow widths collapse the master into a left drawer and inspector into a right slide-over.

const VariantA = {
  render() {
    const wide = State.inspectorW === 'full';
    let d = currentDevice();
    if (!d) { d = State.devices.find(x => x.state === 'ready') || State.devices[0]; State.selectedId = d.id; }

    return `<div class="va-root">
      ${wide ? `<aside class="va-master">${this.masterInner()}</aside>` : ''}
      <div class="va-center">
        ${this.stageTopBar(d, wide)}
        <div class="va-canvas">
          ${(d.agentThreadID || d.previewFailed || d.grantedUntil > Date.now()) ? `<div class="va-banners">${controlBannerHTML(d, true)}</div>` : ''}
          ${d.detached ? this.detachedPlaceholder(d) : `
            <div class="va-phone-wrap" data-drop-device="${d.id}">
              ${phoneSlotHTML(d, { style: 'width:100%;height:100%', bezelButtons: true, pad: 4 })}
            </div>`}
          ${this.bottomHUD(d, wide)}
        </div>
      </div>
      ${wide && State.aRightOpen ? `<aside class="va-inspector-col">${controlPanelTabsHTML(d, 'a', 'aTab')}</aside>` : ''}
      ${!wide && State.aDrawerOpen === 'list' ? `<div class="va-drawer-backdrop" onclick="State.aDrawerOpen=false;renderAll()"></div><aside class="va-drawer left">${this.masterInner(true)}</aside>` : ''}
      ${!wide && State.aDrawerOpen === 'inspector' ? `<div class="va-drawer-backdrop" onclick="State.aDrawerOpen=false;renderAll()"></div><aside class="va-drawer right">${controlPanelTabsHTML(d, 'a', 'aTab')}</aside>` : ''}
    </div>`;
  },

  masterInner(inDrawer = false) {
    const sum = runningSummaryHTML();
    return `
      <div class="va-master-head">
        <div class="row" style="justify-content:space-between">
          <div class="row" style="gap:7px">
            ${inDrawer ? `<button class="icon-btn sm" onclick="State.aDrawerOpen=false;renderAll()" title="关闭设备列表"><svg><use href="#i-x"/></svg></button>` : ''}
            <strong style="font-size:13.5px;font-weight:600">全部设备</strong>
            <span class="muted small num">${State.devices.length} 台</span>
          </div>
          <div class="row" style="gap:2px">
            <button class="icon-btn sm ${State.envIssues.length ? 'badge-dot' : ''}" title="环境诊断与提示" onclick="State.modal={type:'env'};renderModal()"><svg><use href="#i-info"/></svg></button>
            <button class="icon-btn sm" title="刷新设备列表 (mobile.refresh)" onclick="refreshDevices()"><svg><use href="#i-refresh"/></svg></button>
          </div>
        </div>
        <div class="search-box">
          <svg><use href="#i-search"/></svg>
          <input class="inp sm" style="height:27px;font-size:12px" data-focus-key="a-search" placeholder="搜索设备名称或系统版本…" value="${esc(State.search)}" oninput="State.search=this.value;renderAll()">
        </div>
        <div class="seg compact" style="display:flex;width:100%">
          ${[['all', '全部'], ['running', '运行中'], ['ios', 'iOS'], ['android', 'Android']].map(([v, l]) => `<button class="grow ${State.filter === v ? 'active' : ''}" onclick="State.filter='${v}';renderAll()">${l}</button>`).join('')}
        </div>
      </div>
      <div class="va-list">${groupedInventoryHTML({ compact: true })}</div>
      <div class="va-master-foot">
        <div class="row" style="justify-content:space-between">
          <span>运行中 ${sum.count} 台 · 托管 ${sum.owned} 台</span>
          <span class="mono num">${(sum.mem / 1e9).toFixed(1)} GB</span>
        </div>
        <div class="muted" style="font-size:10.5px;margin-top:3px">Veil 托管设备空闲 15 分钟自动关闭</div>
        ${State.envIssues.length ? `<button class="btn sm outline block" style="margin-top:7px" onclick="State.modal={type:'env'};renderModal()">${State.envIssues.length} 项环境提示待处理</button>` : ''}
      </div>`;
  },

  stageTopBar(d, wide) {
    const pickerBtn = wide
      ? `<div class="row" style="gap:7px;min-width:0"><span class="sdot ${d.state}"></span><span class="t-name ellipsis">${esc(d.name)}</span><span class="muted small">${esc(d.version)}</span></div>`
      : `<button class="btn ghost" style="padding:0 6px;min-width:0;max-width:62%" data-menu-trigger onclick="openDeviceQuickSwitch(event,'${d.id}')" title="快速切换设备">
          ${kindIconHTML(d, 15)}<span class="ellipsis" style="font-weight:600;font-size:12.5px">${esc(d.name)}</span><svg style="width:12px;height:12px;flex-shrink:0"><use href="#i-chevron-down"/></svg>
        </button>`;
    return `<div class="va-stage-top">
      ${pickerBtn}
      ${wide ? statusPillsHTML(d, { ram: false, omitNoTouch: true, nowrap: true }) : `<span class="pill ${canControl(d) ? 'green' : d.agentThreadID ? 'purple' : ''}" style="flex-shrink:0">${canControl(d) ? '由你控制' : d.agentThreadID ? '智能体控制' : isAndroidDev(d) ? '仅观看' : '只读画面'}</span>`}
      <div class="grow"></div>
      ${!wide ? `<button class="icon-btn" title="刷新" onclick="refreshDevices()"><svg><use href="#i-refresh"/></svg></button>` : ''}
      ${viewerIconActionsHTML(d)}
      <button class="icon-btn ${(wide && State.aRightOpen) || (!wide && State.aDrawerOpen === 'inspector') ? 'selected' : ''}" title="控制面板（控制权 / 指令 / 模拟器工具）" onclick="toggleAInspector(${wide})">
        <svg><use href="#i-panel-right"/></svg>
      </button>
    </div>`;
  },

  detachedPlaceholder(d) {
    return `<div class="detached-card">
      <svg><use href="#i-pip"/></svg>
      <div style="font-weight:600;font-size:13.5px">画面已在浮窗中打开</div>
      <div class="muted small">独立浮窗关闭或放回检查器后，预览会重新在此处显示。</div>
      <div class="row" style="gap:8px;margin-top:4px">
        <button class="btn primary" onclick="bringFloatToFront(devById('${d.id}'));toast('浮窗已置于最前','pip')">显示浮窗</button>
        <button class="btn" onclick="dockDevice('${d.id}')">放回检查器</button>
      </div>
    </div>`;
  },

  bottomHUD(d, wide) {
    const can = canControl(d);
    const openTab = (t) => {
      State.aTab = t;
      if (State.inspectorW === 'full') State.aRightOpen = true;
      else State.aDrawerOpen = State.aDrawerOpen === 'inspector' && State.aTab === t ? 'inspector' : 'inspector';
      renderAll();
    };
    Object.assign(window,{_aOpenTab:openTab});
    const ctrl = can ? '' : 'disabled';

    const leftBtns = isAndroidDev(d)
      ? `<button class="hud-btn" ${ctrl} onclick="uiAction('${d.id}','back')" title="返回"><svg><use href="#i-back"/></svg>${wide ? '<span>返回</span>' : ''}</button>
         <button class="hud-btn" ${ctrl} onclick="uiAction('${d.id}','home')" title="主屏幕"><svg><use href="#i-circle"/></svg>${wide ? '<span>主屏幕</span>' : ''}</button>
         <button class="hud-btn" ${ctrl} onclick="uiAction('${d.id}','recents')" title="最近任务"><svg><use href="#i-rows"/></svg>${wide ? '<span>最近任务</span>' : ''}</button>
         <div class="hud-sep"></div>`
      : `<button class="hud-btn" ${ctrl} onclick="uiAction('${d.id}','launch','com.veil.demo')" title="启动 Veil Demo（iOS 不支持触摸的替代操作）"><svg><use href="#i-play"/></svg><span>启动 Demo</span></button>
         <div class="hud-sep"></div>`;

    const openInspectorTabJS = (t) => `State.aTab='${t}';${wide ? 'State.aRightOpen=true' : 'State.aDrawerOpen="inspector"'};renderAll()`;

    return `<div class="va-bottom-hud">
      <div class="hud-pill">
        ${leftBtns}
        <button class="hud-btn" ${ctrl} onclick="uiAction('${d.id}','${d.dark ? 'appearanceLight' : 'appearanceDark'}')" title="浅色 / 深色外观"><svg><use href="#i-${d.dark ? 'moon' : 'sun'}"/></svg></button>
        <button class="hud-btn" onclick="saveScreenshot('${d.id}')" title="保存截图"><svg><use href="#i-camera"/></svg></button>
        <button class="hud-btn" onclick="openAnnotate('${d.id}')" title="批注截图"><svg><use href="#i-crop"/></svg></button>
        ${isSimulatedDev(d) ? `<button class="hud-btn" onclick="openSimTools('${d.id}')" title="模拟器工具…"><svg><use href="#i-sliders"/></svg></button>` : ''}
        <div class="hud-sep"></div>
        <button class="hud-btn" onclick="${openInspectorTabJS('actions')}" title="打开链接、启动应用、写入剪贴板等指令"><svg><use href="#i-terminal"/></svg><span>指令</span></button>
        ${d.owned ? `<button class="hud-btn" onclick="shutdownDevice('${d.id}')" title="关闭此模拟器 (mobile.stop)" style="color:var(--danger)"><svg><use href="#i-power"/></svg></button>` : ''}
      </div>
      <div class="muted" style="font-size:10.5px;letter-spacing:.1px">低帧率预览 · ${d.frameW} × ${d.frameH}${!isAndroidDev(d) ? ' · 不支持触摸' : ''}</div>
    </div>`;
  },
};

function toggleAInspector(wide) {
  if (wide) State.aRightOpen = !State.aRightOpen;
  else State.aDrawerOpen = State.aDrawerOpen === 'inspector' ? false : 'inspector';
  renderAll();
}

function openDeviceQuickSwitch(e, currentId) {
  const running = State.devices.filter(d => d.state === 'ready');
  const stoppedCount = State.devices.filter(d => d.state !== 'ready').length;
  openMenuFromEvent(e, `
    <div class="menu-head">切换设备</div>
    ${running.map(d => `<button class="menu-item" onclick="closePopover();openDevice('${d.id}')">
      <svg><use href="#i-${deviceIconName(d)}"/></svg>
      <span class="ellipsis grow">${esc(d.name)}</span>
      ${d.id === currentId ? '<span class="accent">✓</span>' : ''}
    </button>`).join('')}
    <div class="menu-sep"></div>
    <button class="menu-item" onclick="closePopover();State.aDrawerOpen='list';renderAll()">${iconSvg('grid')}全部设备与已关机模拟器（${State.devices.length}）…</button>
  `, 268);
}
