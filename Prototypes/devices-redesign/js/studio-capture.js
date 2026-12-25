// Freeze the visible mock frame, including app state, before editing. Inline
// computed styles so this also works when the prototype opens via file://.
const Capture = {
  id: '',
  async snapshot(id) {
    const d = devById(id);
    const source = document.querySelector(`.v2-view [data-screen-dev="${id}"]`);
    if (!source) throw Error('设备画面不可用');
    const clone = /** @type {HTMLElement} */ (source.cloneNode(true));
    const nodes = [source, ...source.querySelectorAll('*')];
    const copies = [clone, ...clone.querySelectorAll('*')];
    const defaults = new Map();
    // Cache styles shared by repeated icons and labels by comparing with an
    // unstyled element of the same kind inside the same document.
    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i],
        target = copies[i],
        css = getComputedStyle(node);
      if (!(target instanceof HTMLElement || target instanceof SVGElement)) continue;
      const key = node.tagName;
      if (!defaults.has(key)) {
        const blank = document.createElementNS(node.namespaceURI, node.localName);
        document.body.appendChild(blank);
        const style = getComputedStyle(blank);
        defaults.set(key, Object.fromEntries(Array.from(style, (k) => [k, style.getPropertyValue(k)])));
        blank.remove();
      }
      const base = defaults.get(key);
      target.removeAttribute('style');
      for (const k of Array.from(css)) {
        const value = css.getPropertyValue(k);
        if (
          k.startsWith('--') ||
          k.startsWith('-webkit-') ||
          k.startsWith('animation') ||
          k.startsWith('transition')
        )
          continue;
        if (
          value !== base[k] ||
          [
            'color',
            'display',
            'position',
            'font-family',
            'font-size',
            'box-sizing',
            'stroke',
            'fill',
            'width',
            'height',
          ].includes(k)
        )
          target.style.setProperty(k, value);
      }
    }
    clone.style.borderRadius = '0';
    clone.querySelectorAll('.touch-ripple,.touch-swipe-line').forEach((el) => el.remove());
    const { w, h } = logicalSize(d);
    const canvas = document.createElement('canvas');
    [canvas.width, canvas.height] = framePixels(d);
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${canvas.width}" height="${canvas.height}" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none">
      <defs>${document.querySelector('svg[aria-hidden="true"]').innerHTML}</defs>
      <foreignObject width="100%" height="100%">${new XMLSerializer().serializeToString(clone)}</foreignObject></svg>`;
    const image = new Image();
    image.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svg);
    await image.decode();
    canvas.getContext('2d').drawImage(image, 0, 0);
    canvas.getContext('2d').getImageData(0, 0, 1, 1);
    return canvas;
  },
  async save(id) {
    try {
      downloadCanvas(await this.snapshot(id), devById(id).name + '.png');
      const flash = document.querySelector(`.v2-view [data-screen-dev="${id}"]`);
      if (flash && !matchMedia('(prefers-reduced-motion:reduce)').matches)
        flash.animate([{ boxShadow: 'inset 0 0 0 8px #fff' }, { boxShadow: 'none' }], 210);
      toast('已保存截图', 'camera');
    } catch {
      toast('截图失败，请使用 Chrome 打开原型重试', 'alert');
    }
  },
  async start(id) {
    try {
      const img = await this.snapshot(id);
      if (!document.querySelector(`.v2-view [data-screen-dev="${id}"]`)) return;
      Object.assign(Annot, { img, lines: [], current: null, drawing: false, tool: 'pen' });
      this.id = id;
      renderAll();
    } catch {
      toast('无法冻结画面，请使用 Chrome 打开原型重试', 'alert');
    }
  },
  editor() {
    const buttons = [
      ['crop', '裁剪', 'crop'],
      ['pen', '画笔', 'pen'],
      ['arrow-shape', '箭头', 'arrow'],
      ['rect', '方框', 'rect'],
      ['type', '文字', 'text'],
    ];
    return `<div class="v2-edit"><canvas id="annot-canvas" width="${Annot.img.width}" height="${Annot.img.height}"></canvas></div>
    <div class="v2-tools">${buttons.map(([icon, label, key]) => tool(icon, label, `Annot.tool='${key}';renderAll()`, Annot.tool === key)).join('')}
      <input type="color" title="颜色" value="${Annot.color}" oninput="Annot.color=this.value">
      ${tool('undo', '撤销', 'Annot.lines.pop();redrawAnnotate()')}</div>
    ${Annot.tool === 'text' ? `<input class="inp" aria-label="批注文字" value="${esc(Annot.text)}" oninput="Annot.text=this.value">` : ''}
    <div class="v2-actions"><button class="btn" onclick="Capture.end()">取消</button>
      <button class="btn" onclick="Capture.finish(false)">保存</button>
      <button class="btn primary" onclick="Capture.finish(true)">添加到对话</button></div>`;
  },
  crop(s) {
    const clamp = ([x, y]) => [
      Math.min(Annot.img.width, Math.max(0, x)),
      Math.min(Annot.img.height, Math.max(0, y)),
    ];
    const [a, b] = clamp(s.pts[0]),
      [x, y] = clamp(s.pts.at(-1));
    return [Math.min(x, a), Math.min(y, b), Math.abs(x - a), Math.abs(y - b)].map(Math.round);
  },
  finish(attach) {
    const source = /** @type {HTMLCanvasElement} */ (document.getElementById('annot-canvas'));
    const box = Annot.lines.findLast((s) => s.tool === 'crop');
    const [x, y, w, h] = box ? this.crop(box) : [0, 0, Annot.img.width, Annot.img.height];
    if (!w || !h) return toast('请拖动选择裁剪区域', 'alert');
    redrawAnnotate(true);
    const out = document.createElement('canvas');
    out.width = w;
    out.height = h;
    out.getContext('2d').drawImage(source, x, y, w, h, 0, 0, w, h);
    const d = devById(this.id);
    if (attach) {
      const chip = document.createElement('div');
      chip.className = 'v2-attachment';
      chip.innerHTML = `<img alt="批注截图"><div class="grow">${esc(d.name)} · ${w} × ${h} PNG</div>${tool('x', '移除附件', 'this.parentNode.remove()')}`;
      chip.querySelector('img').src = out.toDataURL();
      document.querySelector('.composer').prepend(chip);
      if (State.inspectorW === 'full') State.inspectorW = 560;
      Studio.immersive = false;
      pushLog('attach', d, {}, '添加批注截图');
      toast('已添加到当前对话草稿');
    } else downloadCanvas(out, d.name + '-批注.png');
    this.end();
  },
  end() {
    this.id = '';
    Annot.img = null;
    Annot.lines = [];
    Annot.current = null;
    Annot.drawing = false;
    renderAll();
  },
};
