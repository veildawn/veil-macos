// Modals, sheets, annotation canvas editor, screenshot capture, prototype state/scenario drawers

const SimTool = {
  op: 'fontSize', size: 'normal', orientation: 'free', network: 'wifiOn',
  coordinates: '', bundle: 'com.veil.demo', service: 'location', permission: 'reset',
  payload: '{"aps":{"badge":1,"alert":{"title":"Veil 测试","body":"来自模拟器工具的推送"}}}',
  error: '',
};

function simToolOpsFor(d) {
  const ops = [{ v: 'fontSize', label: '文字大小' }];
  if (d.kind === 'simulator') {
    ops.push({ v: 'setLocation', label: '模拟定位' }, { v: 'clearLocation', label: '清除模拟定位' });
    if (d.owned) ops.push({ v: 'testPush', label: '发送测试推送' }, { v: 'appPermission', label: '应用权限' });
  } else if (d.kind === 'emulator') {
    ops.push({ v: 'rotation', label: '旋转屏幕' }, { v: 'network', label: '网络模拟' });
  }
  return ops;
}

function openSimTools(devId) {
  const d = devById(devId);
  SimTool.op = 'fontSize';
  SimTool.size = d.fontSize || 'normal';
  SimTool.error = '';
  State.selectedId = devId;
  if (!simToolOpsFor(d).some(o => o.v === SimTool.op)) SimTool.op = simToolOpsFor(d)[0].v;
  State.modal = { type: 'simTools', deviceId: devId };
  renderAll();
}

function simToolArg() {
  switch (SimTool.op) {
    case 'fontSize': return SimTool.size;
    case 'rotation': return SimTool.orientation;
    case 'network': return SimTool.network;
    case 'setLocation': return SimTool.coordinates.trim();
    case 'testPush': return SimTool.payload;
    case 'appPermission': return SimTool.permission;
    default: return '';
  }
}

function simToolValid(d) {
  const arg = simToolArg();
  const bundle = SimTool.bundle.trim();
  const bundleRequired = SimTool.op === 'appPermission' || SimTool.op === 'testPush';
  if (bundleRequired && !bundle.includes('.')) return { ok: false, msg: '请填写有效的应用标识符（需包含 “.”，例如 com.veil.demo）' };
  if (SimTool.op === 'testPush') {
    if (new Blob([SimTool.payload]).size > 4096) return { ok: false, msg: '推送 JSON 不能超过 4 KB' };
    try {
      const root = JSON.parse(SimTool.payload);
      if (!root || typeof root !== 'object' || !root.aps || typeof root.aps !== 'object' || Array.isArray(root.aps)) return { ok: false, msg: 'JSON 必须包含 aps 字典' };
      if (root['Simulator Target Bundle'] != null) return { ok: false, msg: '请移除 Simulator Target Bundle，改用上方应用标识符' };
    } catch (e) { return { ok: false, msg: 'JSON 格式无效，请检查引号与括号' }; }
  }
  if (SimTool.op === 'setLocation') {
    const m = arg.match(/^(-?\d+(\.\d+)?)\s*,\s*(-?\d+(\.\d+)?)$/);
    if (!m) return { ok: false, msg: '坐标格式应为：纬度,经度（例如 25.04,121.56）' };
    const lat = Number(m[1]), lng = Number(m[3]);
    if (Math.abs(lat) > 90 || Math.abs(lng) > 180) return { ok: false, msg: '纬度需在 -90~90，经度需在 -180~180 之间' };
  }
  if (SimTool.op !== 'clearLocation' && !arg) return { ok: false, msg: '参数不能为空' };
  return { ok: true, msg: '' };
}

function simToolsBodyHTML(d) {
  const ops = simToolOpsFor(d);
  if (!ops.some(o => o.v === SimTool.op)) SimTool.op = ops[0].v;
  const bundleRequired = SimTool.op === 'appPermission' || SimTool.op === 'testPush';
  let fields = '';
  switch (SimTool.op) {
    case 'fontSize':
      fields = `<div class="form-row col"><span class="form-label">文字大小</span>
        <div class="seg">${[['small', '小'], ['normal', '默认'], ['large', '大'], ['accessibility', '辅助功能大字']].map(([v, l]) => `<button class="${SimTool.size === v ? 'active' : ''}" onclick="SimTool.size='${v}';renderModal()">${l}</button>`).join('')}</div></div>`;
      break;
    case 'rotation':
      fields = `<div class="form-row col"><span class="form-label">屏幕旋转方向</span>
        <div class="seg">${[['free', '自动'], ['0', '0°'], ['1', '90°'], ['2', '180°'], ['3', '270°']].map(([v, l]) => `<button class="${SimTool.orientation === v ? 'active' : ''}" onclick="SimTool.orientation='${v}';renderModal()">${l}</button>`).join('')}</div></div>`;
      break;
    case 'network':
      fields = `<div class="form-row col"><span class="form-label">网络状态</span>
        <div class="seg">${[['wifiOn', 'Wi-Fi 开'], ['wifiOff', 'Wi-Fi 关'], ['dataOn', '蜂窝数据开'], ['dataOff', '蜂窝数据关']].map(([v, l]) => `<button class="${SimTool.network === v ? 'active' : ''}" onclick="SimTool.network='${v}';renderModal()">${l}</button>`).join('')}</div></div>`;
      break;
    case 'setLocation':
      fields = `<div class="form-row col"><span class="form-label">模拟坐标（纬度,经度）</span>
        <input class="inp mono" data-focus-key="sim-coords" placeholder="纬度，经度" value="${esc(SimTool.coordinates)}" oninput="SimTool.coordinates=this.value;refreshSimToolValidity('${d.id}')">
        <span class="muted small">使用十进制度数和英文逗号，例如 25.04,121.56</span>
        <div class="row" style="gap:6px;flex-wrap:wrap">
          <button class="pill" style="cursor:pointer" onclick="SimTool.coordinates='25.04,121.56';renderModal()">台北 25.04, 121.56</button>
          <button class="pill" style="cursor:pointer" onclick="SimTool.coordinates='31.2304,121.4737';renderModal()">上海 31.23, 121.47</button>
          <button class="pill" style="cursor:pointer" onclick="SimTool.coordinates='37.3349,-122.0090';renderModal()">Apple Park</button>
        </div>
      </div>`;
      break;
    case 'testPush':
      fields = `<div class="form-row col"><span class="form-label">通知 JSON 负载（含 aps 字典，≤ 4 KB）</span>
        <textarea class="inp" data-focus-key="sim-payload" style="min-height:112px" oninput="SimTool.payload=this.value;refreshSimToolValidity('${d.id}')">${esc(SimTool.payload)}</textarea>
        <span class="muted small">请填写含有 aps 字典的 JSON 对象，最多 4 KB。用应用标识指定接收方。</span>
      </div>`;
      break;
    case 'appPermission':
      fields = `
        <div class="form-row"><span class="form-label">权限服务</span>
          <select class="inp" style="width:210px" onchange="SimTool.service=this.value">${Object.entries(PERM_LABEL).map(([k, l]) => `<option value="${k}" ${SimTool.service === k ? 'selected' : ''}>${l}</option>`).join('')}</select>
        </div>
        <div class="form-row col"><span class="form-label">访问权限</span>
          <div class="seg">${[['reset', '下次询问'], ['grant', '允许'], ['revoke', '拒绝']].map(([v, l]) => `<button class="${SimTool.permission === v ? 'active' : ''}" onclick="SimTool.permission='${v}';renderModal()">${l}</button>`).join('')}</div>
        </div>
        <div class="banner amber small">修改权限可能导致模拟器退出该应用。请先保存工作。</div>`;
      break;
    case 'clearLocation':
      fields = `<div class="banner blue small">将清除这台模拟器上的模拟定位，恢复为系统默认位置。</div>`;
      break;
  }
  const valid = simToolValid(d);
  return `
    <div class="row" style="align-items:flex-start;gap:14px">
      <div style="width:138px;flex-shrink:0;display:flex;flex-direction:column;gap:3px">
        ${ops.map(o => `<button class="btn ghost" style="justify-content:flex-start;background:${SimTool.op === o.v ? 'var(--accent-soft)' : 'transparent'};color:${SimTool.op === o.v ? 'var(--accent-bright)' : 'var(--text-2)'}" onclick="SimTool.op='${o.v}';SimTool.error='';renderModal()">${o.label}</button>`).join('')}
        <div class="muted small" style="padding:8px 10px 0;line-height:1.45">个人本地操作，不会授予智能体（DEV-03/05）。</div>
      </div>
      <div class="grow form-group" style="min-height:250px">
        ${bundleRequired ? `<div class="form-row"><span class="form-label">应用标识</span><input class="inp mono" style="width:210px" data-focus-key="sim-bundle" value="${esc(SimTool.bundle)}" oninput="SimTool.bundle=this.value;refreshSimToolValidity('${d.id}')"></div>` : ''}
        ${fields}
        <div id="sim-tool-err" class="small danger" style="min-height:18px">${esc(valid.ok ? '' : (SimTool.error || ''))}</div>
      </div>
    </div>`;
}

function refreshSimToolValidity() {
  const d = devById(State.modal.deviceId);
  const v = simToolValid(d);
  const btn = document.getElementById('sim-tool-apply');
  if (btn instanceof HTMLButtonElement) btn.disabled = !v.ok || !canControl(d);
  const err = document.getElementById('sim-tool-err');
  if (err) err.textContent = (!v.ok && (SimTool.coordinates || SimTool.bundle)) ? v.msg : (SimTool.error || '');
}

function applySimToolsFixed(devId) {
  const d = devById(devId);
  const v = simToolValid(d);
  if (!v.ok) { SimTool.error = v.msg; renderModal(); return; }
  if (!canControl(d)) { toast('请先获得设备控制权', 'lock'); return; }
  const extra = {};
  if (SimTool.op === 'appPermission' || SimTool.op === 'testPush') { extra.bundleID = SimTool.bundle.trim(); extra.bundle_id = extra.bundleID; }
  if (SimTool.op === 'appPermission') { extra.permissionService = SimTool.service; extra.permission_service = extra.permissionService; }
  pushLog(SimTool.op, d, { argument: simToolArg() || undefined, ...extra });
  applyPhoneEffect(d, SimTool.op, simToolArg(), extra);
  State.modal = null;
  renderAll();
  const friendly = { fontSize: '文字大小', setLocation: '模拟定位', clearLocation: '清除模拟定位', rotation: '屏幕旋转', network: '网络模拟', testPush: '测试推送', appPermission: '应用权限' }[SimTool.op];
  toast(`已应用「${friendly}」`, 'check');
}

// ── Port reverse mapping modal ────────────────────────
function openPortsModal(devId) {
  State.modal = { type: 'ports', deviceId: devId, newPort: '' };
  renderModal();
}

// ── Screenshot rendering to PNG canvas ────────────────
function drawRoundRect(ctx, x, y, w, h, r) {
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.arcTo(x + w, y, x + w, y + h, r);
  ctx.arcTo(x + w, y + h, x, y + h, r);
  ctx.arcTo(x, y + h, x, y, r);
  ctx.arcTo(x, y, x + w, y, r);
  ctx.closePath();
}

function renderDeviceToCanvas(d, scale = 2) {
  const { w, h } = logicalSize(d);
  const c = document.createElement('canvas');
  c.width = w * scale; c.height = h * scale;
  const ctx = c.getContext('2d');
  ctx.scale(scale, scale);
  ctx.save();
  drawRoundRect(ctx, 0, 0, w, h, isAndroidDev(d) ? 30 : 42);
  ctx.clip();

  const g = ctx.createLinearGradient(0, 0, w, h);
  if (isAndroidDev(d)) { g.addColorStop(0, d.dark ? '#162836' : '#b8e3dc'); g.addColorStop(0.55, d.dark ? '#1f3c52' : '#d6e8ff'); g.addColorStop(1, d.dark ? '#2d6f6a' : '#8ad5c8'); }
  else { g.addColorStop(0, d.dark ? '#3d348b' : '#8ec5ff'); g.addColorStop(0.5, d.dark ? '#8f3f74' : '#f1dcff'); g.addColorStop(1, d.dark ? '#155e68' : '#7be0d3'); }
  ctx.fillStyle = g;
  ctx.fillRect(0, 0, w, h);

  const now = new Date();
  const timeStr = `${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}`;
  ctx.fillStyle = '#fff';
  ctx.font = '600 15px -apple-system, sans-serif';
  ctx.fillText(timeStr, 30, 35);
  if (!isAndroidDev(d)) { ctx.fillStyle = '#000'; drawRoundRect(ctx, w / 2 - 61, 11, 122, 35, 18); ctx.fill(); }
  ctx.fillStyle = 'rgba(255,255,255,.92)';
  drawRoundRect(ctx, w - 50, 24, 24, 11, 3); ctx.fill();

  if (d.locked) {
    ctx.fillStyle = '#fff'; ctx.textAlign = 'center';
    ctx.font = '300 88px -apple-system, sans-serif';
    ctx.fillText(timeStr, w / 2, 200);
    ctx.font = '500 19px -apple-system, sans-serif';
    ctx.fillText('12月26日 星期六', w / 2, 150);
    ctx.textAlign = 'left';
  } else if (d.app === 'demo') {
    ctx.fillStyle = d.dark ? '#111' : '#f2f2f7';
    ctx.fillRect(0, 0, w, h);
    ctx.fillStyle = d.dark ? '#f2f2f7' : '#1c1c1e';
    ctx.font = '700 26px -apple-system, sans-serif';
    ctx.fillText('Veil Demo', 22, 98);
    const hg = ctx.createLinearGradient(22, 120, w - 22, 260);
    hg.addColorStop(0, '#2c67c5'); hg.addColorStop(1, '#7a4fd0');
    ctx.fillStyle = hg; drawRoundRect(ctx, 20, 118, w - 40, 150, 20); ctx.fill();
    ctx.fillStyle = '#fff'; ctx.font = '700 54px -apple-system, sans-serif';
    ctx.fillText(String(d.counter), 40, 222);
    const labels = [['网络连接', d.wifiOn ? 'Wi-Fi' : (d.dataOn ? '蜂窝数据' : '已断网')], ['当前位置', d.location || '未模拟定位'], ['深色外观', d.dark ? '开启' : '关闭']];
    labels.forEach(([k, v], i) => {
      const y = 292 + i * 62;
      ctx.fillStyle = d.dark ? '#1c1c1e' : '#fff'; drawRoundRect(ctx, 20, y, w - 40, 52, 12); ctx.fill();
      ctx.fillStyle = d.dark ? '#f2f2f7' : '#1c1c1e'; ctx.font = '500 15px -apple-system, sans-serif'; ctx.fillText(k, 34, y + 33);
      ctx.fillStyle = '#8e8e93'; ctx.font = '400 13px -apple-system, sans-serif'; ctx.textAlign = 'right'; ctx.fillText(v, w - 34, y + 33); ctx.textAlign = 'left';
    });
  } else if (d.app === 'home') {
    ctx.fillStyle = 'rgba(255,255,255,.18)';
    drawRoundRect(ctx, 22, 66, w - 44, 132, 22); ctx.fill();
    ctx.fillStyle = '#fff'; ctx.font = '300 40px -apple-system, sans-serif'; ctx.fillText('22°', 38, 136);
    ctx.font = '500 12px -apple-system, sans-serif'; ctx.fillText('上海市 · 晴', 38, 162);
    const items = isAndroidDev(d) ? ANDROID_APPS : [...IOS_APPS, ...IOS_DOCK];
    items.slice(0, 16).forEach((a, idx) => {
      const col = idx % 4, row = Math.floor(idx / 4);
      const x = 28 + col * ((w - 56) / 4), y = 228 + row * 104;
      const ig = ctx.createLinearGradient(x, y, x + 58, y + 58);
      ig.addColorStop(0, '#4f8ef7'); ig.addColorStop(1, '#7a4fd0');
      ctx.fillStyle = ig; drawRoundRect(ctx, x, y, 58, 58, 14); ctx.fill();
      ctx.fillStyle = '#fff'; ctx.font = '600 13px -apple-system, sans-serif'; ctx.textAlign = 'center';
      ctx.fillText(a.name.slice(0, 4), x + 29, y + 35);
      ctx.font = '400 10.5px -apple-system, sans-serif'; ctx.fillText(a.name.slice(0, 5), x + 29, y + 76);
      ctx.textAlign = 'left';
    });
    ctx.fillStyle = 'rgba(255,255,255,.22)'; drawRoundRect(ctx, 14, h - 108, w - 28, 86, 26); ctx.fill();
  } else {
    ctx.fillStyle = d.dark ? '#000' : '#f2f2f7'; ctx.fillRect(0, 0, w, h);
    ctx.fillStyle = d.dark ? '#f2f2f7' : '#1c1c1e'; ctx.font = '700 28px -apple-system, sans-serif';
    const title = { settings: '设置', web: '浏览器', maps: '地图', photos: '照片' }[d.app] || d.app;
    ctx.fillText(title, 24, 104);
    if (d.app === 'web') {
      ctx.font = '400 13px -apple-system, sans-serif'; ctx.fillStyle = '#5aa9ff'; ctx.fillText(d.url || '', 24, 136);
    }
    for (let i = 0; i < 6; i++) {
      ctx.fillStyle = d.dark ? '#1c1c1e' : '#fff'; drawRoundRect(ctx, 18, 156 + i * 64, w - 36, 52, 12); ctx.fill();
    }
  }
  ctx.fillStyle = 'rgba(255,255,255,.85)';
  drawRoundRect(ctx, w / 2 - 65, h - 14, 130, 5, 2.5); ctx.fill();
  ctx.restore();
  return c;
}

function downloadCanvas(c, filename) {
  const a = document.createElement('a');
  a.download = filename;
  a.href = c.toDataURL('image/png');
  document.body.appendChild(a);
  a.click();
  a.remove();
}

function saveScreenshot(devId) {
  if(needsConsent(devById(devId))) return openDevice(devId);
  const d = devById(devId);
  const c = renderDeviceToCanvas(d, 2);
  downloadCanvas(c, `${d.name} ${new Date().toISOString().slice(0, 19).replace(/[:T]/g, '-')}.png`);
  toast(`已保存截图：${d.name}.png`, 'camera');
}

// ── Annotate modal ────────────────────────────────────
const Annot = { tool: 'pen', color: '#ff3b30', lines: [], drawing: false, current: null, text: '注意这里', img: null };

function openAnnotate(devId) {
  if(needsConsent(devById(devId))) return openDevice(devId);
  const d = devById(devId);
  Annot.lines = [];
  Annot.tool = 'pen';
  const c = renderDeviceToCanvas(d, 1.6);
  Annot.img = c;
  State.modal = { type: 'annotate', deviceId: devId };
  renderModal();
  requestAnimationFrame(() => redrawAnnotate());
}

function redrawAnnotate(exporting=false) {
  const cv = /** @type {HTMLCanvasElement} */ (document.getElementById('annot-canvas'));
  if (!cv || !Annot.img) return;
  const ctx = cv.getContext('2d');
  ctx.clearRect(0, 0, cv.width, cv.height);
  ctx.drawImage(Annot.img, 0, 0, cv.width, cv.height);
  const drawStroke = (s) => {
    ctx.strokeStyle = s.color; ctx.fillStyle = s.color;
    ctx.lineWidth = s.width || 3.2; ctx.lineCap = 'round'; ctx.lineJoin = 'round';
    if (s.tool === 'pen') {
      if (!s.pts.length) return;
      ctx.beginPath(); ctx.moveTo(s.pts[0][0], s.pts[0][1]);
      s.pts.forEach(p => ctx.lineTo(p[0], p[1]));
      ctx.stroke();
    } else if (s.tool === 'rect' && s.pts.length >= 2) {
      const [x1, y1] = s.pts[0], [x2, y2] = s.pts[s.pts.length - 1];
      ctx.strokeRect(Math.min(x1, x2), Math.min(y1, y2), Math.abs(x2 - x1), Math.abs(y2 - y1));
    } else if (s.tool === 'arrow' && s.pts.length >= 2) {
      const [x1, y1] = s.pts[0], [x2, y2] = s.pts[s.pts.length - 1];
      const ang = Math.atan2(y2 - y1, x2 - x1);
      ctx.beginPath(); ctx.moveTo(x1, y1); ctx.lineTo(x2, y2); ctx.stroke();
      ctx.beginPath();
      ctx.moveTo(x2, y2); ctx.lineTo(x2 - 13 * Math.cos(ang - .45), y2 - 13 * Math.sin(ang - .45));
      ctx.moveTo(x2, y2); ctx.lineTo(x2 - 13 * Math.cos(ang + .45), y2 - 13 * Math.sin(ang + .45));
      ctx.stroke();
    } else if (s.tool === 'text' && s.pts.length) {
      ctx.font = Capture.id?'700 48px sans-serif':'700 18px -apple-system, "PingFang SC", sans-serif';
      ctx.fillText(s.text || '批注', s.pts[0][0], s.pts[0][1]);
    }
  };
  Annot.lines.forEach(drawStroke);
  if (Annot.current) drawStroke(Annot.current);
  if(Capture.id && !exporting){
    const crop=Annot.current?.tool==='crop'?Annot.current:Annot.lines.findLast(s=>s.tool==='crop');
    if(crop){
      const [x,y,w,h]=Capture.crop(crop);
      ctx.beginPath();ctx.rect(0,0,cv.width,cv.height);ctx.rect(x,y,w,h);
      ctx.fillStyle='#0009';ctx.fill('evenodd');
      ctx.strokeStyle='#fff';ctx.lineWidth=4;ctx.strokeRect(x,y,w,h);
    }
  }
}

function bindAnnotateCanvas() {
  const cv = /** @type {HTMLCanvasElement} */ (document.getElementById('annot-canvas'));
  if (!cv || cv.dataset.bound) return;
  cv.dataset.bound = "1";
  const pos = (e) => {
    const r = cv.getBoundingClientRect();
    return [(e.clientX - r.left) * (cv.width / r.width), (e.clientY - r.top) * (cv.height / r.height)];
  };
  cv.addEventListener('pointerdown', (e) => {
    e.preventDefault();
    cv.setPointerCapture(e.pointerId);
    const p = pos(e);
    if (Annot.tool === 'text') {
      Annot.lines.push({ tool: 'text', color: Annot.color, text: Annot.text || '批注', pts: [p] });
      redrawAnnotate();
      return;
    }
    Annot.drawing = true;
    Annot.current = { tool: Annot.tool, color: Annot.color, width: Capture.id ? 8 : 3.4, pts: [p] };
  });
  cv.addEventListener('pointermove', (e) => {
    if (!Annot.drawing || !Annot.current) return;
    Annot.current.pts.push(pos(e));
    redrawAnnotate();
  });
  const end = () => {
    if (Annot.drawing && Annot.current) Annot.lines.push(Annot.current);
    Annot.drawing = false; Annot.current = null;
    redrawAnnotate();
  };
  cv.addEventListener('pointerup', end);
  cv.addEventListener('pointercancel', end);
}

// ── Modal root renderer ───────────────────────────────
function renderModal() {
  const root = document.getElementById('modal-root');
  if (!State.modal) { root.innerHTML = ''; return; }
  const m = State.modal;
  const d = m.deviceId ? devById(m.deviceId) : null;
  const closeAttr = `onclick="State.modal=null;renderModal()"`;
  let inner = '';

  if (m.type === 'simTools' && d) {
    const valid = simToolValid(d);
    inner = `<div class="sheet" style="width:540px" onclick="event.stopPropagation()">
      <div class="sheet-head"><div><div class="sheet-title">模拟器工具</div><div class="muted small" style="margin-top:2px">${esc(d.name)} · ${esc(d.version)}</div></div><div class="grow"></div><button class="icon-btn sm" ${closeAttr}><svg><use href="#i-x"/></svg></button></div>
      <div class="sheet-body">${simToolsBodyHTML(d)}</div>
      <div class="sheet-foot">
        <button class="btn" ${closeAttr}>取消</button>
        <button class="btn primary" id="sim-tool-apply" ${valid.ok && canControl(d) ? '' : 'disabled'} onclick="applySimToolsFixed('${d.id}')">应用到模拟器</button>
      </div>
    </div>`;
  } else if (m.type === 'grant' && d) {
    const phys = !isSimulatedDev(d);
    inner = `<div class="sheet" style="width:430px" onclick="event.stopPropagation()">
      <div class="sheet-head"><div class="sheet-title">将${phys ? '真机临时' : '模拟器'}交给当前线程</div><div class="grow"></div><button class="icon-btn sm" ${closeAttr}><svg><use href="#i-x"/></svg></button></div>
      <div class="sheet-body">
        <div class="banner ${phys ? 'amber' : 'blue'}" style="line-height:1.6">
          ${phys ? '真机可能包含个人数据。隐藏预览不会撤销授权。请仅在信任当前任务时临时授予智能体控制权限；应用安装与系统设置修改仍将对智能体拦截。' : '15 分钟内，此线程选中的智能体可以查看画面、启动应用并使用受支持的输入，即使隐藏预览也会继续生效。输入私人信息前请先接管。此授权不适用于真机。'}
        </div>
        <div class="form-group small text-2">
          <div class="row" style="justify-content:space-between"><span>授权时长</span><strong class="text-2">15 分钟（到期自动收回）</strong></div>
          <div class="row" style="justify-content:space-between"><span>目标设备</span><strong class="text-2">${esc(d.name)}</strong></div>
          <div class="row" style="justify-content:space-between"><span>生效范围</span><strong class="text-2">仅当前线程「支付页 UI 走查…」</strong></div>
        </div>
      </div>
      <div class="sheet-foot"><button class="btn" ${closeAttr}>取消</button><button class="btn primary" onclick="confirmGrant('${d.id}')">${phys ? '我已了解风险，临时授权' : '授权 15 分钟'}</button></div>
    </div>`;
  } else if (m.type === 'privacy' && d) {
    inner = `<div class="sheet" style="width:420px" onclick="event.stopPropagation()">
      <div class="sheet-head"><div class="sheet-title">显示这台真机的画面？</div><div class="grow"></div><button class="icon-btn sm" ${closeAttr}><svg><use href="#i-x"/></svg></button></div>
      <div class="sheet-body">
        <div class="row" style="gap:10px;padding:10px;border-radius:10px;background:var(--sidebar)">${kindIconHTML(d, 24)}<div><div style="font-weight:600">${esc(d.name)}</div><div class="muted small">${esc(d.version)} · 通过 USB / Wi-Fi 连接</div></div></div>
        <p class="small text-2" style="line-height:1.6">当前窗口可能显示个人信息。Veil 不会把设备预览分享给智能体。</p>
      </div>
      <div class="sheet-foot"><button class="btn" ${closeAttr}>取消</button><button class="btn primary" onclick="State.modal=null;devById('${d.id}').privacyOk=true;enterViewer(devById('${d.id}'))">查看画面</button></div>
    </div>`;
  } else if (m.type === 'fileConfirm' && d) {
    inner = `<div class="sheet" style="width:420px" onclick="event.stopPropagation()">
      <div class="sheet-head"><div class="sheet-title">将文件发送到设备？</div><div class="grow"></div><button class="icon-btn sm" ${closeAttr}><svg><use href="#i-x"/></svg></button></div>
      <div class="sheet-body">
        <div class="row" style="gap:10px;padding:11px;border-radius:10px;background:var(--sidebar)">
          <svg style="width:28px;height:28px;color:var(--accent-bright)"><use href="#i-file"/></svg>
          <div class="grow"><div style="font-weight:600;word-break:break-all">${esc(m.filename)}</div><div class="muted small num">${m.size ? (m.size / 1e6).toFixed(1) + ' MB · ' : ''}发送至 ${esc(d.name)}</div></div>
        </div>
        <p class="muted small">支持拖放 .app / .ipa / .apk 直接安装，或将图片、视频导入设备相册。</p>
      </div>
      <div class="sheet-foot">
        <button class="btn" ${closeAttr}>取消</button>
        ${m.canInstall ? `<button class="btn primary" onclick="confirmImport('install')">安装应用</button>` : ''}
        ${(!m.canInstall && (d.kind === 'simulator' || d.kind === 'emulator' || d.kind === 'android')) ? `<button class="btn primary" onclick="confirmImport('media')">导入媒体</button>` : ''}
        ${(!m.canInstall && !(d.kind === 'simulator' || d.kind === 'emulator' || d.kind === 'android')) ? `<span class="muted small">该文件类型不支持导入到此设备</span>` : ''}
      </div>
    </div>`;
  } else if (m.type === 'ports' && d) {
    const localPorts = [3000, 5173, 8080];
    inner = `<div class="sheet" style="width:440px" onclick="event.stopPropagation()">
      <div class="sheet-head"><div><div class="sheet-title">端口反向映射</div><div class="muted small" style="margin-top:2px">将 Mac 的 localhost 端口映射到 ${esc(d.name)}（adb reverse）</div></div><div class="grow"></div><button class="icon-btn sm" ${closeAttr}><svg><use href="#i-x"/></svg></button></div>
      <div class="sheet-body">
        <div class="row" style="justify-content:space-between"><span class="form-label">已映射端口</span><button class="btn sm ghost" onclick="toast('已刷新本地服务列表：发现 3000、5173、8080','refresh')"><svg><use href="#i-refresh"/></svg>刷新本地服务</button></div>
        ${d.portForwards.length ? `<div class="row" style="flex-wrap:wrap">${d.portForwards.map(p => `<span class="port-chip">localhost:${p}<button title="移除映射" onclick="uiAction('${d.id}','reverseRemove','',{port:${p}});renderModal()"><svg><use href="#i-x"/></svg></button></span>`).join('')}</div>` : '<div class="muted small">尚未映射任何端口</div>'}
        <div class="hr"></div>
        <div class="form-label">可映射的本地服务</div>
        ${localPorts.map(p => {
          const mapped = d.portForwards.includes(p);
          return `<div class="form-row"><div><div class="mono" style="font-size:12.5px">localhost:${p}</div><div class="muted small">${p === 3000 ? 'Dev Server (Node)' : p === 5173 ? 'Vite HMR' : 'API Gateway'}</div></div>
            ${mapped ? `<button class="btn sm" onclick="uiAction('${d.id}','reverseRemove','',{port:${p}});renderModal()">移除映射</button>` : `<button class="btn sm primary" ${canControl(d) ? '' : 'disabled'} onclick="uiAction('${d.id}','reverse','',{port:${p}});renderModal()">反向映射</button>`}</div>`;
        }).join('')}
        <div class="row"><input class="inp" type="number" data-focus-key="port-custom" placeholder="自定义端口号，如 9000" value="${esc(State.modal.newPort || '')}" oninput="State.modal.newPort=this.value"><button class="btn" ${canControl(d) ? '' : 'disabled'} onclick="const p=Number(State.modal.newPort);if(p>0&&p<65536){uiAction('${d.id}','reverse','',{port:p});State.modal.newPort='';renderModal()}">添加映射</button></div>
      </div>
      <div class="sheet-foot"><button class="btn primary" ${closeAttr}>完成</button></div>
    </div>`;
  } else if (m.type === 'env') {
    inner = `<div class="sheet" style="width:520px" onclick="event.stopPropagation()">
      <div class="sheet-head"><div><div class="sheet-title">环境诊断与依赖</div><div class="muted small" style="margin-top:2px">检查模拟器与真机发现所需的本地工具链</div></div><div class="grow"></div><button class="icon-btn sm" ${closeAttr}><svg><use href="#i-x"/></svg></button></div>
      <div class="sheet-body">
        ${State.envIssues.length ? globalIssuesHTML() : '<div class="banner" style="background:var(--ok-soft);color:var(--text)"><span class="ok">●</span> 核心工具链就绪，可正常启动 iOS 模拟器与 Android 模拟器。</div>'}
        <div class="form-group">
          ${[
            { name: 'Xcode 与命令行工具', ver: 'Xcode 27.3', ok: true, fix: 'xcode-select --install' },
            { name: 'iOS 模拟器运行时', ver: 'iOS 27.3 (24A…)', ok: true, fix: 'xcodebuild -downloadPlatform iOS' },
            { name: 'devicectl 真机支持', ver: d && !isSimulatedDev(d) ? '部分设备待挂载映像' : '可用', ok: !State.devices.some(x => x.issues.includes('diskImage')), fix: 'xcrun devicectl list devices' },
            { name: 'Android Platform-Tools (adb)', ver: State.adbMissingScenario ? '未检测到' : '35.0.1', ok: !State.adbMissingScenario, fix: 'export ANDROID_HOME=~/Library/Android/sdk' },
            { name: 'Android Emulator', ver: State.adbMissingScenario ? '未安装' : '36.1.9', ok: !State.adbMissingScenario, fix: 'sdkmanager "emulator"' },
          ].map(r => `<div>
            <div class="row" style="justify-content:space-between">
              <span class="row" style="gap:8px"><svg class="ic" style="color:${r.ok ? 'var(--ok)' : 'var(--warn)'}"><use href="#i-${r.ok ? 'check' : 'alert'}"/></svg><strong style="font-weight:500">${r.name}</strong></span>
              <span class="muted small mono">${r.ver}</span>
            </div>
            ${!r.ok ? `<div class="row" style="margin-top:7px;padding:7px 9px;border-radius:7px;background:var(--bg);font-size:11px" class="mono"><span class="mono grow">${r.fix}</span><button class="btn sm ghost" onclick="navigator.clipboard&&navigator.clipboard.writeText('${r.fix}');toast('已复制修复命令','copy')">复制命令</button></div>` : ''}
          </div>`).join('')}
        </div>
        <div class="muted small" style="line-height:1.55">由 Veil 启动的模拟器 / 虚拟机在空闲 15 分钟后自动关闭，以释放内存。当前托管 ${runningSummaryHTML().owned} 台。</div>
      </div>
      <div class="sheet-foot"><button class="btn" onclick="State.modal=null;refreshDevices();toast('已完成环境重新检测','refresh')">重新检测</button><button class="btn primary" ${closeAttr}>完成</button></div>
    </div>`;
  } else if (m.type === 'annotate' && d) {
    const { w, h } = logicalSize(d);
    const cw = Math.round(w * 1.6), ch = Math.round(h * 1.6);
    const maxH = Math.round(window.innerHeight * 0.66);
    const dispH = Math.min(maxH, ch);
    const dispW = Math.round(dispH * (cw / ch));
    inner = `<div class="sheet wide" style="width:auto" onclick="event.stopPropagation()">
      <div class="sheet-head">
        <div><div class="sheet-title">批注截图</div><div class="muted small" style="margin-top:2px">${esc(d.name)} · ${d.frameW} × ${d.frameH}</div></div>
        <div class="grow"></div>
        <div class="seg compact">
          ${[['pen', '画笔', 'pen'], ['arrow', '箭头', 'arrow-shape'], ['rect', '方框', 'rect'], ['text', '文字', 'type']].map(([v, l, ic]) => `<button class="${Annot.tool === v ? 'active' : ''}" onclick="Annot.tool='${v}';renderModal();requestAnimationFrame(()=>{redrawAnnotate();bindAnnotateCanvas();})" style="display:flex;align-items:center;gap:4px"><svg class="ic sm"><use href="#i-${ic}"/></svg>${l}</button>`).join('')}
        </div>
        <div class="row" style="gap:5px;margin-left:10px">
          ${['#ff3b30', '#ffd60a', '#32d74b', '#0a84ff', '#ffffff'].map(c => `<button onclick="Annot.color='${c}';renderModal();requestAnimationFrame(()=>{redrawAnnotate();bindAnnotateCanvas();})" style="width:20px;height:20px;border-radius:50%;background:${c};border:2px solid ${Annot.color === c ? 'var(--text)' : 'transparent'}"></button>`).join('')}
        </div>
        ${Annot.tool === 'text' ? `<input class="inp" style="width:120px;margin-left:8px" data-focus-key="annot-text" value="${esc(Annot.text)}" oninput="Annot.text=this.value" placeholder="输入批注文字">` : ''}
        <button class="icon-btn sm" ${closeAttr}><svg><use href="#i-x"/></svg></button>
      </div>
      <div style="padding:8px 20px;display:flex;justify-content:center;background:var(--stage-bg);overflow:hidden">
        <canvas id="annot-canvas" width="${cw}" height="${ch}" style="width:${dispW}px;height:${dispH}px;border-radius:10px;cursor:crosshair;box-shadow:0 10px 30px rgba(0,0,0,.4);touch-action:none"></canvas>
      </div>
      <div class="sheet-foot" style="justify-content:space-between">
        <div class="row">
          <button class="btn" onclick="Annot.lines.pop();redrawAnnotate()"><svg><use href="#i-undo"/></svg>撤销</button>
          <button class="btn ghost" onclick="Annot.lines=[];redrawAnnotate()">清空</button>
        </div>
        <div class="row">
          <button class="btn" ${closeAttr}>取消</button>
          <button class="btn" onclick="const cv=document.getElementById('annot-canvas');downloadCanvas(cv,'${esc(d.name).replace(/'/g, '')}-annotated.png');toast('已保存批注截图','camera')"><svg><use href="#i-download"/></svg>保存 PNG</button>
          <button class="btn primary" onclick="attachAnnotationToChat('${d.id}')">附加到对话输入框</button>
        </div>
      </div>
    </div>`;
  }

  root.innerHTML = inner ? `<div class="modal-backdrop" onclick="if(event.target===this){State.modal=null;renderModal();}">${inner}</div>` : '';
  if (m.type === 'annotate') bindAnnotateCanvas();
}

function attachAnnotationToChat(devId) {
  const d = devById(devId);
  State.modal = null;
  renderModal();
  const comp = document.querySelector('.composer');
  if (comp && !document.getElementById('chat-attached-shot')) {
    const chip = document.createElement('div');
    chip.id = 'chat-attached-shot';
    chip.className = 'row small';
    chip.style.cssText = 'display:inline-flex;background:var(--accent-soft);color:var(--link);padding:3px 9px;border-radius:8px;margin-bottom:9px;gap:6px;font-size:11.5px';
    chip.innerHTML = `<svg class="ic sm"><use href="#i-camera"/></svg>已附加批注截图 · ${esc(d.name)}.png`;
    comp.prepend(chip);
  }
  pushLog('tap', d, {}, '批注截图已附加到当前线程输入框');
  toast('批注截图已作为附件放入对话输入框（原型示意）', 'check');
}

// ── Prototype state drawer & scenario popover ─────────
function renderStatePanel() {
  const old = document.getElementById('proto-state-drawer');
  if (old) old.remove();
  if (!State.showStatePanel) return;
  const el = document.createElement('div');
  el.id = 'proto-state-drawer';
  el.className = 'state-drawer';
  const running = runningSummaryHTML();
  el.innerHTML = `<div class="state-head">
    <div class="row" style="gap:10px">
      <span style="font-family:var(--font);font-size:13px">原型状态 · VPMobileAction 协议记录</span>
      <span class="pill blue" style="font-family:var(--font)">${State.variant} · ${esc(VARIANT_META[State.variant].name)}</span>
      <span class="pill green" style="font-family:var(--font)">运行 ${running.count} / Veil 托管 ${running.owned} / ${(running.mem / 1e9).toFixed(1)} GB</span>
    </div>
    <button class="ps-arrow" onclick="State.showStatePanel=false;renderStatePanel()"><svg><use href="#i-x"/></svg></button>
  </div>
  <div class="state-body">
    <div style="margin-bottom:8px;color:#8ec0ff">当前选中：${esc(State.selectedId)} ｜ 视图：${State.variant === 'B' ? State.viewB : State.variant === 'C' ? State.viewC : 'stage'} ｜ 浮窗设备：${State.devices.filter(d => d.detached).map(d => d.name).join(', ') || '无'}</div>
    ${State.logs.length ? State.logs.slice(0, 30).map(l => `<div class="log-line"><span style="color:#888">${l.ts}</span>  <span style="color:#7cc4ff;font-weight:600">${l.proto}</span>  <span style="color:#9cdc8e">${esc(l.dev)}</span>  ${esc(JSON.stringify(l.payload))}${l.note ? `  // ${esc(l.note)}` : ''}</div>`).join('') : '<div style="color:#888">暂无指令。点击设备画面、硬件键或发送指令后，这里会实时打印对应的 VPMobileAction。</div>'}
  </div>`;
  document.body.appendChild(el);
}

function openScenarioMenu(e) {
  const d = currentDevice();
  openMenuFromEvent(e, `
    <div class="menu-head">原型场景触发器（作用于当前选中设备）</div>
    <div style="padding:4px 10px 6px;font-size:11.5px;color:#8ec0ff">${d ? esc(d.name) : '无选中设备'}</div>
    ${State.variant==='A2'?Studio.scenes(d):`<button class="menu-item" onclick="closePopover();simScenarioAgentControl()">${iconSvg('bot')}模拟智能体开始控制此设备</button>
    <button class="menu-item" onclick="closePopover();simScenarioPreviewFail()">${iconSvg('alert')}模拟预览失败 / 连接中断</button>
    <button class="menu-item" onclick="closePopover();simScenarioPush()">${iconSvg('bell')}向当前设备推送测试通知</button>`}
    <div class="menu-sep"></div>
    <div class="menu-head">环境与真机</div>
    <button class="menu-item" onclick="closePopover();toggleAdbScenario()">${iconSvg('terminal')}${State.adbMissingScenario ? '✓ 恢复 Android SDK 环境' : '模拟缺少 ADB / Android Emulator'}</button>
    <button class="menu-item" onclick="closePopover();toggleLuoyuanPhone()">${iconSvg('phone')}${(devById('ios-luoyuan').state === 'unavailable') ? '让「罗渊的 iPhone」上线就绪' : '断开「罗渊的 iPhone」（回到离线）'}</button>
  `, 276);
}

function simScenarioAgentControl() {
  const d = currentDevice() || State.devices.find(x => x.state === 'ready');
  if (!d || d.state !== 'ready') return;
  d.detached = false;
  State.selectedId = d.id;
  if (State.variant === 'B') State.viewB = 'focus';
  if (State.variant === 'C') State.viewC = 'stage';
  d.controller = false;
  d.agentThreadID = State.threadID;
  d.agentName = 'Claude Code';
  renderAll();
  toast('已模拟：智能体开始操作此设备，界面进入「智能体控制中」与接管流程', 'bot', 3600);
}

function simScenarioPreviewFail() {
  const d = currentDevice();
  if (!d) return;
  if(State.variant!=='A2') d.detached = false;
  d.previewFailed = true;
  renderAll();
}

function simScenarioPush() {
  const d = currentDevice();
  if (!d || d.state !== 'ready') return;
  d.badges['com.veil.demo'] = (d.badges['com.veil.demo'] || 0) + 1;
  firePushOnPhone(d, '订单支付成功', '尾号 8821 卡片已完成支付验证');
  renderAll();
  toast('已向当前设备发送模拟推送通知', 'bell');
}

function toggleAdbScenario() {
  State.adbMissingScenario = !State.adbMissingScenario;
  State.envIssues = State.adbMissingScenario ? ['adb', 'emulator'] : [];
  for (const d of State.devices.filter(isAndroidDev)) {
    if (State.adbMissingScenario) {
      d.beforeAdb = d.state === 'starting' ? 'stopped' : d.state;
      Object.assign(d, { state:'unavailable', controller:false, detached:false,
        privacyOk:false, agentThreadID:'', agentName:'', grantedUntil:0, idleUntil:0 });
      d.issues.push('adb');
    } else {
      d.state = d.beforeAdb;
      d.controller = d.state==='ready' && !physicalDevice(d);
      d.issues = d.issues.filter(i => i !== 'adb');
    }
  }
  renderAll();
}

function toggleLuoyuanPhone() {
  const d = devById('ios-luoyuan');
  if (d.state === 'unavailable') {
    d.state = 'ready'; d.issues = []; d.memoryBytes = 0; d.dark = false;
    toast('罗渊的 iPhone 已连接并就绪（查看画面会弹出真机隐私确认）', 'phone');
  } else {
    Object.assign(d, { state: 'unavailable', issues: ['offline', 'diskImage'], detached: false, controller: false, privacyOk:false, agentThreadID:'',grantedUntil:0 });
    toast('已模拟真机断开连接', 'alert');
  }
  renderAll();
}

function refreshDevices(fromDevice) {
  toast('正在刷新设备列表…', 'refresh', 1400);
  setTimeout(() => { renderAll(); toast('设备列表已更新', 'check', 1600); }, 450);
}

function confirmImport(operation) {
  const {deviceId,filename}=State.modal;
  State.modal=null;
  renderModal();
  uiAction(deviceId,operation,filename);
}
