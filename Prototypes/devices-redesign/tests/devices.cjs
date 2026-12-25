const { before, after, test } = require('node:test');
const assert = require('node:assert/strict');
const { chromium } = require('playwright-core');
const { pathToFileURL } = require('node:url');
const path = require('node:path');
let browser;
before(async () => {
  browser = await chromium.launch({
    executablePath: process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  });
});
after(() => browser.close());
async function open(t, query = '') {
  const p = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  const errors = [];
  p.on('pageerror', (e) => errors.push(e.message));
  t.after(async () => {
    await p.close();
    assert.deepEqual(errors, []);
  });
  p.setDefaultTimeout(2500);
  await p.goto(pathToFileURL(path.resolve(__dirname, '../index.html')) + '?clean=1&' + query);
  return p;
}
const button = (p, name) => p.getByRole('button', { name, exact: true }).first().click();
const scenario = async (p, name) => {
  await p.click('#ps-scenario-btn');
  await p.locator('.menu-item').filter({ hasText: name }).first().click();
};
test('A v2 fits the screen above tools at all widths, with no repeated devices', async (t) => {
  const p = await open(t);
  assert.equal(await p.locator('#ps-tabs .active').innerText(), 'A v2');
  for (const w of ['380', '480', '560', '760', 'full']) {
    await p.click('[data-w="' + w + '"]');
    if (w === '380') await button(p, '控制面板');
    await p.waitForTimeout(300);
    const screen = await p.locator('#inspector .phone-screen').boundingBox();
    const tools = await p.locator('.v2-tools').boundingBox();
    const area = await p.locator('.v2-stage').boundingBox();
    assert.ok(screen.y + screen.height <= tools.y && screen.y >= area.y);
    assert.ok(screen.x >= area.x && screen.x + screen.width <= area.x + area.width);
    assert.equal(await p.locator('.v2-root').evaluate((el) => el.scrollWidth - el.clientWidth), 0);
  }
  assert.equal(await p.locator('[data-row="sim-18pro"]').count(), 1);
  await button(p, '沉浸查看');
  await p.keyboard.press('Escape');
  assert.ok(await p.locator('.v2-list').isVisible());
});
test('search, startup and manual selection win over a late first frame', async (t) => {
  const p = await open(t);
  await button(p, '切换设备');
  await p.getByPlaceholder('搜索设备或系统版本').fill('iPad mini');
  await p.keyboard.press('Enter');
  await button(p, '启动');
  await p.getByText('正在启动', { exact: true }).waitFor();
  await button(p, '切换设备');
  await p.locator('[data-row="sim-18pro"] .v2-select').click();
  await p.waitForTimeout(2100);
  assert.ok(await p.locator('#inspector [data-screen-dev="sim-18pro"]').isVisible());
});
test('physical access needs consent, agent control blocks input, failure requires retry', async (t) => {
  const p = await open(t, 'w=full');
  await p.locator('[data-row="and-pixel10"] .v2-select').click();
  await button(p, '取消');
  assert.equal(await p.locator('#inspector [data-screen-dev="and-pixel10"]').count(), 0);
  await p.locator('[data-row="emu-pixel9"] .v2-select').click();
  await button(p, '接管');
  await button(p, '主屏幕');
  await scenario(p, '连接中断');
  await button(p, '重试');
  await scenario(p, '智能体开始');
  assert.ok(await p.getByRole('button', { name: '主屏幕', exact: true }).first().isDisabled());
});
test('crop and annotate a frozen frame, attach without sending', async (t) => {
  const p = await open(t);
  await button(p, '批注');
  await button(p, '裁剪');
  const r = await p.locator('#annot-canvas').boundingBox();
  await p.mouse.move(r.x + 10, r.y + 30);
  await p.mouse.down();
  await p.mouse.move(r.x + r.width - 10, r.y + r.height / 2, { steps: 6 });
  await p.mouse.up();
  await button(p, '添加到对话');
  const size = await p.locator('.composer img').evaluate((img) => [img.naturalWidth, img.naturalHeight]);
  assert.ok(size[0] > 0 && size[0] < 1170 && size[1] < 1266);
  assert.match(await p.locator('.composer').innerText(), /iPhone 18 Pro/);
});
test('two floating devices stay independent, closing the first preserves current selection', async (t) => {
  const p = await open(t, 'w=full');
  await button(p, '在浮窗中打开');
  await button(p, '置顶');
  await p.locator('[data-row="emu-pixel9"] .v2-select').click();
  await button(p, '在浮窗中打开');
  assert.equal(await p.locator('.float-win').count(), 2);
  await p.locator('[data-float-win="sim-18pro"] [aria-label="关闭浮窗"]').click();
  await button(p, '放回检查器');
  assert.ok(await p.locator('#inspector [data-screen-dev="emu-pixel9"]').isVisible());
});
test('zoom and pan stay local, reset restores the fitted phone', async (t) => {
  const p = await open(t);
  const screen = p.locator('#inspector .phone-screen');
  const before = await screen.boundingBox();
  await button(p, '更多');
  await button(p, '放大');
  const after = await screen.boundingBox();
  assert.ok(after.width > before.width);
  await p.mouse.move(before.x + 70, before.y + 120);
  await p.keyboard.down('Space');
  await p.mouse.down();
  await p.mouse.move(before.x + 70, before.y + 160, { steps: 4 });
  await p.mouse.up();
  await p.keyboard.up('Space');
  assert.ok((await screen.boundingBox()).y > after.y + 30);
  await p.keyboard.press('Meta+0');
  assert.equal((await screen.boundingBox()).width, before.width);
});
test('simulated agent actions appear in history, takeover revokes a hidden grant', async (t) => {
  const p = await open(t, 'w=full');
  await p.getByText('授权给当前线程', { exact: true }).click();
  await button(p, '授权 15 分钟');
  await p
    .getByText(/授权剩余/)
    .first()
    .waitFor();
  await scenario(p, '智能体开始');
  await p.getByText('最近活动', { exact: true }).click();
  await p
    .getByText(/智能体.*启动应用/)
    .first()
    .waitFor();
  await button(p, '接管');
  await p.getByText('授权给当前线程', { exact: true }).waitFor();
  await scenario(p, '空闲');
  await button(p, '继续使用');
  await scenario(p, '移除当前');
  assert.equal(await p.locator('[data-row="sim-18pro"]').count(), 0);
  await scenario(p, '无可用设备');
  await p.getByText(/没有可用设备/).waitFor();
});
test('rotated Android fills its bezel, taps stay in landscape coordinates, reduced motion works', async (t) => {
  const p = await open(t, 'w=full');
  await p.emulateMedia({ reducedMotion: 'reduce' });
  await p.locator('[data-row="emu-pixel9"] .v2-select').click();
  await button(p, '接管');
  await button(p, '旋转');
  const screen = p.locator('#inspector .phone-screen');
  const r = await screen.boundingBox();
  assert.ok(Math.abs(r.width / r.height - 2400 / 1080) < 0.005);
  await p.mouse.click(r.x + r.width * 0.9, r.y + r.height * 0.3);
  await p.click('#ps-state-btn');
  assert.match(await p.locator('.state-body').innerText(), /"x":21\d\d/);
});
test('reconnecting a physical iPhone never bypasses consent', async (t) => {
  const p = await open(t, 'w=full');
  await scenario(p, '上线就绪');
  await p.locator('[data-row="ios-luoyuan"] .v2-select').click();
  await button(p, '查看画面');
  await scenario(p, '回到离线');
  await scenario(p, '上线就绪');
  assert.equal(await p.locator('#inspector [data-screen-dev="ios-luoyuan"]').count(), 0);
  await p.locator('[data-row="ios-luoyuan"] .v2-select').click();
  await button(p, '取消');
});
test('ADB recovery keeps USB physical, immersive picker remains usable', async (t) => {
  const p = await open(t, 'w=full');
  await scenario(p, '模拟缺少 ADB');
  await scenario(p, '恢复 Android');
  await p.locator('[data-row="and-pixel10"] .v2-select').click();
  await button(p, '取消');
  await button(p, '沉浸查看');
  await p.mouse.move(720, 55);
  await button(p, '切换设备');
  await p.locator('[data-row="emu-pixel9"] .v2-select').click();
  assert.ok(await p.locator('#inspector [data-screen-dev="emu-pixel9"]').isVisible());
});
test('idle countdown respects activity and only shuts down managed simulators', async (t) => {
  const p = await open(t, 'w=full');
  await p.clock.install();
  await p.clock.fastForward(14 * 60000 + 2000);
  await button(p, '切换外观');
  await p.clock.fastForward(61000);
  assert.ok(await p.locator('#inspector [data-screen-dev="sim-18pro"]').isVisible());
  await p.clock.fastForward(14 * 60000);
  await p.getByRole('button', { name: '启动', exact: true }).waitFor();
  await p.locator('[data-row="and-pixel10"] .v2-select').click();
  await button(p, '取消');
});
test('legacy comparisons still open and keep physical previews private', async (t) => {
  const p = await open(t);
  for (const v of ['A', 'B', 'C', 'A2']) {
    await p.click('[data-v="' + v + '"]');
    assert.ok(await p.locator('#inspector [data-screen-dev="sim-18pro"]').first().isVisible());
    assert.equal(await p.locator('#inspector [data-screen-dev="and-pixel10"]').count(), 0);
  }
});
test('a draft stays intact and sensitive command arguments stay out of activity', async (t) => {
  const p = await open(t);
  await p.getByLabel('对话草稿').fill('这里需要调整');
  await button(p, '控制面板');
  await button(p, '应用');
  await p.locator('.cmd-composer select').selectOption('pasteText');
  await p.locator('.cmd-composer input').fill('private-paste');
  await button(p, '发送');
  await p.click('#ps-state-btn');
  assert.doesNotMatch(await p.locator('.state-body').innerText(), /private-paste/);
  assert.equal(await p.getByLabel('对话草稿').inputValue(), '这里需要调整');
});
test('a viewer in another window keeps input until explicitly returned', async (t) => {
  const p = await open(t, 'w=full');
  await scenario(p, '其他窗口');
  await p.getByText('其他窗口控制中', { exact: true }).first().waitFor();
  assert.ok(await p.getByRole('button', { name: '切换外观' }).isDisabled());
  await button(p, '显示控制窗口');
  await p.locator('.float-win').waitFor();
  await button(p, '放回检查器');
  assert.ok(await p.getByRole('button', { name: '切换外观' }).isEnabled());
});
test('an imported media file is confirmed, the capture downloads as a full-resolution PNG', async (t) => {
  const p = await open(t, 'w=full');
  await button(p, '应用');
  const choosing = p.waitForEvent('filechooser');
  await p.getByText('安装应用或导入媒体', { exact: true }).click();
  await (
    await choosing
  ).setFiles({ name: "today's photo.png", mimeType: 'image/png', buffer: Buffer.alloc(8) });
  await button(p, '导入媒体');
  const downloading = p.waitForEvent('download');
  await button(p, '保存截图');
  const download = await downloading;
  const png = await require('node:fs/promises').readFile(await download.path());
  assert.deepEqual([png.readUInt32BE(16), png.readUInt32BE(20)], [1170, 2532]);
});
