// Central in-memory state & VPMobileAction dispatcher (PROTOTYPE)

const State = {
  variant: new URLSearchParams(location.search).get('variant') || 'A2',
  inspectorW: /** @type {number|string} */ (480),
  theme: 'dark',
  devices: initialDevices(),
  selectedId: 'sim-18pro',
  pinnedId: null,            // side-by-side compare target (Variant B / A wide)
  viewB: 'wall',             // 'wall' | 'focus'
  viewC: 'stage',            // 'stage' | 'library'
  aDrawerOpen: /** @type {string|boolean} */ (false),        // narrow A slide-over drawer ('list' | 'inspector')
  aRightOpen: true,          // wide A right inspector column
  aTab: 'control',           // control | actions | tools
  bTab: 'control',
  cConsoleOpen: true,
  cConsoleTab: 'log',        // log | command | ports | diag
  cCmdOp: 'openURL',
  cCmdArg: '',
  aCmdOp: 'openURL',
  aCmdArg: '',
  bCmdOp: 'openURL',
  bCmdArg: '',
  search: '',
  filter: 'all',             // all | running | ios | android
  wallFilter: 'all',         // all | running | stopped
  envIssues: [],             // global VPMobileInventory.issues (e.g. 'adb','emulator')
  adbMissingScenario: false,
  viewer: 'v_' + Math.random().toString(36).slice(2, 9),
  threadID: 'thread_current_veil',
  logs: [],
  modal: null,
  popover: null,             // { type, x, y, width, devId, ... }
  annotations: [],           // strokes for annotate modal
  floatZ: 260,
  pendingFile: null,
  showStatePanel: false,
};

const VARIANT_META = {
  A2: { name: '设备工作台' },
  A: { name: '主从舞台', full: 'A · 主从分栏舞台', desc: '常驻设备列表 + 中央大屏舞台 + 按需展开的右侧控制抽屉。适合边浏览设备边精细操作一台机器，窄侧栏下自动收纳为抽屉。' },
  B: { name: '实时画面墙', full: 'B · 实时画面墙', desc: '打开即见所有运行中设备的实时画面网格，已关机设备收纳为紧凑卡片；点击画面进入聚焦或并排对比。适合监控多台模拟器。' },
  C: { name: '模拟器控制台', full: 'C · 模拟器控制台', desc: '单设备深度调试工作台：硬件边框按键、底部指令/活动日志/端口/诊断控制台、常驻底部 Live Dock 与全设备启动台。' },
};

function devById(id) { return State.devices.find(d => d.id === id); }
function currentDevice() { return devById(State.selectedId); }
function markActive(d) { d.lastActive=Date.now(); d.idleUntil=0; }
function canControl(d) { return d && !d.otherWindow && d.state === 'ready' && !needsConsent(d) && !d.previewFailed && d.controller && !d.agentThreadID; }
function isViewingInPanel(d) { return d && !d.detached; }

function fmtMem(bytes) {
  if (!bytes) return '';
  return (bytes / 1e9).toFixed(1) + ' GB';
}

function stateLabel(d) {
  if (d.state === 'ready') return HINTS.ready;
  if (d.state === 'starting') return HINTS.starting;
  if (d.state === 'stopped') return HINTS.stopped;
  return HINTS.unavailable;
}

function deviceIconName(d) {
  if (d.name.startsWith('iPad') || d.name.includes('Tablet')) return 'tablet';
  return 'phone';
}

function kindIconHTML(d, size = 16) {
  return `<svg class="ic" style="width:${size}px;height:${size}px"><use href="#i-${deviceIconName(d)}"/></svg>`;
}

// ── Protocol log ──────────────────────────────────────
function pushLog(op, d, extra = {}, note = '') {
  const now = new Date();
  const ts = [now.getHours(), now.getMinutes(), now.getSeconds()].map(n => String(n).padStart(2, '0')).join(':');
  /** @type {Record<string,any>} */
  const cleanExtra = { ...extra };
  if (op === 'text' || op === 'pasteText') cleanExtra.argument = '••••';
  if (cleanExtra.bundleID) { cleanExtra.bundle_id = cleanExtra.bundleID; delete cleanExtra.bundleID; }
  if (cleanExtra.permissionService) { cleanExtra.permission_service = cleanExtra.permissionService; delete cleanExtra.permissionService; }
  const payload = {
    id: d ? d.id : '',
    operation: OP_PROTO[op] || op,
    viewer: State.viewer,
    frame_id: d ? `f_${String(Date.now()).slice(-5)}` : '',
    thread_id: State.threadID,
    ...cleanExtra,
  };
  Object.keys(payload).forEach(k => { if (payload[k] === '' || payload[k] === 0) delete payload[k]; });
  payload.id = d ? d.id : undefined;
  State.logs.unshift({ ts, op, proto: OP_PROTO[op] || op, dev: d ? d.name : '—', note, payload });
  if (State.logs.length > 120) State.logs.pop();
}

// ── Toast & UI notifications ──────────────────────────
let lastNoTouchToast = 0;
function toast(msg, icon = 'check', ms = 2800) {
  const root = document.getElementById('toast-root');
  const el = document.createElement('div');
  el.className = 'toast';
  el.innerHTML = `<svg class="ic" style="color:var(--accent-bright)"><use href="#i-${icon}"/></svg><span>${esc(msg)}</span>`;
  root.appendChild(el);
  while (root.children.length > 3) root.firstChild.remove();
  setTimeout(() => { el.style.transition = 'opacity .25s, transform .25s'; el.style.opacity = '0'; el.style.transform = 'translateY(-8px)'; setTimeout(() => el.remove(), 260); }, ms);
}

// ── Rendering orchestration (preserves focused inputs across refreshes) ──
function snapshotFocus() {
  const el = document.activeElement;
  if (!(el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el instanceof HTMLSelectElement)) return null;
  const key = el.dataset && el.dataset.focusKey;
  if (!key) return null;
  if(el instanceof HTMLSelectElement) return {key};
  return { key, start: el.selectionStart, end: el.selectionEnd };
}
function restoreFocus(snap) {
  if (!snap) return;
  const el = document.querySelector(`[data-focus-key="${CSS.escape(snap.key)}"]`);
  if (el instanceof HTMLElement) {
    el.focus({ preventScroll: true });
    try { if (snap.start != null && (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement)) el.setSelectionRange(snap.start, snap.end); } catch (e) {}
  }
}

function renderAll(opts = {}) {
  const focusSnap = snapshotFocus();
  document.documentElement.dataset.theme = State.theme;
  const insp = document.getElementById('inspector');
  const conv = document.getElementById('conversation');
  const isFull = State.inspectorW === 'full';
  insp.classList.toggle('full-width', isFull);
  insp.style.width = isFull ? '' : State.inspectorW + 'px';
  conv.style.display = isFull ? 'none' : '';
  document.getElementById('expand-use').setAttribute('href', isFull ? '#i-restore' : '#i-expand');

  const body = document.getElementById('inspector-body');
  document.body.classList.toggle('studio', State.variant === 'A2');
  if (State.variant === 'A2') Studio.render(body);
  else if (State.variant === 'A') body.innerHTML = VariantA.render();
  else if (State.variant === 'B') body.innerHTML = VariantB.render();
  else body.innerHTML = VariantC.render();
  body.dataset.variant = State.variant;

  renderFloatingWindows();
  if (State.variant === 'A2') Studio.mount();
  renderModal();
  renderPopover();
  renderStatePanel();
  renderSwitcher();
  restoreFocus(focusSnap);

  requestAnimationFrame(() => {
    fitPhones();
    if (typeof opts.after === 'function') opts.after();
  });
  updateChatThumb();
}

function renderSwitcher() {
  const m = VARIANT_META[State.variant];
  document.getElementById('ps-key').textContent = State.variant;
  document.getElementById('ps-name').textContent = m.name;
  document.querySelectorAll('#ps-tabs button').forEach(b => b.classList.toggle('active', b.getAttribute('data-v') === State.variant));
  const desc = document.getElementById('ps-desc');
  if (desc) desc.textContent = State.inspectorW === 'full' ? '全宽展开模式' : `检查器宽度 ${State.inspectorW}px`;
  document.querySelectorAll('#proto-switcher .ps-tool[data-w]').forEach(b => {
    const w = b.getAttribute('data-w') === 'full' ? 'full' : +b.getAttribute('data-w');
    b.classList.toggle('active', w === State.inspectorW);
  });
  const th = document.getElementById('ps-theme');
  if (th) th.innerHTML = `<svg class="ic"><use href="#i-${State.theme === 'dark' ? 'sun' : 'moon'}"/></svg>`;
}

function setVariant(v) {
  Studio.leave();
  State.variant = v;
  if (v === 'A2') Studio.resume();
  State.popover = null;
  const url = new URL(location.href);
  url.searchParams.set('variant', v);
  history.replaceState(null, '', url.toString());
  renderAll();
}

function cycleVariant(dir) {
  const keys = ['A2','A', 'B', 'C'];
  const i = keys.indexOf(State.variant);
  setVariant(keys[(i + dir + keys.length) % keys.length]);
}

function toggleInspectorWidth(forceW) {
  if (forceW !== undefined) State.inspectorW = forceW;
  else State.inspectorW = State.inspectorW === 'full' ? (State.variant === 'A2' ? 560 : 480) : 'full';
  Studio.immersive = false;
  if (State.inspectorW === 'full') State.aRightOpen = true;
  renderAll();
}

// ── Device lifecycle actions ──────────────────────────
function bootDevice(id) {
  const d = devById(id);
  if (!d || physicalDevice(d) || d.state !== 'stopped') return;
  if (State.adbMissingScenario && isAndroidDev(d)) { toast('ADB 未安装，无法启动 Android 设备（可在场景面板恢复）', 'alert'); return; }
  pushLog('boot', d, {}, '启动设备');
  d.state = 'starting';
  if(State.variant==='A2'){
    d.waiting=false;
    renderAll();
    setTimeout(()=>{d.waiting=true;renderAll();},900);
    setTimeout(()=>{
      if(d.state!=='starting') return;
      Object.assign(d,{state:'ready',kind:d.kind==='avd'?'emulator':d.kind,owned:true,controller:true,
        agentThreadID:'',memoryBytes:2.8e9,waiting:false,previewFailed:false,locked:false,lastActive:Date.now()});
      if(State.selectedId===id) Studio.entered(d);
      else toast(d.name+' 已就绪');
      renderAll();
    },1450);
    return;
  }
  d.bootProgress = 8;
  markActive(d);
  renderAll();
  const timer = setInterval(() => {
    d.bootProgress = Math.min(100, d.bootProgress + 14 + Math.random() * 12);
    if (d.bootProgress >= 100) {
      clearInterval(timer);
      d.state = 'ready';
      d.kind = d.kind === 'avd' ? 'emulator' : d.kind;
      d.owned = true;
      d.controller = true;
      d.agentThreadID = ''; d.agentName = '';
      d.memoryBytes = 2.6e9 + Math.random() * 1.6e9;
      d.locked = false;
      markActive(d);
      toast(`${d.name} 已就绪（Veil 托管，空闲 15 分钟自动关闭）`, 'phone');
    }
    renderAll();
  }, 220);
}

function shutdownDevice(id) {
  const d = devById(id);
  if (!d || d.state !== 'ready') return;
  if(physicalDevice(d)) return;
  pushLog('shutdown', d, {}, '关闭设备');
  if (d.detached) d.detached = false;
  Object.assign(d, { state: 'stopped', idleUntil:0, owned: false, controller: false, agentThreadID: '', agentName: '', memoryBytes: 0, portForwards: [], badges: {}, notifications: [], app: 'home', grantedUntil: 0 });
  renderAll();
  toast(`已关闭 ${d.name}`);
}

function openDevice(id) {
  const d = devById(id);
  if (!d) return;
  if (d.state !== 'ready') { toast(`${d.name} 当前${stateLabel(d)}，请先启动设备`, 'info'); return; }
  // Physical privacy confirmation (MobilePanel.confirming)
  if (needsConsent(d)) {
    State.modal = { type: 'privacy', deviceId: id };
    renderModal();
    return;
  }
  enterViewer(d);
}

function enterViewer(d) {
  if (needsConsent(d) || d.state!=='ready') return;
  if(State.variant==='A2') Studio.entered(d);
  if (d.detached) {
    bringFloatToFront(d);
    toast(`浮窗中的 ${d.name} 已置于最前`, 'pip');
    return;
  }
  State.selectedId = d.id;
  markActive(d);
  if (!d.agentThreadID && !d.previewFailed) d.controller = true;
  d.locked = false;
  if (State.variant === 'B') State.viewB = 'focus';
  if (State.variant === 'C') State.viewC = 'stage';
  State.aDrawerOpen = false;
  renderAll();
}

function takeoverDevice(id) {
  const d = devById(id);
  if (!d) return;
  pushLog('takeover', d, {}, '接管设备');
  d.grantedUntil=0; d.agentThreadID = ''; d.agentName = ''; d.controller = true; d.previewFailed = false;
  markActive(d);
  renderAll();
  toast('已接管设备，你现在可以控制', 'hand');
}

function releaseViewer(d) {
  if (!d) return;
  pushLog('release', d, {}, '释放查看器');
}

function detachDevice(id) {
  const d = devById(id);
  if(d && needsConsent(d)) {openDevice(id);return;}
  if (!d || d.state !== 'ready') return;
  d.otherWindow=false;
  d.detached = true;
  if (!d.floatPos) {
    const n = State.devices.filter(x => x.detached).length;
    const floatLayer = document.getElementById('floating-layer');
    const iw = window.innerWidth;
    if(State.variant==='A2') d.floatPos={x:Math.max(0,iw-400-(n-1)*390),y:85};
    else d.floatPos = { x: Math.max(80, iw - 410 - (n % 4) * 48 - 16), y: 76 + (n % 4) * 36 };
  }
  d.z = ++State.floatZ;
  State.aDrawerOpen = false;
  renderAll();
  toast(`已在浮窗中打开 ${d.name}（可拖动标题栏）`, 'pip');
}

function dockDevice(id) {
  const d = devById(id);
  if (!d) return;
  d.detached = false;
  State.selectedId = id;
  if (State.variant === 'B') State.viewB = 'focus';
  if (State.variant === 'C') State.viewC = 'stage';
  pushLog('release', d, {}, '放回检查器');
  renderAll();
}

function bringFloatToFront(d) {
  d.z = ++State.floatZ;
  renderFloatingWindows();
  if(State.variant==='A2') Studio.mount();
}

// ── Grant / agent consent ─────────────────────────────
function requestGrant(id) {
  const d = devById(id);
  if (!d) return;
  State.modal = { type: 'grant', deviceId: id };
  renderModal();
}

function confirmGrant(id) {
  const d = devById(id);
  const physical = !isSimulatedDev(d);
  pushLog('grant', d, { argument: physical ? 'physical_confirmed' : '' }, '授予当前线程 15 分钟控制权限');
  markActive(d);
  d.grantedUntil = Date.now() + 15 * 60 * 1000;
  State.modal = null;
  renderAll();
  toast(physical ? '已临时授权当前线程 15 分钟（真机安装与系统修改仍受保护）' : '已授权当前线程 15 分钟，智能体现在可操作这台模拟器', 'shield', 4200);
}

// ── Sending VPMobileAction commands ───────────────────
function sendCommand(deviceId, op, argument, extra = {}, silent = false) {
  const d = devById(deviceId);
  if (!d || d.state !== 'ready') return false;
  if (!canControl(d)) {
    if (!silent) toast(d.agentThreadID ? '智能体正在控制此设备，请先「接管设备」' : '需要先获得控制权才能发送此操作', 'lock');
    return false;
  }
  pushLog(op, d, { argument: argument || undefined, ...extra });
  markActive(d);
  applyPhoneEffect(d, op, argument, extra);
  return true;
}

function applyPhoneEffect(d, op, arg, extra = {}) {
  let bannerText = '';
  switch (op) {
    case 'home': d.app = 'home'; d.recentsOpen = false; d.locked = false; break;
    case 'back': if (d.recentsOpen) d.recentsOpen = false; else if (d.app !== 'home') d.app = 'home'; else d.locked = false; break;
    case 'recents': d.recentsOpen = !d.recentsOpen; break;
    case 'appearanceLight': d.dark = false; break;
    case 'appearanceDark': d.dark = true; break;
    case 'openURL': if (arg) { d.url = arg; d.app = 'web'; } break;
    case 'launch': {
      if (arg) {
        d.badges[arg] = 0;
        if (arg.includes('demo')) d.app = 'demo';
        else if (arg.includes('Preferences') || arg.includes('settings')) d.app = 'settings';
        else if (arg.includes('safari') || arg.includes('chrome') || arg.includes('browser')) d.app = 'web';
        else if (arg.includes('Maps') || arg.includes('maps')) d.app = 'maps';
        else if (arg.includes('Photos') || arg.includes('photos')) d.app = 'photos';
        else { d.customBundle = arg; d.app = 'generic'; }
        bannerText = `已启动 ${arg}`;
      }
      break;
    }
    case 'terminate': d.app = 'home'; bannerText = `已终止应用 ${arg || ''}`; break;
    case 'text': case 'pasteText': {
      if (arg) {
        d.typedOverlay = (op === 'text' ? '输入文字：' : '剪贴板写入：') + arg;
        clearTimeout(d._typedTimer);
        d._typedTimer = setTimeout(() => { d.typedOverlay = ''; renderAll(); }, 2200);
      }
      break;
    }
    case 'hardwareKey':
      if (arg === 'power') { d.locked = !d.locked; }
      else if (arg === 'volumeUp' || arg === 'volumeDown') {
        d.volume = Math.max(0, Math.min(16, (d.volume ?? 9) + (arg === 'volumeUp' ? 1 : -1)));
        clearTimeout(d._volTimer);
        d._volTimer = setTimeout(() => { d.volume = undefined; renderAll(); }, 1300);
      }
      break;
    case 'fontSize': d.fontSize = arg || 'normal'; break;
    case 'setLocation': d.location = arg; break;
    case 'clearLocation': d.location = null; break;
    case 'rotation':
      d.turning=Date.now();d.zoom=1;
      if (arg === 'free') { d.rotationAuto = true; d.rotation = 0; }
      else { d.rotationAuto = false; d.rotation = Number(arg) || 0; }
      break;
    case 'network':
      if (arg === 'wifiOn') d.wifiOn = true;
      if (arg === 'wifiOff') d.wifiOn = false;
      if (arg === 'dataOn') d.dataOn = true;
      if (arg === 'dataOff') d.dataOn = false;
      break;
    case 'testPush': {
      try {
        const payload = JSON.parse(arg);
        const aps = payload.aps || {};
        const bId = extra.bundleID || 'com.veil.demo';
        if (typeof aps.badge === 'number') d.badges[bId] = aps.badge;
        let title = 'Veil Demo', body = '测试通知';
        if (typeof aps.alert === 'string') body = aps.alert;
        else if (aps.alert && typeof aps.alert === 'object') { title = aps.alert.title || title; body = aps.alert.body || body; }
        firePushOnPhone(d, title, body, false);
      } catch (e) {}
      break;
    }
    case 'appPermission':
      if (extra.permissionService) d.perms[extra.permissionService] = arg;
      bannerText = `权限已更新：${PERM_LABEL[extra.permissionService] || ''} → ${PERM_DECISION_LABEL[arg] || arg}`;
      break;
    case 'install':
      bannerText = `正在安装 ${arg}…`;
      setTimeout(() => { toast(`已安装到 ${d.name}：${arg}`, 'check'); }, 1200);
      break;
    case 'media':
      d.photos.unshift(arg.split('/').pop());
      d.app = 'photos';
      bannerText = `已导入媒体到照片：${arg.split('/').pop()}`;
      break;
    case 'reverse':
      if (extra.port && !d.portForwards.includes(extra.port)) d.portForwards.push(extra.port);
      break;
    case 'reverseRemove':
      d.portForwards = d.portForwards.filter(p => p !== extra.port);
      break;
  }
  if (bannerText) toast(bannerText, 'check', 2200);
}

function firePushOnPhone(d, title, body, fromTap = true) {
  d.notifications.unshift({ title, body, time: Date.now() });
  d.activeBanner = { title, body };
  clearTimeout(d._pushTimer);
  d._pushTimer = setTimeout(() => { d.activeBanner = null; renderAll(); }, 3400);
}

// ── Simple HTML operations from shared controls (log + effect) ──
function uiAction(deviceId, op, arg = '', extra = {}) {
  const d = devById(deviceId);
  if (!d) return;
  // Allow appearance / hardware / home keys even in watch-only? In MobileViewer actions are disabled unless controls.
  const sent = sendCommand(deviceId, op, arg, extra);
  if (!sent) return;
  renderAll();
}

// ── Touch gestures on rendered phone screens ──────────
const Gesture = { active: null };

function bindTouchGestures() {
  document.addEventListener('pointerdown', (e) => {
    if(!(e.target instanceof Element)) return;
    // Hardware side buttons on bezel
    const hw = e.target.closest('[data-hw-key]');
    if (hw instanceof HTMLElement) {
      e.stopPropagation();
      const slot = hw.closest('[data-phone-slot]');
      if (slot instanceof HTMLElement) {
        const d = devById(slot.dataset.phoneSlot);
        if (!canControl(d)) { toast(d.agentThreadID ? '智能体控制中，请先接管' : '仅观看模式，无法发送硬件按键', 'lock'); return; }
        uiAction(d.id, 'hardwareKey', hw.dataset.hwKey, {});
      }
      return;
    }

    const scr = e.target.closest('.phone-screen[data-screen-dev]');
    if (!(scr instanceof HTMLElement) || scr.closest('.tool-thumb')) return;
    // Ignore clicks inside annotation canvas or modals
    if (e.target.closest('.float-win-bar')) return;
    const d = devById(scr.dataset.screenDev);
    if (!d || d.state !== 'ready') return;

    // Inside detached window: bring to front
    const fw = scr.closest('.float-win');
    if (fw instanceof HTMLElement) { d.z = ++State.floatZ; fw.style.zIndex = d.z; }

    const rect = scr.getBoundingClientRect();
    Gesture.active = {
      devId: d.id, scr,
      startClientX: e.clientX, startClientY: e.clientY,
      x: (e.clientX - rect.left) / rect.width,
      y: (e.clientY - rect.top) / rect.height,
      startT: performance.now(),
      targetEl: e.target.closest('[data-nt-tap],[data-nt-nav],[data-app-id]'),
    };
  });

  document.addEventListener('pointerup', (e) => {
    const g = Gesture.active;
    Gesture.active = null;
    if (!g) return;
    const d = devById(g.devId);
    if (!d || d.state !== 'ready') return;
    if(!g.scr.isConnected) return;
    const scr = g.scr;
    const rect = scr.getBoundingClientRect();
    const endRX = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
    const endRY = Math.max(0, Math.min(1, (e.clientY - rect.top) / rect.height));
    const dx = (endRX - g.x) * rect.width, dy = (endRY - g.y) * rect.height;
    const dist = Math.hypot(dx, dy);
    const dur = Math.max(50, Math.min(3000, Math.round(performance.now() - g.startT)));
    const isTap = dist < 12 && dur < 600;

    const { w: lw, h: lh } = logicalSize(d);
    const lx = Math.round(g.x * lw), ly = Math.round(g.y * lh);
    const elx = Math.round(endRX * lw), ely = Math.round(endRY * lh);

    // iOS (and all non-Android per MobileViewer line 43 & 83) -> no touch input
    if (!isAndroidDev(d)) {
      if(State.variant==='A2') {
        toast('iOS 画面仅供预览，可从「应用」发送指令','eye');
        return;
      }
      const now = Date.now();
      if (now - lastNoTouchToast > 2600) {
        lastNoTouchToast = now;
        const tappedApp = g.targetEl && g.targetEl.dataset.appId;
        const bundle = tappedApp === 'demo' ? 'com.veil.demo' : tappedApp === 'settings' ? 'com.apple.Preferences' : (tappedApp ? `com.apple.${tappedApp}` : '');
        const r = scr.getBoundingClientRect();
        const bw = 290;
        openMenuAt(`<div style="padding:10px 11px 6px">
            <div class="row" style="gap:7px;font-weight:600;font-size:12.5px;margin-bottom:4px"><svg class="ic" style="color:var(--warn)"><use href="#i-info"/></svg>iOS 不支持触摸输入</div>
            <div class="muted" style="font-size:11.5px;line-height:1.45;margin-bottom:9px">公共捕获预览不支持向 iOS 发送触摸（mobile.noTouch）。可改用应用标识启动或打开链接。</div>
            ${bundle ? `<button class="btn sm primary block" onclick="closePopover();uiAction('${d.id}','launch','${bundle}')"><svg><use href="#i-play"/></svg>启动应用 · ${bundle}</button>` : ''}
          </div>`, Math.min(window.innerWidth - bw - 12, Math.max(60, r.left + (r.width - bw) / 2)), Math.min(window.innerHeight - 180, r.bottom - 132), bw, true);
      }
      return;
    }

    if (!canControl(d)) {
      if (d.agentThreadID) {
        toast('智能体正在控制此设备 — 点击「接管设备」后即可触摸操作', 'bot');
      } else {
        toast('当前为「仅观看」，接管后即可发送点击与滑动', 'eye');
      }
      return;
    }

    // Build exact MobileAction touch fields (MobileViewer.gesture)
    const [width,height]=framePixels(d);
    const pixel=(value,limit)=>Math.max(0, Math.min(limit-1,Math.round(value*limit)));
    const touch = {
      x: pixel(g.x,width), y: pixel(g.y,height),
      end_x: pixel(endRX,width), end_y: pixel(endRY,height),
      duration_ms: dur,
    };
    const op = isTap ? 'tap' : 'swipe';
    pushLog(op, d, touch, isTap ? `点击 (${touch.x}, ${touch.y})` : `滑动 (${touch.x},${touch.y})→(${touch.end_x},${touch.end_y})`);
    markActive(d);

    // Logical UI response inside the simulated phone
    let rerender = true;
    if (d.locked) {
      if (!isTap || isAndroidDev(d)) { d.locked = false; }
    } else if (g.targetEl && isTap) {
      const el = g.targetEl;
      if (el.dataset.ntNav) applyPhoneEffect(d, el.dataset.ntNav);
      else if (el.dataset.appId) openAppOnPhone(d, el.dataset.appId);
      else if (el.dataset.ntTap) runLocalTapAction(d, el.dataset.ntTap);
    } else if (!isTap && Math.abs(dy) > 30) {
      // swipe up on home -> unlock; swipe up on app -> home gesture
      if (dy < -30) { if (d.locked) d.locked = false; }
      else if (d.recentsOpen) d.recentsOpen = false;
    }
    if (rerender) {
      renderAll();
      requestAnimationFrame(() => {
        const fresh = document.querySelector(`.v2-stage .phone-screen[data-screen-dev="${d.id}"]`) || document.querySelector(`.phone-screen[data-screen-dev="${d.id}"]`);
        if (!(fresh instanceof HTMLElement)) return;
        const scaleX = fresh.offsetWidth / lw, scaleY = fresh.offsetHeight / lh;
        if (isTap) {
          const r = document.createElement('div');
          r.className = 'touch-ripple';
          r.style.left = (g.x * lw * scaleX) + 'px';
          r.style.top = (g.y * lh * scaleY) + 'px';
          fresh.appendChild(r);
          setTimeout(() => r.remove(), 520);
        } else {
          const x1 = g.x * lw * scaleX, y1 = g.y * lh * scaleY;
          const x2 = endRX * lw * scaleX, y2 = endRY * lh * scaleY;
          const line = document.createElement('div');
          line.className = 'touch-swipe-line';
          line.style.left = x1 + 'px'; line.style.top = y1 + 'px';
          line.style.width = Math.hypot(x2 - x1, y2 - y1) + 'px';
          line.style.transform = `rotate(${Math.atan2(y2 - y1, x2 - x1)}rad)`;
          fresh.appendChild(line);
          setTimeout(() => line.remove(), 620);
        }
      });
    }
  });
}

function openAppOnPhone(d, appId) {
  if (appId === 'demo') { d.app = 'demo'; d.badges['com.veil.demo'] = 0; }
  else if (appId === 'settings') d.app = 'settings';
  else if (appId === 'maps') d.app = 'maps';
  else if (appId === 'photos') d.app = 'photos';
  else if (appId === 'web' || appId === 'chrome') d.app = 'web';
  else { d.customBundle = appId; d.app = 'generic'; }
  d.recentsOpen = false;
}

function runLocalTapAction(d, act) {
  switch (act) {
    case 'increment': d.counter++; break;
    case 'toggleDark': uiActionNoRender(d, d.dark ? 'appearanceLight' : 'appearanceDark'); break;
    case 'toggleWifi': d.wifiOn = !d.wifiOn; break;
    case 'toggleData': d.dataOn = !d.dataOn; break;
    case 'toggleLocation': d.location = d.location ? null : '31.2304,121.4737'; break;
    case 'goHome': d.app = 'home'; break;
    case 'openDemo': d.app = 'demo'; d.badges['com.veil.demo'] = 0; break;
    case 'openSettings': d.app = 'settings'; break;
    case 'openweb': d.app = 'web'; break;
    case 'sendTestNotif': firePushOnPhone(d, 'Veil Demo', '本地通知测试：点击与交互正常 ✓'); break;
  }
}
function uiActionNoRender(d, op, arg = '') {
  pushLog(op, d, arg ? { argument: arg } : {});
  applyPhoneEffect(d, op, arg);
}

// ── Menus / Popovers ──────────────────────────────────
function closePopover() { State.popover = null; renderPopover(); }

function openMenuAt(itemsHTML, x, y, width = 224, panel = false) {
  State.popover = { type: panel ? 'panel' : 'menu', html: itemsHTML, x, y, width, panel };
  renderPopover();
}

function openMenuFromEvent(e, itemsHTML, width = 224) {
  e.stopPropagation();
  const r = (e.currentTarget || e.target).getBoundingClientRect();
  let x = r.left, y = r.bottom + 6;
  if (x + width > window.innerWidth - 12) x = window.innerWidth - width - 12;
  openMenuAt(itemsHTML, x, y, width);
  const menu=document.querySelector('#popover-root .menu');
  if(menu instanceof HTMLElement && menu.getBoundingClientRect().bottom > window.innerHeight-46){
    menu.style.top=Math.max(8,r.top-menu.offsetHeight-6)+'px';
  }
}

function renderPopover() {
  const root = document.getElementById('popover-root');
  if (!State.popover) { root.innerHTML = ''; return; }
  const p = State.popover;
  root.innerHTML = `<div style="position:fixed;inset:0;pointer-events:auto" onclick="if(event.target===this)closePopover()">
    <div class="${p.panel ? 'pop-panel' : 'menu'}" style="left:${Math.round(p.x)}px;top:${Math.round(p.y)}px;width:${p.width || 224}px;max-height:calc(100vh - 140px);overflow-y:auto">${p.html}</div>
  </div>`;
}

// ── Global close menus on outside click / Esc ─────────
function bindGlobalDismiss() {
  document.addEventListener('pointerdown', (e) => {
    if(!(e.target instanceof Element)) return;
    if (State.popover && !e.target.closest('#popover-root') && !e.target.closest('[data-menu-trigger]')) {
      closePopover();
    }
  }, true);

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      if (State.popover) { closePopover(); return; }
      if (State.modal) { State.modal = null; renderModal(); return; }
      if (State.aDrawerOpen) { State.aDrawerOpen = false; renderAll(); return; }
    }
    const tag = (document.activeElement && document.activeElement.tagName) || '';
    if (['INPUT', 'TEXTAREA', 'SELECT'].includes(tag) || (document.activeElement instanceof HTMLElement && document.activeElement.isContentEditable)) return;
    if (e.key === 'ArrowLeft') { e.preventDefault(); cycleVariant(-1); }
    if (e.key === 'ArrowRight') { e.preventDefault(); cycleVariant(1); }
  });

  document.getElementById('hidden-file-input').addEventListener('change', (e) => {
    if(!(e.target instanceof HTMLInputElement)) return;
    const f = e.target.files && e.target.files[0];
    if (!f || !State.fileTargetId) return;
    proposeFileForDevice(State.fileTargetId, f.name, f.size);
    e.target.value = '';
  });

  // Drag & drop onto phone stages (MobileViewer.dropDestination)
  document.addEventListener('dragover', (e) => {
    if(!(e.target instanceof Element)) return;
    const slot = e.target.closest('[data-drop-device]');
    if (slot) { e.preventDefault(); slot.classList.add('drop-over'); }
  });
  document.addEventListener('dragleave', (e) => {
    if(!(e.target instanceof Element)) return;
    const slot = e.target.closest('[data-drop-device]');
    if (slot) slot.classList.remove('drop-over');
  });
  document.addEventListener('drop', (e) => {
    if(!(e.target instanceof Element)) return;
    const slot = e.target.closest('[data-drop-device]');
    if (!slot) return;
    e.preventDefault();
    slot.classList.remove('drop-over');
    const devId = slot.getAttribute('data-drop-device');
    const d = devById(devId);
    if (!canControl(d)) { toast('需要先接管设备才能安装或导入文件', 'lock'); return; }
    const f = e.dataTransfer.files && e.dataTransfer.files[0];
    proposeFileForDevice(devId, f ? f.name : 'Demo.ipa', f ? f.size : 42000000);
  });

  window.addEventListener('resize', () => { fitPhones(); renderFloatingWindows(); if(State.variant==='A2') Studio.mount(); });
}

function chooseFileForDevice(deviceId) {
  const d = devById(deviceId);
  const inp = document.getElementById('hidden-file-input');
  if(!(inp instanceof HTMLInputElement)) return;
  if (!isAndroidDev(d) && d.kind !== 'simulator') inp.accept = '.app,.ipa';
  else if (d.kind === 'simulator') inp.accept = '.app,.ipa,image/*,video/*';
  else inp.accept = '.apk,image/*,video/*';
  State.fileTargetId = deviceId;
  inp.click();
}

function proposeFileForDevice(deviceId, filename, size) {
  const d = devById(deviceId);
  const ext = (filename.split('.').pop() || '').toLowerCase();
  if(State.variant==='A2'){
    const apps=isAndroidDev(d)?['apk']:['app','ipa'];
    const media=['jpg','jpeg','png','heic','mp4','mov','webp'];
    if(!apps.includes(ext) && (d.kind==='ios'||!media.includes(ext))) return toast('该设备不支持此文件类型','alert');
  }
  const canInstall = ['app', 'ipa', 'apk'].includes(ext);
  State.modal = { type: 'fileConfirm', deviceId, filename, size, ext, canInstall };
  renderModal();
}

// ── Floating NSPanel rendering & drag ─────────────────
function renderFloatingWindows() {
  const layer = document.getElementById('floating-layer');
  const detached = State.devices.filter(d => d.detached);
  layer.innerHTML = detached.map((d, idx) => {
    if(State.variant==='A2') return Studio.float(d);
    const pos = d.floatPos || { x: 800, y: 80 };
    const z = d.z || (260 + idx);
    return `<div class="float-win" data-float-win="${d.id}" style="left:${pos.x}px;top:${pos.y}px;z-index:${z};width:392px;height:660px">
      <div class="float-win-bar" data-float-drag="${d.id}">
        <div class="float-win-lights">
          <span class="tl r" style="width:11px;height:11px;cursor:pointer" title="关闭（放回检查器）" onclick="dockDevice('${d.id}')"></span>
          <span class="tl y" style="width:11px;height:11px"></span>
          <span class="tl g" style="width:11px;height:11px"></span>
        </div>
        <div class="ellipsis" style="font-weight:600;font-size:12.5px;margin-left:4px">${esc(d.name)}</div>
        <div class="muted small ellipsis">${esc(d.version)}</div>
        <div class="grow"></div>
        <button class="icon-btn sm" title="放回检查器" onclick="dockDevice('${d.id}')"><svg><use href="#i-panel-right"/></svg></button>
      </div>
      <div class="float-win-body" data-float-body="${d.id}">${viewerInnerHTML(d, { inFloat: true })}</div>
    </div>`;
  }).join('');
  fitPhones(layer);

  // Drag handling
  layer.querySelectorAll('[data-float-drag]').forEach(bar => {
    if(!(bar instanceof HTMLElement)) return;
    bar.addEventListener('pointerdown', (e) => {
      if(!(e.target instanceof Element)) return;
      if (e.target.closest('button') || e.target.closest('.tl.r')) return;
      const id = bar.dataset.floatDrag;
      const d = devById(id);
      const win = bar.closest('.float-win');
      if(!(win instanceof HTMLElement)) return;
      const startX = e.clientX - d.floatPos.x, startY = e.clientY - d.floatPos.y;
      d.z = ++State.floatZ;
      win.style.zIndex = d.z;
      const move = (ev) => {
        d.floatPos.x = Math.max(-200, Math.min(window.innerWidth - 120, ev.clientX - startX));
        d.floatPos.y = Math.max(0, Math.min(window.innerHeight - 90, ev.clientY - startY));
        win.style.left = d.floatPos.x + 'px';
        win.style.top = d.floatPos.y + 'px';
      };
      const up = () => { window.removeEventListener('pointermove', move); window.removeEventListener('pointerup', up); };
      window.addEventListener('pointermove', move);
      window.addEventListener('pointerup', up);
    });
  });
}

// Shared core viewer body (screen + minimal status + Android keys), used inside floating windows and reusable by variants
function viewerInnerHTML(d, opts = {}) {
  return `<div class="fviewer" data-drop-device="${d.id}" style="display:flex;flex-direction:column;height:100%;min-height:0;padding:8px 10px;gap:6px">
    ${controlBannerHTML(d, true)}
    <div class="grow" style="min-height:0;position:relative" data-drop-device="${d.id}">
      ${phoneSlotHTML(d, { style: 'width:100%;height:100%', bezelButtons: true })}
      ${d.volume !== undefined ? volumeHUDHTML(d) : ''}
      ${d.typedOverlay ? typedOverlayHTML(d) : ''}
    </div>
    ${d.detached ? `<div class="row" style="justify-content:center"><span class="pill blue">${esc(deviceControlStatusText(d))}</span></div>` : ''}
    ${androidHardwareBarHTML(d)}
  </div>`;
}

function deviceControlStatusText(d) {
  if (d.previewFailed) return '无法预览';
  if (d.agentThreadID) return '智能体控制中';
  if (!isAndroidDev(d)) return '不支持触摸 · 仅画面';
  if (d.controller) return '由你控制';
  return '仅观看';
}

function volumeHUDHTML(d) {
  const pct = Math.round((d.volume / 16) * 100);
  return `<div style="position:absolute;left:14px;top:50%;transform:translateY(-50%);width:34px;height:132px;border-radius:17px;background:rgba(20,20,24,.82);backdrop-filter:blur(12px);display:flex;flex-direction:column;align-items:center;justify-content:flex-end;padding:5px;z-index:30;pointer-events:none">
    <div style="width:24px;height:${Math.max(6, (pct / 100) * 96)}px;border-radius:12px;background:#fff;transition:height .15s"></div>
    <svg style="width:14px;height:14px;color:#fff;margin:3px 0"><use href="#i-volume-up"/></svg>
  </div>`;
}

function typedOverlayHTML(d) {
  return `<div style="position:absolute;bottom:18px;left:50%;transform:translateX(-50%);max-width:90%;background:rgba(28,28,34,.9);backdrop-filter:blur(12px);color:#fff;font-size:11.5px;padding:6px 12px;border-radius:999px;z-index:35;pointer-events:none;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">${esc(d.typedOverlay)}</div>`;
}

function controlBannerHTML(d, compact = false) {
  if (d.previewFailed) {
    return `<div class="banner red row" style="padding:8px 11px;justify-content:space-between">
      <span>无法预览 · 请检查设备连接，解锁屏幕后重试。</span>
      <div class="row" style="gap:6px">
        <button class="btn sm" onclick="retryPreview('${d.id}')">重试</button>
        <button class="btn sm primary" onclick="takeoverDevice('${d.id}')">接管设备</button>
      </div>
    </div>`;
  }
  if (d.agentThreadID) {
    return `<div class="banner blue row" style="padding:${compact ? '7px 10px' : '9px 12px'};justify-content:space-between;gap:8px">
      <div class="row" style="gap:7px;min-width:0">
        <svg class="ic" style="color:var(--purple);flex-shrink:0"><use href="#i-bot"/></svg>
        <span class="ellipsis"><strong>${esc(d.agentName || '智能体')}</strong> 正在控制此设备</span>
      </div>
      <button class="btn sm primary" onclick="takeoverDevice('${d.id}')"><svg><use href="#i-hand"/></svg>接管设备</button>
    </div>`;
  }
  if (d.grantedUntil > Date.now()) {
    const mins = Math.max(1, Math.ceil((d.grantedUntil - Date.now()) / 60000));
    return `<div class="banner blue row" style="padding:7px 11px;justify-content:space-between">
      <span class="row" style="gap:6px"><svg class="ic" style="color:var(--accent-bright)"><use href="#i-shield"/></svg><span>已授权当前线程智能体 · 剩余 ${mins} 分钟</span></span>
      <button class="btn sm ghost" onclick="State.devices.find(x=>x.id==='${d.id}').grantedUntil=0;renderAll()">撤销</button>
    </div>`;
  }
  return '';
}

function androidHardwareBarHTML(d, extraClass = '') {
  if (!isAndroidDev(d)) return '';
  const dis = canControl(d) ? '' : 'disabled';
  return `<div class="hw-bar ${extraClass}">
    <button class="hw-btn" ${dis} onclick="uiAction('${d.id}','back')" title="返回 (mobile.back)"><svg><use href="#i-back"/></svg><span>返回</span></button>
    <button class="hw-btn" ${dis} onclick="uiAction('${d.id}','home')" title="主屏幕 (mobile.home)"><svg><use href="#i-circle"/></svg><span>主屏幕</span></button>
    <button class="hw-btn" ${dis} onclick="uiAction('${d.id}','recents')" title="最近任务 (mobile.recents)"><svg><use href="#i-rows"/></svg><span>最近任务</span></button>
    <button class="hw-btn" ${dis} data-menu-trigger onclick="openHardwareKeyMenu(event,'${d.id}')" title="硬件按键"><svg><use href="#i-more"/></svg></button>
  </div>`;
}

function openHardwareKeyMenu(e, devId) {
  openMenuFromEvent(e, `
    <div class="menu-head">硬件按键 (hardware_key)</div>
    <button class="menu-item" onclick="closePopover();uiAction('${devId}','hardwareKey','power')">${iconSvg('power')}电源键</button>
    <button class="menu-item" onclick="closePopover();uiAction('${devId}','hardwareKey','volumeUp')">${iconSvg('volume-up')}音量 +</button>
    <button class="menu-item" onclick="closePopover();uiAction('${devId}','hardwareKey','volumeDown')">${iconSvg('volume-down')}音量 -</button>
    <button class="menu-item" onclick="closePopover();uiAction('${devId}','hardwareKey','enter')">${iconSvg('keyboard')}回车</button>
  `, 196);
}

function retryPreview(id) {
  const d = devById(id);
  d.previewFailed = false;
  renderAll();
  toast('已重新连接画面预览', 'refresh');
}

function updateChatThumb() {
  const el = document.getElementById('chat-thumb');
  if (!State.devices.length) return;
  if (!el) return;
  const d = devById('sim-18pro') || State.devices[0];
  el.style.pointerEvents = 'none';
  el.innerHTML = `<div style="position:relative;width:62px;height:128px;overflow:hidden">${phoneSlotHTML(d, { style: 'width:62px;height:128px', maxScale: 1 })}</div>`;
  requestAnimationFrame(() => {
    const slot = el.querySelector('[data-phone-slot]');
    if (!slot) return;
    const bezel = slot.querySelector(':scope > .device-bezel');
    if (!(bezel instanceof HTMLElement)) return;
    const nat = phoneOuterNatural(d);
    const s = Math.min(62 / nat.w, 128 / nat.h);
    bezel.style.position = 'absolute'; bezel.style.left = '50%'; bezel.style.top = '50%';
    bezel.style.transform = `translate(-50%, -50%) scale(${s})`;
  });
}
