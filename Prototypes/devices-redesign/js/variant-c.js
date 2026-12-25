// Variant C — 模拟器控制台 (Simulator Studio + Hardware Bezel + Bottom Console + Live Dock)

const VariantC = {
  render() {
    const d = currentDevice() || State.devices[0];
    return `<div class="vc-root">
      ${this.toolbar(d)}
      ${State.viewC === 'library' ? this.libraryView() : this.stageView(d)}
      ${this.dock(d)}
    </div>`;
  },

  toolbar(d) {
    return `<div class="vc-toolbar">
      <button class="btn sm ${State.viewC === 'library' ? 'primary' : ''}" onclick="State.viewC=State.viewC==='library'?'stage':'library';renderAll()" title="打开全部设备启动台 (Launchpad)">
        <svg><use href="#i-grid"/></svg>设备库
      </button>
      <div class="hud-sep" style="margin:0 3px"></div>
      <button class="btn sm ghost" style="max-width:46%;min-width:0" data-menu-trigger onclick="openDeviceQuickSwitch(event,'${d.id}')" title="快速切换正在运行的设备">
        ${kindIconHTML(d, 14)}<span class="ellipsis" style="font-weight:600;color:var(--text)">${esc(d.name)}</span><svg style="width:11px;height:11px"><use href="#i-chevron-down"/></svg>
      </button>
      <div class="grow"></div>
      <button class="icon-btn" title="浅色 / 深色外观" ${canControl(d) ? '' : 'disabled'} onclick="uiAction('${d.id}','${d.dark ? 'appearanceLight' : 'appearanceDark'}')"><svg><use href="#i-${d.dark ? 'moon' : 'sun'}"/></svg></button>
      <button class="icon-btn" title="保存截图" onclick="saveScreenshot('${d.id}')"><svg><use href="#i-camera"/></svg></button>
      <button class="icon-btn" title="批注截图" onclick="openAnnotate('${d.id}')"><svg><use href="#i-crop"/></svg></button>
      ${isSimulatedDev(d) ? `<button class="icon-btn" title="模拟器工具…" onclick="openSimTools('${d.id}')"><svg><use href="#i-sliders"/></svg></button>` : ''}
      ${d.kind === 'emulator' ? `<button class="icon-btn" title="端口反向映射" onclick="openPortsModal('${d.id}')"><svg><use href="#i-terminal"/></svg></button>` : ''}
      <button class="icon-btn" title="在浮窗中打开" ${d.state === 'ready' ? '' : 'disabled'} onclick="detachDevice('${d.id}')"><svg><use href="#i-detach"/></svg></button>
      <button class="icon-btn" title="更多操作" data-menu-trigger onclick="deviceToolsMenu(event,'${d.id}')"><svg><use href="#i-more"/></svg></button>
    </div>`;
  },

  stageView(d) {
    return `
      <div class="vc-stage-area">
        ${(d.agentThreadID || d.previewFailed || d.grantedUntil > Date.now()) ? `<div style="padding:8px 10px 0;flex-shrink:0">${controlBannerHTML(d, true)}</div>` : ''}
        ${d.detached ? VariantA.detachedPlaceholder(d) : `
          <div class="vc-screen-zone" data-drop-device="${d.id}">
            ${phoneSlotHTML(d, { style: 'width:100%;height:100%', bezelButtons: true, pad: 2 })}
          </div>`}
        <div class="vc-status-strip">
          <span>低帧率预览 · <span class="mono num">${d.frameW}×${d.frameH}</span> · ${stateLabel(d)}</span>
          <div class="row" style="gap:6px">
            ${d.state === 'ready' ? (isAndroidDev(d) ? '<span class="ok">支持触摸与滑动</span>' : '<span>不支持触摸</span>') : ''}
            ${d.state === 'ready' ? grantControlButtonHTML(d, false) : ''}
          </div>
        </div>
      </div>
      <div style="padding:7px 10px;border-top:1px solid var(--sep);background:var(--bg);flex-shrink:0">
        ${commandComposerHTML(d, 'ct', { chips: false })}
      </div>
      ${this.consoleDrawer(d)}`;
  },

  consoleDrawer(d) {
    const open = State.cConsoleOpen;
    const tab = State.cConsoleTab || 'log';
    const cnt = State.logs.length;
    const body = open ? `<div class="vc-console-body">${this.consoleBody(d, tab)}</div>` : '';
    return `<div class="vc-console">
      <div class="vc-console-head">
        ${[['log', `活动记录 ${cnt}`], ['command', '控制与文件'], ['ports', `端口 ${d.portForwards.length}`], ['diag', '环境诊断']].map(([v, l]) => `<button class="vc-console-tab ${tab === v ? 'active' : ''}" onclick="State.cConsoleTab='${v}';State.cConsoleOpen=true;renderAll()">${l}</button>`).join('')}
        <div class="grow"></div>
        ${open && tab === 'log' && State.logs.length ? `<button class="btn sm ghost" onclick="State.logs=[];renderAll()">清空</button>` : ''}
        <button class="icon-btn sm" title="${open ? '收起控制台' : '展开控制台'}" onclick="State.cConsoleOpen=!State.cConsoleOpen;renderAll()"><svg><use href="#i-${open ? 'chevron-down' : 'chevron-up'}"/></svg></button>
      </div>
      ${body}
    </div>`;
  },

  consoleBody(d, tab) {
    const dis = canControl(d) ? '' : 'disabled';
    if (tab === 'log') {
      if (!State.logs.length) return `<div class="empty-box" style="height:150px;padding:10px"><svg><use href="#i-terminal"/></svg><div class="small">还没有操作记录。点击画面、切换外观、启动应用后，这里会实时显示对应的 VPMobileAction。</div></div>`;
      return `<table class="log-table">
        ${State.logs.slice(0, 40).map(l => {
          const shortOp = l.proto.replace('MOBILE_OPERATION_', '').toLowerCase();
          const p = l.payload;
          const detail = p.argument ? p.argument : (p.x !== undefined ? `(${p.x}, ${p.y})${p.end_x !== undefined ? ' → ' + p.end_x + ',' + p.end_y : ''}` : (p.port ? 'port ' + p.port : (l.note || '—')));
          return `<tr>
            <td class="muted num">${l.ts}</td>
            <td><span style="color:${shortOp === 'tap' || shortOp === 'swipe' ? '#c9a5ff' : shortOp === 'boot' || shortOp === 'shutdown' ? '#f0a05b' : '#8cc0ff'}">${shortOp}</span></td>
            <td class="text-2" style="max-width:118px;overflow:hidden;text-overflow:ellipsis">${esc(l.dev)}</td>
            <td class="text-2" style="max-width:210px;overflow:hidden;text-overflow:ellipsis" title="${esc(detail)}">${esc(detail)}</td>
            <td class="ok">✓</td>
          </tr>`;
        }).join('')}
      </table>`;
    }
    if (tab === 'command') {
      return `
        <div style="display:flex;flex-direction:column;gap:10px">
          ${commandComposerHTML(d, 'c')}
          <div class="row" style="flex-wrap:wrap;gap:6px">
            <button class="btn sm" ${dis} onclick="chooseFileForDevice('${d.id}')"><svg><use href="#i-upload"/></svg>选择文件…</button>
            ${isAndroidDev(d) ? `<button class="btn sm" ${dis} onclick="uiAction('${d.id}','hardwareKey','power')">电源键</button><button class="btn sm" ${dis} onclick="uiAction('${d.id}','hardwareKey','volumeUp')">音量 +</button><button class="btn sm" ${dis} onclick="uiAction('${d.id}','hardwareKey','volumeDown')">音量 -</button><button class="btn sm" ${dis} onclick="uiAction('${d.id}','hardwareKey','enter')">回车</button>` : ''}
            ${d.owned ? `<button class="btn sm destructive" onclick="shutdownDevice('${d.id}')">关闭设备</button>` : ''}
          </div>
          <div class="muted small">提示：可直接把 .app / .ipa / .apk 或图片拖进上方手机屏幕，也可以点击 Android 机身侧边的电源 / 音量键。</div>
        </div>`;
    }
    if (tab === 'ports') {
      if (d.kind !== 'emulator') return `<div class="empty-box" style="height:150px"><svg><use href="#i-terminal"/></svg><div class="small">端口反向映射（adb reverse）适用于 Android 模拟器。当前设备类型不支持。</div></div>`;
      return `
        <div style="display:flex;flex-direction:column;gap:12px">
          <div class="row" style="justify-content:space-between">
            <span class="form-label">当前映射到 ${esc(d.name)} 的端口</span>
            <button class="btn sm ghost" onclick="toast('已发现本地服务：3000 (Node)、5173 (Vite)、8080 (API)','refresh')">刷新本地服务</button>
          </div>
          <div class="row" style="flex-wrap:wrap;gap:6px">
            ${d.portForwards.map(p => `<span class="port-chip">localhost:${p}<button onclick="uiAction('${d.id}','reverseRemove','',{port:${p}})"><svg><use href="#i-x"/></svg></button></span>`).join('') || '<span class="muted small">暂无映射</span>'}
          </div>
          <div class="row" style="flex-wrap:wrap;gap:6px">
            <span class="small text-2">快速添加：</span>
            ${[3000, 5173, 8080, 9000].map(p => `<button class="btn sm outline" ${d.portForwards.includes(p) || !canControl(d) ? 'disabled' : ''} onclick="uiAction('${d.id}','reverse','',{port:${p}})">localhost:${p}</button>`).join('')}
            <button class="btn sm ghost" onclick="openPortsModal('${d.id}')">自定义端口…</button>
          </div>
        </div>`;
    }
    // diag
    const rows = [
      ['Xcode 27.3 与 simctl', true, 'iOS 模拟器运行时 27.3 已加载'],
      ['devicectl 真机服务', !State.devices.some(x => x.issues.includes('diskImage')), State.devices.some(x => x.issues.includes('diskImage')) ? '「罗渊的 iPhone」磁盘映像未挂载' : '正常'],
      ['Android Platform-Tools (adb)', !State.adbMissingScenario, State.adbMissingScenario ? '未安装（见下方修复提示）' : '35.0.1'],
      ['Android Emulator', !State.adbMissingScenario, State.adbMissingScenario ? '未安装' : '36.1.9'],
    ];
    return `<div style="display:flex;flex-direction:column;gap:8px">
      ${State.envIssues.length ? globalIssuesHTML() : ''}
      ${rows.map(([name, ok, sub]) => `<div class="row" style="justify-content:space-between;font-size:12px">
        <span class="row" style="gap:7px"><svg class="ic" style="color:${ok ? 'var(--ok)' : 'var(--warn)'}"><use href="#i-${ok ? 'check' : 'alert'}"/></svg><span>${name}</span></span>
        <span class="muted small">${sub}</span>
      </div>`).join('')}
      <div><button class="btn sm outline" onclick="State.modal={type:'env'};renderModal()">打开完整环境诊断与修复命令</button></div>
    </div>`;
  },

  libraryView() {
    const q = (State.search || '').toLowerCase().trim();
    const f = State.filter || 'all';
    const list = State.devices.filter(d => {
      if (q && !d.name.toLowerCase().includes(q)) return false;
      if (f === 'running' && d.state !== 'ready') return false;
      if (f === 'ios' && isAndroidDev(d)) return false;
      if (f === 'android' && !isAndroidDev(d)) return false;
      return true;
    });
    return `<div style="flex:1;min-height:0;display:flex;flex-direction:column;background:var(--bg)">
      <div style="padding:10px 12px;border-bottom:1px solid var(--sep);display:flex;flex-direction:column;gap:8px;flex-shrink:0">
        <div class="row" style="gap:8px">
          <div class="search-box grow"><svg><use href="#i-search"/></svg><input class="inp" data-focus-key="c-lib-search" placeholder="搜索全部模拟器、AVD 与真机…" value="${esc(State.search)}" oninput="State.search=this.value;renderAll()"></div>
          <button class="icon-btn" title="环境诊断" onclick="State.modal={type:'env'};renderModal()"><svg><use href="#i-shield"/></svg></button>
          <button class="btn sm" onclick="refreshDevices()"><svg><use href="#i-refresh"/></svg></button>
        </div>
        <div class="seg compact" style="display:flex">${[['all', '全部'], ['running', '运行中'], ['ios', 'iOS'], ['android', 'Android']].map(([v, l]) => `<button class="grow ${f === v ? 'active' : ''}" onclick="State.filter='${v}';renderAll()">${l}</button>`).join('')}</div>
        ${State.envIssues.length ? globalIssuesHTML() : ''}
      </div>
      <div style="flex:1;min-height:0;overflow-y:auto;padding:12px 12px 16px">
        <div class="vc-lib-grid">${list.map(d => this.libCard(d)).join('')}</div>
      </div>
    </div>`;
  },

  libCard(d) {
    const run = d.state === 'ready' || d.state === 'starting';
    return `<div class="lib-card">
      <div class="lib-visual ${run ? 'running' : ''}">
        ${run ? phoneSlotHTML(d, { style: 'width:100%;height:100%', pad: 2, touch: false }) : `
          <div style="display:flex;flex-direction:column;align-items:center;gap:6px;color:${d.state === 'unavailable' ? 'var(--warn)' : 'var(--text-3)'}">
            ${kindIconHTML(d, 38)}
            <span class="pill" style="height:20px">${esc(d.version)}</span>
          </div>`}
        <div class="live-screen-badges">
          <span class="mini-tag ${run ? 'green' : ''}">${stateLabel(d)}</span>
          ${d.owned ? '<span class="mini-tag">Veil 托管</span>' : ''}
        </div>
      </div>
      <div>
        <div class="ellipsis" style="font-weight:600;font-size:12.5px" title="${esc(d.name)}">${esc(d.name)}</div>
        <div class="muted small" style="margin-top:2px">${esc(KIND_TITLES[d.kind])} · ${d.memoryBytes ? fmtMem(d.memoryBytes) : d.version}</div>
        ${d.issues.length ? `<div class="small muted" style="margin-top:4px;line-height:1.35;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden">${esc(HINTS[d.issues[0]])}</div>` : ''}
      </div>
      <div class="row" style="gap:5px;margin-top:auto">
        ${d.state === 'stopped' ? `<button class="btn sm primary grow" onclick="bootDevice('${d.id}')"><svg><use href="#i-play"/></svg>启动</button>`
          : d.state === 'ready' ? `<button class="btn sm primary grow" onclick="openDevice('${d.id}')">${d.detached ? '显示浮窗' : '查看画面'}</button>`
          : d.state === 'starting' ? `<span class="pill amber num grow" style="justify-content:center">启动中 ${Math.round(d.bootProgress)}%</span>`
          : `<button class="btn sm grow" onclick="toggleLuoyuanPhone()">重新检测</button>`}
        ${d.owned && run ? `<button class="icon-btn sm" title="关机" onclick="shutdownDevice('${d.id}')"><svg style="color:var(--danger)"><use href="#i-power"/></svg></button>` : ''}
        ${d.state === 'ready' ? `<button class="icon-btn sm" title="浮窗打开" onclick="detachDevice('${d.id}')"><svg><use href="#i-detach"/></svg></button>` : ''}
      </div>
    </div>`;
  },

  dock(d) {
    const active = State.devices.filter(x => x.state === 'ready');
    return `<div class="vc-dock-wrap">
      <div class="vc-dock">
        ${active.map(x => {
          const isCur = x.id === d.id && State.viewC === 'stage';
          return `<div class="dock-item running ${isCur ? 'active' : ''}" onclick="State.viewC='stage';openDevice('${x.id}')">
            <div class="dock-label-tip">${esc(x.name)} · ${x.detached ? '浮窗中' : (x.agentThreadID ? '智能体控制中' : '运行中')}</div>
            ${x.agentThreadID ? '<span class="dock-agent-badge">AI</span>' : ''}
            <div class="dock-tile" style="background:${isAndroidDev(x) ? 'linear-gradient(145deg,#1f5c4f,#142d28)' : 'linear-gradient(145deg,#2d4f8f,#1b2a4f)'};${isCur ? 'border-color:var(--accent-bright);box-shadow:0 0 0 2px var(--accent-soft-2)' : ''}">
              <svg style="width:22px;height:22px;color:#fff"><use href="#i-${deviceIconName(x)}"/></svg>
              ${x.detached ? '<span style="position:absolute;right:2px;bottom:1px;font-size:8px;color:#ffd60a">↗</span>' : ''}
            </div>
            <div class="dock-dot"></div>
          </div>`;
        }).join('')}
        ${active.length ? '<div class="hud-sep" style="height:28px;margin:0 2px 12px"></div>' : ''}
        <div class="dock-item" onclick="State.viewC='library';renderAll()">
          <div class="dock-label-tip">全部设备与启动台</div>
          <div class="dock-tile" style="background:var(--surface)"><svg style="width:21px;height:21px;color:var(--text-2)"><use href="#i-grid"/></svg></div>
          <div class="dock-dot"></div>
        </div>
      </div>
    </div>`;
  },
};
