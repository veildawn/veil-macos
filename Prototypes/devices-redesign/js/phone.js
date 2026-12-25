// Interactive device screen renderer (iOS 27 & Android 16 mock surfaces, zero external assets)

function isAndroidDev(d) { return d.kind === 'android' || d.kind === 'emulator' || d.kind === 'avd'; }
function isSimulatedDev(d) { return d.kind === 'simulator' || d.kind === 'emulator'; }

function physicalDevice(d) { return d.kind==='android'||d.kind==='ios'; }
function needsConsent(d) { return physicalDevice(d) && !d.privacyOk; }
function framePixels(d) {
  return logicalSize(d).land ? [d.frameH,d.frameW] : [d.frameW,d.frameH];
}

function logicalSize(d) {
  const isA = isAndroidDev(d);
  if (State.variant === 'A2') {
    const w = deviceIconName(d) === 'tablet' ? 700 : isA ? 412 : 390;
    const h = Math.round(w * d.frameH / d.frameW);
    return d.rotation % 2 ? { w: h, h: w, land: true } : { w, h, land: false };
  }
  const baseW = isA ? 412 : 390, baseH = isA ? 892 : 844;
  const landscape = isA && (d.rotation === 1 || d.rotation === 3);
  return landscape ? { w: baseH, h: baseW, land: true } : { w: baseW, h: baseH, land: false };
}

function phoneOuterNatural(d) {
  const { w, h } = logicalSize(d);
  return { w: w + 32, h: h + 32 };
}

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

function iconSvg(name, color) {
  return `<svg ${color ? `style="color:${color}"` : ''}><use href="#i-${name}"/></svg>`;
}

function appIconHTML(app, badge) {
  const inner = app.svgChat
    ? `<svg viewBox="0 0 24 24" style="width:30px;height:30px"><path d="M12 4C6.5 4 2 7.6 2 12c0 2.5 1.4 4.7 3.6 6.1-.2 1.2-.8 2.2-1.6 2.9 1.8-.2 3.4-.8 4.6-1.6 1.1.3 2.2.5 3.4.5 5.5 0 10-3.6 10-8s-4.5-8-10-8z" fill="#fff" stroke="none"/></svg>`
    : app.chromeSvg
      ? `<svg viewBox="0 0 48 48" style="width:36px;height:36px"><circle cx="24" cy="24" r="21" fill="#4285F4"/><path d="M24 3a21 21 0 0 1 18.2 10.5H24a10.5 10.5 0 0 0-9.4 5.8L5.8 8.7A21 21 0 0 1 24 3z" fill="#EA4335"/><path d="M5.8 8.7l10.6 18.1A10.5 10.5 0 0 0 24 34.5l-8.3 10.7A21 21 0 0 1 5.8 8.7z" fill="#34A853"/><path d="M24 34.5c5.8 0 10.5-4.7 10.5-10.5h8.7A21 21 0 0 1 15.7 45.2L24 34.5z" fill="#FBBC05"/><circle cx="24" cy="24" r="8.5" fill="#4285F4" stroke="#fff" stroke-width="2"/></svg>`
      : (app.monoGlyph ? `<span style="font-size:33px;font-weight:700;color:#fff;line-height:1;font-family:var(--font)">${app.glyph}</span>` : iconSvg(app.icon || 'app', app.iconColor));
  return `<div class="app-item" data-app-id="${app.id}" title="${esc(app.name)}">
    ${badge ? `<div class="app-badge">${badge}</div>` : ''}
    <div class="app-icon" style="background:${app.grad}">${inner}</div>
    <div class="app-label">${esc(app.name)}</div>
  </div>`;
}

function statusBarHTML(d, logicalW) {
  const now = new Date();
  const hh = String(now.getHours()).padStart(2, '0'), mm = String(now.getMinutes()).padStart(2, '0');
  const battery = `<svg width="25" height="12" viewBox="0 0 27 13" fill="none"><rect x="0.8" y="1" width="22" height="11" rx="3" stroke="currentColor" stroke-opacity=".5" stroke-width="1.2"/><rect x="2.6" y="2.8" width="16" height="7.4" rx="1.6" fill="currentColor"/><path d="M24.6 4.5v4a2 2 0 0 0 0-4z" fill="currentColor" fill-opacity=".5"/></svg>`;
  const signal = `<svg width="17" height="11" viewBox="0 0 18 12"><rect x="0" y="8" width="3" height="4" rx="1" fill="currentColor" stroke="none"/><rect x="4.5" y="5.5" width="3" height="6.5" rx="1" fill="currentColor" stroke="none"/><rect x="9" y="3" width="3" height="9" rx="1" fill="currentColor" stroke="none"/><rect x="13.5" y="0.5" width="3" height="11.5" rx="1" fill="currentColor" stroke="none" opacity="${d.dataOn ? 1 : 0.28}"/></svg>`;
  const wifi = d.wifiOn
    ? `<svg width="15" height="12" viewBox="0 0 20 15" fill="none"><path d="M2 5.5a12 12 0 0 1 16 0M5 9a7.5 7.5 0 0 1 10 0M8 12.2a3 3 0 0 1 4 0" stroke="currentColor" stroke-width="2.1" stroke-linecap="round"/><circle cx="10" cy="14" r="1" fill="currentColor"/></svg>`
    : `<span style="font-size:11px;opacity:.85">${d.dataOn ? '5G' : '离线'}</span>`;
  return `<div class="ps-statusbar">
    <span style="min-width:52px" class="num">${hh}:${mm}</span>
    ${!isAndroidDev(d) ? '<div class="dynamic-island"></div>' : ''}
    <span class="sb-right">${signal}${wifi}${battery}</span>
  </div>`;
}

function homeHTML(d, size) {
  const badgeFor = (app) => app.bundle ? (d.badges[app.bundle] || 0) : 0;
  if (isAndroidDev(d)) {
    const gridList = [...ANDROID_APPS, ANDROID_EXTRA[0], ANDROID_EXTRA[1], ANDROID_EXTRA[2], ANDROID_EXTRA[3]];
    const dockList = [
      { ...ANDROID_EXTRA[6], id: 'phone' },
      { ...ANDROID_EXTRA[5], id: 'web' },
      { ...ANDROID_EXTRA[4], id: 'camera' },
    ];
    // Fill 4th dock slot with a clean Gmail-like envelope tile
    dockList.push({ id: 'mail', name: 'Gmail', grad: 'linear-gradient(135deg,#fff,#f1f3f4)', icon: 'card', iconColor: '#ea4335' });
    return `<div class="android-home">
      <div class="g-pill" data-nt-tap="openweb"><svg class="ic" style="color:#8ab4f8"><use href="#i-search"/></svg><span>搜索或输入网址</span></div>
      <div class="app-grid" style="${size.land ? 'padding:0 70px;row-gap:14px;grid-template-columns:repeat(8,1fr)' : ''}">
        ${gridList.map(a => appIconHTML(a, badgeFor(a))).join('')}
      </div>
      <div class="android-dock">${dockList.map(a => appIconHTML(a)).join('')}</div>
      ${d.recentsOpen ? recentsOverlayHTML(d) : ''}
    </div>`;
  }
  const gridApps = IOS_APPS.map(a => appIconHTML(a, badgeFor(a))).join('');
  const dockApps = IOS_DOCK.map(a => appIconHTML(a, 0)).join('');
  return `<div class="ios-home">
    <div class="widget-card">
      <div>
        <div style="font-size:13px;font-weight:600;opacity:.85">上海市</div>
        <div class="wg-big">22°</div>
        <div class="wg-sub">晴 · 最高 25° 最低 17°</div>
      </div>
      <div style="text-align:right">
        <svg style="width:38px;height:38px;color:#ffd60a" viewBox="0 0 24 24"><circle cx="12" cy="12" r="5" fill="currentColor" stroke="none"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>
        <div style="font-size:12px;margin-top:4px;font-weight:500">空气质量 42</div>
      </div>
    </div>
    <div class="app-grid">${gridApps}</div>
    <div class="ios-dock">${dockApps}</div>
    ${d.recentsOpen ? recentsOverlayHTML(d) : ''}
  </div>`;
}

function recentsOverlayHTML(d) {
  return `<div style="position:absolute;inset:60px 14px 40px;z-index:35;background:rgba(10,12,18,.55);backdrop-filter:blur(18px);border-radius:24px;padding:16px;display:flex;flex-direction:column;gap:10px">
    <div style="font-size:12px;opacity:.75;text-align:center">最近任务 · 3 个应用</div>
    <div data-nt-tap="openDemo" style="flex:1;border-radius:16px;background:linear-gradient(135deg,#2c67c5,#7a4fd0);padding:16px;color:#fff;font-weight:600;display:flex;align-items:center;justify-content:space-between;cursor:pointer">Veil Demo <span style="font-size:11px;opacity:.8">com.veil.demo</span></div>
    <div data-nt-tap="openSettings" style="flex:1;border-radius:16px;background:rgba(255,255,255,.14);padding:16px;color:#fff;font-weight:600;cursor:pointer">设置</div>
  </div>`;
}

function settingsHTML(d) {
  const isA = isAndroidDev(d);
  const dark = d.dark;
  const permRow = (key) => {
    const st = d.perms[key];
    const val = PERM_DECISION_LABEL[st];
    const col = st === 'grant' ? '#34c759' : (st === 'revoke' ? '#ff453a' : '#8e8e93');
    return `<div class="av-row"><span>${PERM_LABEL[key]}</span><span class="av-val" style="color:${col}">${val}</span></div>`;
  };
  return `<div class="app-view ${dark ? 'dark-app' : ''} ${isA ? 'mat' : ''}">
    <div class="av-nav" style="flex-direction:column;align-items:flex-start;gap:8px">
      <div class="av-title-lg">设置</div>
    </div>
    <div class="av-body av-scroll">
      <div class="av-search"><svg class="ic"><use href="#i-search"/></svg>搜索</div>
      <div class="av-group">
        <div class="av-row">
          <div style="width:44px;height:44px;border-radius:50%;background:linear-gradient(135deg,#ff9a8b,#ff6a88,#ff99ac);color:#fff;display:grid;place-items:center;font-size:18px;font-weight:600">罗</div>
          <div><div style="font-weight:600">罗渊</div><div style="font-size:12px;color:#8e8e93">${isA ? 'Google 账号与备份' : 'Apple 账户、iCloud 与更多'}</div></div>
        </div>
      </div>
      <div class="av-group">
        <div class="av-row" data-nt-tap="toggleWifi">
          <span class="av-ico" style="background:#0a84ff"><svg><use href="#i-wifi"/></svg></span>
          <span>无线局域网</span>
          <span class="av-val">${d.wifiOn ? 'Home_5G' : '关闭'} <svg class="ic"><use href="#i-chevron-right"/></svg></span>
        </div>
        <div class="av-row" data-nt-tap="toggleData">
          <span class="av-ico" style="background:#30d158"><svg><use href="#i-globe"/></svg></span>
          <span>${isA ? '移动数据' : '蜂窝网络'}</span>
          <span class="av-val">${d.dataOn ? '开启' : '关闭'}</span>
          <span class="mini-switch ${d.dataOn ? 'on' : ''}"></span>
        </div>
        <div class="av-row" data-nt-tap="toggleDark">
          <span class="av-ico" style="background:#5e5ce6"><svg><use href="#i-moon"/></svg></span>
          <span>深色模式</span>
          <span class="mini-switch ${dark ? 'on' : ''}"></span>
        </div>
        <div class="av-row" data-nt-tap="toggleLocation">
          <span class="av-ico" style="background:#ff9f0a"><svg><use href="#i-pin-map"/></svg></span>
          <span>定位服务</span>
          <span class="av-val">${d.location ? '模拟中' : '系统默认'}</span>
        </div>
      </div>
      <div style="font-size:12px;color:#8e8e93;padding:0 4px">Veil Demo · 隐私与权限</div>
      <div class="av-group">
        ${permRow('location')}${permRow('photos')}${permRow('calendar')}${permRow('contacts')}
      </div>
      <div class="av-group">
        <div class="av-row"><span>通用</span><span class="av-val">iOS ${esc(d.version)} <svg class="ic"><use href="#i-chevron-right"/></svg></span></div>
        <div class="av-row"><span>关于本机</span><span class="av-val"><svg class="ic"><use href="#i-chevron-right"/></svg></span></div>
      </div>
    </div>
  </div>`;
}

function webHTML(d) {
  const isA = isAndroidDev(d);
  const host = (d.url || '').replace(/^https?:\/\//, '').split('/')[0] || 'developer.apple.com';
  const isLocal = host.includes('localhost') || host.includes('127.0.0.1');
  const isApple = host.includes('apple.com');
  return `<div class="app-view ${d.dark ? 'dark-app' : ''}">
    <div style="padding-top:${isA ? 46 : 58}px;flex-shrink:0">
      <div class="web-bar"><svg class="ic" style="width:12px"><use href="#i-lock"/></svg><span style="margin:0 auto">${esc(d.url || 'https://developer.apple.com')}</span></div>
    </div>
    <div class="web-content">
      ${isLocal ? `
        <div class="pill green" style="height:24px">● 本地开发服务器已连接</div>
        <h2 style="font-size:24px;margin:16px 0 8px">Dev Server</h2>
        <p class="muted small" style="line-height:1.6">已通过端口反向映射将宿主机的 localhost 端口暴露给${isA ? '模拟器' : '设备'}。</p>
        <div class="av-group" style="margin-top:14px">
          ${(d.portForwards || []).map(p => `<div class="av-row"><span class="mono" style="font-size:13px">localhost:${p}</span><span class="av-val ok">200 OK</span></div>`).join('') || '<div class="av-row">暂无端口映射</div>'}
        </div>
      ` : isApple ? `
        <div style="font-size:12px;font-weight:600;color:#0071e3;letter-spacing:.4px">Apple Developer</div>
        <h2 style="font-size:27px;line-height:1.15;margin:10px 0 12px;letter-spacing:-.5px">Design for a new<br>generation of devices.</h2>
        <p class="muted small" style="line-height:1.6">使用最新 SDK 与 SwiftUI 框架，为 iPhone、iPad 与 Mac 构建体验一致的应用。</p>
        <div style="margin-top:18px;height:110px;border-radius:14px;background:linear-gradient(135deg,#0a84ff22,#bf5af222);border:1px solid rgba(10,132,255,.25);display:flex;align-items:center;justify-content:center;color:#0a84ff;font-weight:600">Xcode 27 · Simulator Runtime</div>
      ` : `
        <div style="width:46px;height:46px;border-radius:12px;background:linear-gradient(135deg,#5aa9ff,#2c67c5);color:#fff;display:grid;place-items:center;font-weight:700;font-size:20px;margin-bottom:14px">${esc(host[0] || 'W').toUpperCase()}</div>
        <h2 style="font-size:23px;margin-bottom:8px;word-break:break-all">${esc(host)}</h2>
        <p class="muted small" style="line-height:1.6">已通过「打开链接」操作在此设备上加载该网页地址。</p>
      `}
    </div>
  </div>`;
}

function demoAppHTML(d) {
  const isA = isAndroidDev(d);
  const permsBadges = ['location', 'photos', 'calendar'].map(k => {
    const v = d.perms[k];
    const cls = v === 'grant' ? 'green' : v === 'revoke' ? 'red' : '';
    return `<span class="pill ${cls}">${PERM_LABEL[k]} · ${PERM_DECISION_LABEL[v]}</span>`;
  }).join('');
  return `<div class="app-view ${d.dark ? 'dark-app' : ''} ${isA ? 'mat' : ''}">
    <div class="av-nav">
      <div class="av-back" data-nt-tap="goHome"><svg class="ic"><use href="#i-chevron-left"/></svg>${isA ? '返回' : '返回'}</div>
      <div class="av-nav-center">Veil Demo</div>
      <span style="font-size:12px;color:#8e8e93">1.0</span>
    </div>
    <div class="av-body av-scroll">
      <div class="demo-hero">
        <div style="font-size:12px;opacity:.85;font-weight:500;margin-bottom:6px">交互计数器 · 点击画面内按钮试试</div>
        <div class="row" style="justify-content:space-between">
          <div class="demo-counter">${d.counter}</div>
          <button class="demo-btn" data-nt-tap="increment">+1 计数</button>
        </div>
      </div>
      <div class="av-group">
        <div class="av-row">
          <span class="av-ico" style="background:${d.wifiOn || d.dataOn ? '#30d158' : '#ff453a'}"><svg><use href="${d.wifiOn ? '#i-wifi' : '#i-globe'}"/></svg></span>
          <span>网络连接</span>
          <span class="av-val">${d.wifiOn ? 'Wi-Fi' : (d.dataOn ? '蜂窝数据' : '已断网')}</span>
        </div>
        <div class="av-row">
          <span class="av-ico" style="background:#0a84ff"><svg><use href="#i-pin-map"/></svg></span>
          <span>当前位置</span>
          <span class="av-val mono" style="font-size:12px">${d.location ? esc(d.location) : '未模拟定位'}</span>
        </div>
      </div>
      <div style="font-size:12px;color:#8e8e93;padding:0 2px">权限状态（来自模拟器工具）</div>
      <div class="row" style="flex-wrap:wrap;gap:6px">${permsBadges}</div>
      <div class="av-group">
        <div class="av-row" data-nt-tap="sendTestNotif" style="cursor:pointer">
          <span class="av-ico" style="background:#ff9f0a"><svg><use href="#i-bell"/></svg></span>
          <span>触发本地测试通知</span>
        </div>
        <div class="av-row" data-nt-tap="openSettings">
          <span class="av-ico" style="background:#8e8e93"><svg><use href="#i-settings"/></svg></span>
          <span>打开系统设置</span>
        </div>
      </div>
    </div>
  </div>`;
}

function mapHTML(d) {
  const loc = d.location || '31.2304,121.4737';
  return `<div class="app-view">
    <div style="position:absolute;inset:0;display:flex;flex-direction:column;padding-top:${isAndroidDev(d) ? 44 : 58}px;padding-bottom:28px;padding-left:10px;padding-right:10px">
      <div class="map-wrap" style="margin:0 2px">
        <svg viewBox="0 0 380 720" preserveAspectRatio="xMidYMid slice" style="position:absolute;inset:0;width:100%;height:100%">
          <rect width="380" height="720" fill="#e5eadb"/>
          <path d="M-20 460 Q 120 400 210 480 T 420 430 L 420 560 Q 260 610 160 540 T -20 580 Z" fill="#a8d3f5"/>
          <rect x="30" y="70" width="110" height="90" rx="14" fill="#bfe3b4"/>
          <rect x="240" y="150" width="110" height="130" rx="18" fill="#bfe3b4"/>
          <g stroke="#ffffff" stroke-width="10" stroke-linecap="round">
            <path d="M0 120 H380 M0 250 H380 M0 360 H380 M0 620 H380"/>
            <path d="M70 0 V720 M180 0 V420 M290 0 V720"/>
          </g>
          <g stroke="#f7d774" stroke-width="14" stroke-linecap="round"><path d="M0 320 H380"/></g>
          <circle cx="180" cy="320" r="52" fill="#2b6cd9" opacity=".14"/>
          <circle cx="180" cy="320" r="14" fill="#2b6cd9" stroke="#fff" stroke-width="4"/>
        </svg>
        <div class="map-pill">
          <div style="font-weight:600;display:flex;align-items:center;gap:5px"><svg class="ic" style="color:#0a84ff"><use href="#i-pin-map"/></svg>${d.location ? '模拟定位已开启' : '默认位置'}</div>
          <div class="mono" style="font-size:11.5px;color:#555;margin-top:3px">${esc(loc)}</div>
        </div>
      </div>
    </div>
  </div>`;
}

function photosHTML(d) {
  const grads = [
    'linear-gradient(135deg,#ff9a9e,#fad0c4)', 'linear-gradient(135deg,#a18cd1,#fbc2eb)',
    'linear-gradient(135deg,#84fab0,#8fd3f4)', 'linear-gradient(135deg,#fccb90,#d57eeb)',
    'linear-gradient(135deg,#4facfe,#00f2fe)', 'linear-gradient(135deg,#43e97b,#38f9d7)',
    'linear-gradient(135deg,#fa709a,#fee140)', 'linear-gradient(135deg,#30cfd0,#330867)',
  ];
  const tiles = grads.map(g => `<div style="aspect-ratio:1;border-radius:6px;background:${g}"></div>`).join('');
  const imported = (d.photos || []).map(n => `<div style="aspect-ratio:1;border-radius:6px;background:linear-gradient(135deg,#2c67c5,#4fbf6e);display:flex;align-items:center;justify-content:center;padding:6px;font-size:10px;color:#fff;text-align:center;word-break:break-all">${esc(n)}</div>`).join('');
  return `<div class="app-view ${d.dark ? 'dark-app' : ''}">
    <div class="av-nav" style="flex-direction:column;align-items:flex-start;gap:2px">
      <div class="av-title-lg">照片</div>
      <div style="font-size:12px;color:#8e8e93">图库 · ${8 + (d.photos || []).length} 个项目${d.photos?.length ? '（含新导入媒体）' : ''}</div>
    </div>
    <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:4px;padding:4px 12px;overflow:hidden">${imported}${tiles}</div>
  </div>`;
}

function lockScreenHTML(d) {
  const now = new Date();
  const hh = String(now.getHours()).padStart(2, '0'), mm = String(now.getMinutes()).padStart(2, '0');
  const days = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六'];
  return `<div class="lock-screen">
    <div style="width:14px;height:14px;border-radius:3px;border:2px solid rgba(255,255,255,.85);position:relative;margin-bottom:16px"><span style="position:absolute;top:-8px;left:1px;width:6px;height:6px;border:2px solid rgba(255,255,255,.85);border-bottom:none;border-radius:6px 6px 0 0"></span></div>
    <div class="lock-date">${now.getMonth() + 1}月${now.getDate()}日 ${days[now.getDay()]}</div>
    <div class="lock-time num">${hh}:${mm}</div>
    <div class="lock-notifs">
      ${(d.notifications || []).slice(0, 2).map(n => `<div class="lock-notif">
        <div class="app-icon" style="width:32px;height:32px;border-radius:8px;background:linear-gradient(135deg,#2c67c5,#7a4fd0)"><svg style="width:18px;height:18px"><use href="#i-layers"/></svg></div>
        <div style="flex:1;min-width:0"><div style="font-size:13px;font-weight:600">${esc(n.title || 'Veil Demo')}</div><div style="font-size:12px;opacity:.85">${esc(n.body || '测试推送已送达')}</div></div>
      </div>`).join('')}
    </div>
    <div class="lock-bottom"><div class="lock-circle"><svg><use href="#i-sun"/></svg></div><div class="lock-circle"><svg><use href="#i-camera"/></svg></div></div>
    <div style="padding-bottom:22px;font-size:12.5px;font-weight:500;opacity:.85">${isAndroidDev(d) ? '点击屏幕底部 Home 解锁' : '模拟器画面 · 可点击锁定按钮解锁'}</div>
  </div>`;
}

function phoneInnerHTML(d) {
  const { w, h, land } = logicalSize(d);
  const isA = isAndroidDev(d);
  const landscapeCls = land ? 'landscape' : '';
  const lightCls = d.dark ? '' : 'light-phone';
  let content = '';
  if (d.state === 'starting') {
    content = `<div class="boot-screen">
      ${isA ? '<div class="android-boot-ring"></div>' : '<div class="apple-mark"></div>'}
      <div class="boot-bar"><div class="boot-bar-fill" style="width:${Math.round(d.bootProgress || 10)}%"></div></div>
      <div style="font-size:12px;color:rgba(255,255,255,.6)">${esc(d.name)} · 正在启动</div>
    </div>`;
  } else {
    let main = '';
    if (d.app === 'settings') main = settingsHTML(d);
    else if (d.app === 'web') main = webHTML(d);
    else if (d.app === 'demo') main = demoAppHTML(d);
    else if (d.app === 'maps') main = mapHTML(d);
    else if (d.app === 'photos') main = photosHTML(d);
    else if (d.app === 'generic') {
      const label = (d.customBundle || 'App').split('.').pop();
      main = `<div class="app-view ${d.dark ? 'dark-app' : ''}">
        <div class="av-nav"><div class="av-back" data-nt-tap="goHome">返回</div></div>
        <div class="av-body" style="align-items:center;justify-content:center;text-align:center">
          <div class="app-icon" style="width:88px;height:88px;border-radius:22px;background:linear-gradient(135deg,#5e5ce6,#bf5af2)"><svg style="width:48px;height:48px"><use href="#i-app"/></svg></div>
          <div style="font-size:22px;font-weight:700;text-transform:capitalize;margin-top:6px">${esc(label)}</div>
          <div class="mono muted small">${esc(d.customBundle || '')}</div>
          <div class="muted small" style="margin-top:8px">已通过「启动应用」拉起</div>
        </div>
      </div>`;
    }
    else main = homeHTML(d, { w, h, land });
    content = main + (d.locked ? lockScreenHTML(d) : '');
    if (d.activeBanner) {
      content += `<div class="push-banner">
        <div class="app-icon" style="width:36px;height:36px;border-radius:9px;background:linear-gradient(135deg,#2c67c5,#7a4fd0);flex-shrink:0"><svg style="width:20px;height:20px"><use href="#i-layers"/></svg></div>
        <div style="flex:1;min-width:0;color:#fff"><div style="font-size:13px;font-weight:600">${esc(d.activeBanner.title || '测试推送')}</div><div style="font-size:12px;opacity:.85;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(d.activeBanner.body || '收到模拟通知')}</div></div>
        <div style="font-size:11px;color:rgba(255,255,255,.6)">现在</div>
      </div>`;
    }
  }
  const fs = FONT_SCALE_MAP[d.fontSize] || 1;
  const scaledContent = `<div style="position:absolute;inset:0;zoom:${fs === 1 ? 1 : fs}">${content}</div>`;
  // Note: when zoom != 1, compensate container inverse-size so it still covers full screen
  const compensated = fs === 1 ? content : `<div style="position:absolute;top:0;left:0;width:${100 / fs}%;height:${100 / fs}%;zoom:${fs}">${content}</div>`;
  const extraOverlays = (d.volume !== undefined ? `<div style="position:absolute;left:14px;top:50%;transform:translateY(-50%);width:34px;height:132px;border-radius:17px;background:rgba(20,20,24,.85);display:flex;flex-direction:column;align-items:center;justify-content:flex-end;padding:5px;z-index:80;pointer-events:none"><div style="width:24px;height:${Math.max(6, (d.volume / 16) * 96)}px;border-radius:12px;background:#fff"></div></div>` : '') +
    (d.typedOverlay ? `<div style="position:absolute;bottom:26px;left:50%;transform:translateX(-50%);max-width:88%;background:rgba(28,28,34,.9);color:#fff;font-size:12px;padding:7px 14px;border-radius:999px;z-index:85;pointer-events:none;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">${esc(d.typedOverlay)}</div>` : '');
  return `<div class="phone-screen ${isA ? 'android' : 'ios'} ${lightCls} ${landscapeCls}" data-screen-dev="${d.id}">
    ${statusBarHTML(d, w)}
    ${compensated}
    ${extraOverlays}
    ${!d.locked && d.state !== 'starting' ? (isA && d.threeBtn ? '<div class="nav-bar-android"><button data-nt-nav="back"><svg><use href="#i-back"/></svg></button><button data-nt-nav="home"><svg><use href="#i-circle"/></svg></button><button data-nt-nav="recents"><svg><use href="#i-rows"/></svg></button></div>' : '<div class="home-indicator"></div>') : '<div class="home-indicator"></div>'}
  </div>`;
}

function phoneBezelHTML(d, opts = {}) {
  const { w, h, land } = logicalSize(d);
  const isA = isAndroidDev(d);
  const sideBtns = (isA && opts.bezelButtons) ? (land ? '' : `
    <div class="bezel-side-btn right" style="top:180px;height:44px" data-hw-key="power" title="电源键"></div>
    <div class="bezel-side-btn left" style="top:165px;height:66px" data-hw-key="volumeUp" title="音量 +"></div>
    <div class="bezel-side-btn left" style="top:240px;height:66px" data-hw-key="volumeDown" title="音量 -"></div>
  `) : '';
  return `<div class="device-bezel ${isA ? 'android' : ''}" data-bezel-dev="${d.id}" style="width:${w + 32}px;height:${h + 32}px;padding:0">
    ${sideBtns}
    <div class="device-bezel-inner" style="width:100%;height:100%;box-sizing:border-box;padding:5px">
      <div style="width:${w}px;height:${h}px;overflow:hidden;border-radius:${isA ? 30 : 42}px">${phoneInnerHTML(d)}</div>
    </div>
  </div>`;
}

// Renders a phone slot with auto-fit scale into available width & height
function phoneSlotHTML(d, opts = {}) {
  if(needsConsent(d)) return '<div class="v2-empty">确认后查看真机画面</div>';
  return `<div class="phone-stage-slot ${opts.slotClass || ''}" data-phone-slot="${d.id}" data-bezel-buttons="${opts.bezelButtons ? 1 : 0}" data-touch-enabled="${opts.touch !== false ? 1 : 0}" style="${opts.style || ''}">
    ${phoneBezelHTML(d, opts)}
  </div>`;
}

/** @param {Document|HTMLElement} root */
function fitPhones(root = document) {
  root.querySelectorAll('[data-phone-slot]').forEach(slot => {
    if(!(slot instanceof HTMLElement)) return;
    const dev = State.devices.find(x => x.id === slot.dataset.phoneSlot);
    if (!dev) return;
    const bezel = slot.querySelector(':scope > .device-bezel');
    if (!(bezel instanceof HTMLElement)) return;
    if (slot.closest('.v2-view')) { Studio.fit(slot, bezel, dev); return; }
    const nat = phoneOuterNatural(dev);
    const cw = slot.clientWidth, ch = slot.clientHeight;
    if (!cw || !ch) return;
    const pad = parseFloat(slot.dataset.pad || '0');
    const s = Math.max(0.08, Math.min((cw - pad * 2) / nat.w, (ch - pad * 2) / nat.h, parseFloat(slot.dataset.maxScale || '1.25')));
    bezel.style.position = 'absolute';
    bezel.style.left = '50%';
    bezel.style.top = '50%';
    bezel.style.transformOrigin = 'center center';
    bezel.style.transform = `translate(-50%, -50%) scale(${s})`;
    slot.dataset.scale = String(s);
  });
  // Fit any plain scaled screens (like chat thumbnail)
  document.querySelectorAll('[data-static-phone]').forEach(box => {
    if(!(box instanceof HTMLElement)) return;
    const w = Number(box.dataset.w || box.clientWidth);
    const dev = State.devices.find(x => x.id === box.dataset.staticPhone);
    if (!dev) return;
    const scr = box.querySelector('.phone-screen');
    if (scr instanceof HTMLElement) scr.style.transform = `scale(${w / 390})`, scr.style.transformOrigin = 'top left';
  });
}
