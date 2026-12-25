// Prototype data: mirrors VPMobileInventory / VPMobileDevice / VPMobileAction (Proto/veil/vp/v1/device.proto)

const HINTS = {
  adb: '在 Android Studio 的 SDK 管理器中安装 Android SDK Platform-Tools，或将 ANDROID_HOME 指向 SDK 目录。',
  avd: '在 Android Studio 的设备管理器中创建虚拟设备。',
  emulator: '在 Android Studio 的 SDK 工具中安装 Android Emulator。',
  xcode: '安装并打开一次 Xcode，在设置的“位置”中选择它的命令行工具。',
  runtime: '在 Xcode 设置的“组件”中安装 iOS 模拟器运行时。',
  devicectl: '请检查当前选择的 Xcode 和 Device Hub 的设备支持。',
  developer: '在设备的“隐私与安全性”中开启开发者模式。',
  diskImage: '连接 Xcode 并等待开发者磁盘映像挂载完成。',
  locked: '请解锁设备后重试。',
  pairing: '在 Xcode 中配对，并在设备上确认信任。',
  offline: '请重新连接设备并刷新。',
  unauthorized: '解锁设备并确认允许调试。',
  ready: '就绪', starting: '启动中', stopped: '已关机', unavailable: '不可用',
};

const KIND_TITLES = {
  simulator: 'iOS 模拟器',
  ios: 'iPhone 与 iPad',
  avd: 'Android 虚拟设备',
  emulator: 'Android 模拟器',
  android: 'Android 真机',
};

const KIND_ORDER = ['simulator', 'ios', 'emulator', 'avd', 'android'];

const IOS_APPS = [
  { id: 'appstore', name: 'App Store', grad: 'linear-gradient(135deg,#1fb6ff,#1368ef)', glyph: 'A', monoGlyph: true },
  { id: 'maps', name: '地图', grad: 'linear-gradient(135deg,#56d364,#2ea043)', icon: 'pin-map' },
  { id: 'photos', name: '照片', grad: 'linear-gradient(135deg,#ffffff,#eef0f5)', icon: 'sun', iconColor: '#ff3b30' },
  { id: 'camera', name: '相机', grad: 'linear-gradient(135deg,#4a4d55,#202227)', icon: 'camera' },
  { id: 'clock', name: '时钟', grad: 'linear-gradient(135deg,#232326,#050506)', icon: 'clock' },
  { id: 'weather', name: '天气', grad: 'linear-gradient(135deg,#2a86ff,#1655d9)', icon: 'sun' },
  { id: 'notes', name: '备忘录', grad: 'linear-gradient(180deg,#f7c948 22%,#fff 22%,#fff 100%)', icon: 'pen', iconColor: '#555' },
  { id: 'settings', name: '设置', grad: 'linear-gradient(135deg,#a7abb3,#7c8088)', icon: 'settings' },
  { id: 'demo', name: 'Veil Demo', grad: 'linear-gradient(135deg,#2c67c5,#7a4fd0)', icon: 'layers', bundle: 'com.veil.demo' },
  { id: 'music', name: '音乐', grad: 'linear-gradient(135deg,#ff6b8b,#fa2434)', icon: 'music' },
];

const IOS_DOCK = [
  { id: 'phone', name: '电话', grad: 'linear-gradient(135deg,#5be584,#1fc84b)', icon: 'call' },
  { id: 'web', name: 'Safari', grad: 'linear-gradient(135deg,#4fc3ff,#1378f2)', icon: 'globe' },
  { id: 'messages', name: '信息', grad: 'linear-gradient(135deg,#62e36e,#28c743)', svgChat: true },
  { id: 'wallet', name: '钱包', grad: 'linear-gradient(135deg,#3a3d45,#15161a)', icon: 'card' },
];

const ANDROID_APPS = [
  { id: 'settings', name: '设置', grad: 'linear-gradient(135deg,#8fa3b8,#5b6b7c)', icon: 'settings' },
  { id: 'maps', name: '地图', grad: 'linear-gradient(135deg,#56d364,#2ea043)', icon: 'pin-map' },
  { id: 'photos', name: '相册', grad: 'linear-gradient(135deg,#ffffff,#eef0f5)', icon: 'sun', iconColor: '#e91e63' },
  { id: 'demo', name: 'Veil Demo', grad: 'linear-gradient(135deg,#2c67c5,#7a4fd0)', icon: 'layers', bundle: 'com.veil.demo' },
];

const ANDROID_EXTRA = [
  { id: 'calendar', name: '日历', grad: 'linear-gradient(180deg,#e53935 26%,#fff 26%)', icon: 'clock', iconColor: '#444' },
  { id: 'clock', name: '时钟', grad: 'linear-gradient(135deg,#37474f,#1c2833)', icon: 'clock' },
  { id: 'music', name: '音乐', grad: 'linear-gradient(135deg,#ff6b8b,#fa2434)', icon: 'music' },
  { id: 'play', name: 'Play 商店', grad: 'linear-gradient(135deg,#ffffff,#e8f0fe)', icon: 'playstore', iconColor: '#01875f' },
  { id: 'camera', name: '相机', grad: 'linear-gradient(135deg,#4a4d55,#202227)', icon: 'camera' },
  { id: 'chrome', name: 'Chrome', grad: 'linear-gradient(135deg,#ffffff,#f1f3f4)', chromeSvg: true },
  { id: 'call', name: '电话', grad: 'linear-gradient(135deg,#5be584,#1fc84b)', icon: 'call' },
];

function makeDevice(o) {
  const isAndroid = o.kind === 'android' || o.kind === 'emulator' || o.kind === 'avd';
  const isTablet = o.name.startsWith('iPad');
  return Object.assign({
    id: o.id,
    kind: o.kind,
    name: o.name,
    version: o.version || '27.3',
    state: o.state || 'stopped',
    owned: !!o.owned,
    issues: o.issues || [],
    memoryBytes: o.memoryBytes || 0,
    frameW: isTablet ? 1668 : (isAndroid ? 1080 : 1170),
    frameH: isTablet ? 2388 : (isAndroid ? 2400 : 2532),
    // Simulated runtime screen state
    dark: true,
    fontSize: 'normal',
    rotation: 0,           // 0..3 quarter turns for Android; 'free' auto state kept in rotationAuto
    rotationAuto: true,
    wifiOn: true,
    dataOn: true,
    location: null,
    locked: false,
    app: 'home',
    url: 'https://developer.apple.com',
    counter: 3,
    badges: {},
    notifications: [],
    photos: [],
    perms: { location: 'reset', photos: 'grant', 'photos-add': 'reset', calendar: 'reset', contacts: 'reset', reminders: 'reset' },
    bootProgress: 0,
    lastActive: Date.now(),
    controller: false,
    agentThreadID: '',
    agentName: '',
    grantedUntil: 0,
    previewFailed: false,
    detached: false,
    floatPos: null,
    portForwards: [],
  }, o);
}

function initialDevices() {
  return [
    makeDevice({
      id: 'sim-18pro', kind: 'simulator', name: 'iPhone 18 Pro', version: '27.3',
      state: 'ready', owned: true, memoryBytes: 3.42e9, controller: true, dark: true, app: 'home',
    }),
    makeDevice({
      id: 'emu-pixel9', kind: 'emulator', name: 'Pixel 9 Pro', version: 'Android 16',
      state: 'ready', owned: true, memoryBytes: 4.18e9, controller: false,
      agentThreadID: 'thread_codex_92f1', agentName: 'Codex', dark: true, app: 'demo',
      portForwards: [3000],
    }),
    makeDevice({
      id: 'ios-luoyuan', kind: 'ios', name: '罗渊的 iPhone', version: '26.2',
      state: 'unavailable', owned: false, issues: ['offline', 'diskImage'],
    }),
    makeDevice({
      id: 'and-pixel10', kind: 'android', name: 'Pixel 10（USB）', version: 'Android 16',
      state: 'ready', owned: false, memoryBytes: 0, dark: false, app: 'home',
    }),
    // Stopped iOS simulators matching screenshot
    ...['iPad (A16)', 'iPad Air 11-inch (M4)', 'iPad Air 13-inch (M4)', 'iPad Pro 11-inch (M5)',
        'iPad Pro 13-inch (M5)', 'iPad mini (A20 Pro)', 'iPhone 17', 'iPhone 17e',
        'iPhone 17 Pro Max', 'iPhone Air', 'iPhone Duo'].map((name, i) => makeDevice({
      id: 'sim-off-' + i, kind: 'simulator', name, version: '27.3', state: 'stopped',
    })),
    makeDevice({ id: 'avd-tab', kind: 'avd', name: 'Pixel_Tablet_API_36', version: 'Android 16', state: 'stopped' }),
    makeDevice({ id: 'avd-8', kind: 'avd', name: 'Pixel_8_API_35', version: 'Android 15', state: 'stopped' }),
  ];
}

// MobileOperation proto names for protocol inspector
const OP_PROTO = {
  boot: 'MOBILE_OPERATION_BOOT', shutdown: 'MOBILE_OPERATION_SHUTDOWN',
  tap: 'MOBILE_OPERATION_TAP', swipe: 'MOBILE_OPERATION_SWIPE',
  home: 'MOBILE_OPERATION_HOME', back: 'MOBILE_OPERATION_BACK', recents: 'MOBILE_OPERATION_RECENTS',
  appearanceLight: 'MOBILE_OPERATION_APPEARANCE_LIGHT', appearanceDark: 'MOBILE_OPERATION_APPEARANCE_DARK',
  openURL: 'MOBILE_OPERATION_OPEN_URL', text: 'MOBILE_OPERATION_TEXT',
  launch: 'MOBILE_OPERATION_LAUNCH', install: 'MOBILE_OPERATION_INSTALL',
  reverse: 'MOBILE_OPERATION_REVERSE', reverseRemove: 'MOBILE_OPERATION_REVERSE_REMOVE',
  release: 'MOBILE_OPERATION_RELEASE', media: 'MOBILE_OPERATION_MEDIA',
  grant: 'MOBILE_OPERATION_GRANT', takeover: 'MOBILE_OPERATION_TAKEOVER',
  fontSize: 'MOBILE_OPERATION_FONT_SIZE', setLocation: 'MOBILE_OPERATION_SET_LOCATION',
  clearLocation: 'MOBILE_OPERATION_CLEAR_LOCATION', rotation: 'MOBILE_OPERATION_ROTATION',
  network: 'MOBILE_OPERATION_NETWORK', testPush: 'MOBILE_OPERATION_TEST_PUSH',
  appPermission: 'MOBILE_OPERATION_APP_PERMISSION', terminate: 'MOBILE_OPERATION_TERMINATE',
  hardwareKey: 'MOBILE_OPERATION_HARDWARE_KEY', pasteText: 'MOBILE_OPERATION_PASTE_TEXT',
};

const FONT_SCALE_MAP = { small: 0.9, normal: 1, large: 1.12, accessibility: 1.26 };
const PERM_LABEL = {
  location: '位置', photos: '照片', 'photos-add': '仅添加照片', calendar: '日历', contacts: '通讯录', reminders: '提醒事项',
};
const PERM_DECISION_LABEL = { reset: '下次询问', grant: '允许', revoke: '拒绝' };
