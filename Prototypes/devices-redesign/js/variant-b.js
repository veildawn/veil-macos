// Variant B — 实时画面墙 (Live Wall + Focus & Side-by-Side Compare)

const VariantB = {
  render() {
    return `<div class="vb-root">${State.viewB === 'wall' ? this.renderWall() : this.renderFocus()}</div>`;
  },

  renderWall() {
    const running = State.devices.filter(d => d.state === 'ready' || d.state === 'starting');
    const sum = runningSummaryHTML();
    const wf = State.wallFilter || 'all';
    const q = (State.search || '').trim().toLowerCase();
    const matches = (d) => !q || d.name.toLowerCase().includes(q) || (d.version || '').toLowerCase().includes(q);

    let runningCards = running.filter(matches);
    const stoppedAll = State.devices.filter(d => d.state === 'stopped').filter(matches);
    const stopped = (wf === 'all' && !State.showAllStopped && !q) ? stoppedAll.slice(0, 8) : stoppedAll;
    const phys = State.devices.filter(d => !isSimulatedDev(d)).filter(matches);

    return `
      <div class="vb-head">
        <div class="vb-title-row">
          <span class="vb-title">设备画面</span>
          <span class="pill green"><span class="sdot ready"></span>${sum.count} 台实时画面</span>
          <div class="grow"></div>
          <button class="icon-btn ${State.envIssues.length ? 'badge-dot' : ''}" title="环境诊断与全局提示" onclick="State.modal={type:'env'};renderModal()"><svg><use href="#i-shield"/></svg></button>
          <button class="btn sm" onclick="refreshDevices()"><svg><use href="#i-refresh"/></svg>刷新</button>
        </div>
        <div class="row" style="gap:8px">
          <div class="search-box grow">
            <svg><use href="#i-search"/></svg>
            <input class="inp" style="height:28px;font-size:12px" data-focus-key="b-search" placeholder="搜索设备…" value="${esc(State.search)}" oninput="State.search=this.value;renderAll()">
          </div>
          <div class="seg compact">
            ${[['all', '全部'], ['running', '运行中'], ['stopped', '可启动']].map(([v, l]) => `<button class="${wf === v ? 'active' : ''}" onclick="State.wallFilter='${v}';renderAll()">${l}</button>`).join('')}
          </div>
        </div>
        <div class="row" style="justify-content:space-between;font-size:11px;color:var(--text-3)">
          <span>运行 ${sum.count} 台（Veil 托管 ${sum.owned} 台）· 占用内存 ${(sum.mem / 1e9).toFixed(1)} GB</span>
          <span title="由 Veil 启动的模拟器/虚拟机在空闲 15 分钟后自动关闭。">空闲 15 分钟自动关闭</span>
        </div>
        ${State.envIssues.length ? `<div class="banner amber row" style="justify-content:space-between;padding:8px 10px"><span style="font-size:11.5px">${esc(HINTS[State.envIssues[0]])}</span><button class="btn sm" onclick="State.modal={type:'env'};renderModal()">详情</button></div>` : ''}
      </div>
      <div class="vb-scroll">
        ${(wf === 'all' || wf === 'running') && runningCards.length ? `
          <div class="group-head" style="padding:2px 0 8px">正在运行 · 点击任意画面进入控制</div>
          <div class="live-grid">${runningCards.map(d => this.liveCard(d)).join('')}</div>
        ` : ''}

        ${(wf === 'all' || wf === 'stopped') && stoppedAll.length ? `
          <div class="row" style="justify-content:space-between;padding:16px 0 6px">
            <span class="group-head" style="padding:0">可启动的模拟器与虚拟设备 · ${stoppedAll.length}</span>
          </div>
          <div class="chip-grid">${stopped.map(d => this.bootChip(d)).join('')}</div>
          ${wf === 'all' && !State.showAllStopped && !q && stoppedAll.length > stopped.length ? `<button class="btn ghost sm block" style="margin-top:6px" onclick="State.showAllStopped=true;renderAll()">展开其余 ${stoppedAll.length - stopped.length} 台已关机设备…</button>` : ''}
        ` : ''}

        ${(wf === 'all' || wf === 'running' || q) && phys.length ? `
          <div class="row" style="justify-content:space-between;padding:16px 0 7px">
            <span class="group-head" style="padding:0">真机设备（iPhone / Android）</span>
            <span class="muted small">连接与隐私保护</span>
          </div>
          ${phys.map(d => this.physCard(d)).join('')}
        ` : ''}

        ${!runningCards.length && !stoppedAll.length && !phys.length ? `<div class="empty-box"><svg><use href="#i-search"/></svg><div class="empty-title">没有匹配的设备</div></div>` : ''}
      </div>`;
  },

  liveCard(d) {
    const ownerTag = d.agentThreadID
      ? `<span class="pill purple" style="height:18px;font-size:10px;padding:0 6px">AI 控制</span>`
      : canControl(d) ? `<span class="pill green" style="height:18px;font-size:10px;padding:0 6px">你控制</span>` : `<span class="pill" style="height:18px;font-size:10px;padding:0 6px">仅观看</span>`;
    return `<div class="live-card" onclick="openDevice('${d.id}')">
      <div class="live-card-screen" title="低帧率预览 · 约 450ms/帧">
        ${phoneSlotHTML(d, { style: 'width:100%;height:100%', pad: 3, touch: false })}
      </div>
      <div class="live-card-meta">
        <div class="row" style="gap:5px"><span class="live-card-name grow">${esc(d.name)}</span>${d.owned ? '<span class="pill blue" style="height:17px;font-size:10px;padding:0 5px">Veil</span>' : ''}</div>
        <div class="live-card-sub" style="justify-content:space-between"><span>${esc(d.version)}${d.memoryBytes ? ` · <span class="num">${fmtMem(d.memoryBytes)}</span>` : ''}</span>${ownerTag}</div>
        <div class="row" style="gap:4px;margin-top:2px" onclick="event.stopPropagation()">
          ${d.agentThreadID
            ? `<button class="btn sm primary grow" onclick="takeoverDevice('${d.id}');openDevice('${d.id}')">接管设备</button>`
            : `<button class="btn sm primary grow" onclick="openDevice('${d.id}')">查看画面</button>`}
          <button class="icon-btn sm" title="在浮窗中打开" onclick="detachDevice('${d.id}')"><svg><use href="#i-detach"/></svg></button>
          ${d.owned ? `<button class="icon-btn sm" title="关闭模拟器" onclick="shutdownDevice('${d.id}')"><svg style="color:var(--danger)"><use href="#i-power"/></svg></button>` : ''}
        </div>
      </div>
    </div>`;
  },

  bootChip(d) {
    return `<div class="boot-chip">
      <div class="boot-ico">${kindIconHTML(d, 16)}</div>
      <div class="grow" style="min-width:0">
        <div class="ellipsis" style="font-size:11.5px;font-weight:500" title="${esc(d.name)}">${esc(d.name)}</div>
        <div class="muted ellipsis" style="font-size:10px">${esc(d.version)} · 已关机</div>
      </div>
      <button class="btn sm outline" style="height:24px;padding:0 7px;flex-shrink:0" onclick="bootDevice('${d.id}')">启动</button>
    </div>`;
  },

  physCard(d) {
    const unavail = d.state === 'unavailable';
    return `<div class="phys-card">
      <div class="row" style="align-items:flex-start;gap:10px">
        <div class="boot-ico" style="width:34px;height:40px;color:${unavail ? 'var(--warn)' : 'var(--ok)'}">${kindIconHTML(d, 20)}</div>
        <div class="grow" style="min-width:0">
          <div class="row" style="gap:6px"><strong style="font-size:12.5px">${esc(d.name)}</strong><span class="pill ${unavail ? 'amber' : 'green'}" style="height:18px;font-size:10px">${unavail ? '不可用 · 离线' : '已连接'}</span></div>
          <div class="muted small" style="margin-top:2px">${esc(d.version)}${!unavail ? ' · 查看画面需确认隐私提示' : ''}</div>
          ${d.issues.map(iss => `<div class="small muted row" style="align-items:flex-start;gap:5px;margin-top:5px;line-height:1.4"><svg style="width:12px;height:12px;margin-top:2px;flex-shrink:0;color:var(--warn)"><use href="#i-info"/></svg><span>${esc(HINTS[iss])}</span></div>`).join('')}
        </div>
        ${unavail
          ? `<button class="btn sm" onclick="toggleLuoyuanPhone()"><svg><use href="#i-refresh"/></svg>重连检测</button>`
          : `<button class="btn sm primary" onclick="openDevice('${d.id}')">查看画面</button>`}
      </div>
    </div>`;
  },

  renderFocus() {
    const wide = State.inspectorW === 'full';
    let d = currentDevice();
    if (!d || d.state !== 'ready') {
      d = State.devices.find(x => x.state === 'ready') || State.devices[0];
      State.selectedId = d.id;
    }
    const running = State.devices.filter(x => x.state === 'ready');
    const pinD = State.pinnedId ? devById(State.pinnedId) : null;
    const comparing = wide && pinD && pinD.state === 'ready' && pinD.id !== d.id;

    const backBtn = `<button class="btn ghost sm" style="padding:0 7px" onclick="State.viewB='wall';State.pinnedId=null;renderAll()"><svg><use href="#i-arrow-left"/></svg>画面墙</button>`;
    const compareBtn = wide ? `<button class="btn sm ${comparing ? 'primary' : ''}" data-menu-trigger onclick="openCompareMenu(event,'${d.id}')" title="并排显示两台运行中的设备"><svg><use href="#i-split"/></svg>${comparing ? '取消并排' : '并排对比'}</button>` : '';

    if (!wide) {
      return `
        <div class="vb-focus-bar">
          ${backBtn}
          <div class="grow"></div>
          ${viewerIconActionsHTML(d)}
        </div>
        <div class="vb-filmstrip">
          ${running.map(x => `<div class="film-item ${x.id === d.id ? 'active' : ''}" onclick="openDevice('${x.id}')">
            <div class="film-thumb">${phoneSlotHTML(x, { style: 'width:48px;height:96px', touch: false, pad: 0 })}</div>
            <div class="film-label">${esc(x.name.replace('iPhone ', 'iP '))}</div>
          </div>`).join('')}
        </div>
        <div class="vb-focus-body">
          <div class="vb-stage-col">
            ${(d.agentThreadID || d.previewFailed || d.grantedUntil > Date.now()) ? `<div style="padding:8px 10px 0">${controlBannerHTML(d, true)}</div>` : ''}
            ${d.detached ? VariantA.detachedPlaceholder(d) : `<div class="vb-stage-screen" data-drop-device="${d.id}">${phoneSlotHTML(d, { style: 'width:100%;height:100%', bezelButtons: true, pad: 2 })}</div>`}
            <div class="vb-stage-bottom">
              ${isAndroidDev(d) ? androidHardwareBarHTML(d) : `<div class="row" style="gap:6px"><button class="btn sm" ${canControl(d) ? '' : 'disabled'} onclick="uiAction('${d.id}','launch','com.veil.demo')"><svg><use href="#i-play"/></svg>启动 Demo</button><button class="btn sm" onclick="State.bTab='actions';renderAll()">应用与指令</button><span class="muted small">不支持触摸</span></div>`}
            </div>
            <div style="height:236px;flex-shrink:0;display:flex;flex-direction:column;border-top:1px solid var(--sep);background:var(--bg)">
              ${controlPanelTabsHTML(d, 'b', 'bTab')}
            </div>
          </div>
        </div>`;
    }

    // Wide focus workspace: live filmstrip rail + stage (single or compare) + right inspector
    const primaryD = d;
    const stagePhone = (x, isPrimary) => `
      <div class="compare-pane ${isPrimary ? 'primary-pane' : ''}" style="cursor:pointer" onclick="${!isPrimary ? `swapBCompare('${x.id}')` : ''}">
        <div class="row" style="padding:6px 10px;gap:6px;border-bottom:1px solid var(--sep);background:var(--bg)">
          <span class="sdot ${x.state}"></span><strong class="ellipsis" style="font-size:12px">${esc(x.name)}</strong>
          ${isPrimary ? '<span class="pill blue" style="height:18px;font-size:10px">当前控制</span>' : '<span class="pill" style="height:18px;font-size:10px">点击切换控制</span>'}
          <div class="grow"></div>
          <button class="icon-btn sm" onclick="event.stopPropagation();detachDevice('${x.id}')" title="浮窗"><svg><use href="#i-detach"/></svg></button>
        </div>
        <div class="vb-stage-screen" style="padding:6px" data-drop-device="${x.id}">${phoneSlotHTML(x, { style: 'width:100%;height:100%', bezelButtons: true, pad: 2 })}</div>
        <div style="padding:4px 8px 7px">${androidHardwareBarHTML(x)}</div>
      </div>`;

    return `
      <div class="vb-focus-bar">
        ${backBtn}
        <div class="row" style="gap:7px;margin-left:4px"><strong style="font-size:13px">${esc(d.name)}</strong><span class="muted small">${esc(d.version)} · ${d.frameW}×${d.frameH}</span></div>
        <div class="grow"></div>
        ${compareBtn}
        ${viewerIconActionsHTML(d)}
      </div>
      <div class="vb-focus-body">
        <div class="vb-film-col">
          <div class="muted small" style="padding:2px 4px;font-weight:600">运行中 · ${running.length}</div>
          ${running.map(x => `<div class="film-item ${x.id === d.id ? 'active' : ''}" onclick="State.pinnedId && State.pinnedId !== '${x.id}' ? openDevice('${x.id}') : openDevice('${x.id}')">
            <div class="film-thumb">${phoneSlotHTML(x, { style: 'width:96px;height:184px', touch: false, pad: 0 })}</div>
            <div class="film-label">${esc(x.name)}</div>
            ${x.agentThreadID ? '<span class="pill purple" style="height:16px;font-size:9px;padding:0 4px">AI</span>' : ''}
          </div>`).join('')}
        </div>
        <div class="vb-stage-col">
          ${(d.agentThreadID || d.previewFailed || d.grantedUntil > Date.now()) ? `<div style="padding:8px 10px 0">${controlBannerHTML(d, true)}</div>` : ''}
          ${comparing ? `<div class="compare-stage">${stagePhone(d, true)}${stagePhone(pinD, false)}</div>` : (d.detached ? VariantA.detachedPlaceholder(d) : `<div class="vb-stage-screen" data-drop-device="${d.id}">${phoneSlotHTML(d, { style: 'width:100%;height:100%', bezelButtons: true, pad: 6 })}</div>`)}
          <div class="row" style="padding:6px 12px;border-top:1px solid var(--sep);font-size:11px;color:var(--text-3);background:var(--bg);flex-shrink:0">
            <span>低帧率预览 · 约 450 ms / 帧</span>
            <div class="grow"></div>
            <span>${comparing ? '并排显示 2 台设备（右侧控制面板作用于「当前控制」设备）' : isAndroidDev(d) ? '点击或拖动画面发送 tap / swipe' : 'iOS 不支持触摸，请用右侧指令控制'}</span>
          </div>
        </div>
        <aside class="vb-inspector-col">${controlPanelTabsHTML(primaryD, 'b', 'bTab')}</aside>
      </div>`;
  },
};

function openCompareMenu(e, currentId) {
  const others = State.devices.filter(d => d.state === 'ready' && d.id !== currentId);
  openMenuFromEvent(e, `
    <div class="menu-head">并排对比一台设备</div>
    ${State.pinnedId ? `<button class="menu-item" onclick="closePopover();State.pinnedId=null;renderAll()">${iconSvg('x')}取消并排显示</button><div class="menu-sep"></div>` : ''}
    ${others.length ? others.map(x => `<button class="menu-item" onclick="closePopover();State.pinnedId='${x.id}';renderAll()">${kindIconHTML(x, 14)}<span>${esc(x.name)}</span></button>`).join('') : '<div class="menu-item muted">没有其他运行中的设备</div>'}
  `, 236);
}

function swapBCompare(otherId) {
  const prev = State.selectedId;
  State.selectedId = otherId;
  State.pinnedId = prev;
  renderAll();
}
