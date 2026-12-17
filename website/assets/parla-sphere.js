// <parla-sphere> turns the icon's five pills around a ball on a transparent
// square. Feed .level a normalized amplitude (0–1) from the host recorder. Use the optional
// shaded attribute for the earlier 3D version.
class ParlaSphere extends HTMLElement {
  static observedAttributes = ['shaded', 'paused', 'play'];

  #canvas = document.createElement('canvas');
  #ctx = this.#canvas.getContext('2d');
  #motion = matchMedia('(prefers-reduced-motion: reduce)');
  #resize = new ResizeObserver(() => this.#size());
  #image;
  #frame = 0;
  #last = 0;
  #angle = 0; // radians; 0 is the icon pose
  #levels = [0, 0, 0];
  #speed = .12; // rad/s; eased so the spin speeds up and coasts down smoothly
  #target = 0;

  constructor() {
    super();
    const root = this.attachShadow({ mode: 'open' });
    const style = document.createElement('style');
    style.textContent = ':host{display:inline-block;width:40px;aspect-ratio:1}canvas{display:block;width:100%;height:auto}';
    root.append(style, this.#canvas);
  }

  set level(value) {
    this.#target = Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0;
  }

  connectedCallback() {
    this.#resize.observe(this);
    document.addEventListener('visibilitychange', this.#sync);
    this.#motion.addEventListener('change', this.#sync);
    this.#size();
  }

  disconnectedCallback() {
    this.#resize.disconnect();
    document.removeEventListener('visibilitychange', this.#sync);
    this.#motion.removeEventListener('change', this.#sync);
    cancelAnimationFrame(this.#frame);
  }

  attributeChangedCallback(name) {
    if (name === 'shaded' && this.isConnected) {
      this.#image = null;
      this.#size();
    } else {
      this.#sync();
    }
  }

  #size() {
    const side = Math.min(this.hasAttribute('shaded') ? 420 : 2048, Math.round(this.clientWidth * devicePixelRatio));
    if (side && (this.#canvas.width !== side || this.#canvas.height !== side)) {
      this.#canvas.width = this.#canvas.height = side;
      this.#image = null;
    }
    this.#sync();
  }

  #sync = () => {
    cancelAnimationFrame(this.#frame);
    if (!this.isConnected || document.hidden || !this.clientWidth) return;
    this.#last = 0;
    this.#draw();
    if (!this.hasAttribute('paused') && (!this.#motion.matches || this.hasAttribute('play'))) {
      this.#frame = requestAnimationFrame(this.#tick);
    }
  };

  #tick = now => {
    this.#frame = requestAnimationFrame(this.#tick);
    const interval = this.#image?.width > 320 ? 1000 / 30 : 1000 / 60;
    if (now - this.#last < interval - 1) return;
    const dt = this.#last ? Math.min(.08, (now - this.#last) / 1000) : 0;
    this.#last = now;
    // The centre responds first. The two pairs follow in a short ripple.
    for (let i = 0; i < this.#levels.length; i++) {
      const target = i ? this.#levels[i - 1] : this.#target;
      const tau = i ? .065 : (target > this.#levels[i] ? .052 : .21);
      this.#levels[i] += (target - this.#levels[i]) * (1 - Math.exp(-dt / tau));
    }
    // Slow drift when quiet, clear spin while speaking: faster on the way up, a coast on the way down.
    const speed = .12 + 1.5 * this.#levels[0];
    this.#speed += (speed - this.#speed) * (1 - Math.exp(-dt / (speed > this.#speed ? .25 : .8)));
    this.#angle += dt * this.#speed;
    this.#draw();
  };

  // The logo's pills sit on the equator of a ball turning about its vertical
  // axis, 30° apart. At angle 0 the front five match the icon exactly; a pill
  // turning past 60° thins to nothing at the rim and slips round the back.
  static pill(longitude) {
    const c = Math.cos(longitude);
    // Fitted to the icon: 1, .83 and .62 of the centre pill at 0°, 30° and 60°.
    const scale = 1 - .59 * (1 - c) ** .62;
    const rim = Math.max(0, Math.min(1, (Math.PI / 2 - Math.abs(longitude)) / .42));
    return { x: 235 * Math.sin(longitude), rx: 62 * scale * rim, ry: 268 * scale * (.6 + .4 * rim) };
  }

  #drawGlobe(size) {
    const ctx = this.#ctx;
    const unit = size / 690;
    const spacing = Math.PI / 6;
    const [center, middle, edge] = this.#levels;
    ctx.clearRect(0, 0, size, size);
    ctx.fillStyle = '#fff';
    const pills = [];
    for (let i = 0; i < 12; i++) {
      const longitude = (this.#angle + i * spacing + Math.PI) % (2 * Math.PI) - Math.PI;
      if (Math.abs(longitude) >= Math.PI / 2) continue;
      const pill = ParlaSphere.pill(longitude);
      if (pill.rx * unit < .3) continue;
      // The centre pill answers the voice first; the outer pairs follow.
      const distance = Math.min(2, Math.abs(longitude) / spacing);
      pill.ry *= 1 + .2 * (distance < 1 ? center + (middle - center) * distance : middle + (edge - middle) * (distance - 1));
      pill.depth = Math.abs(longitude);
      pills.push(pill);
    }
    // Back to front. Each nearer pill clears a thin gap in the ones behind
    // it, like the spacing in the icon, so pills at the rim never merge.
    pills.sort((a, b) => b.depth - a.depth);
    for (const { x, rx, ry } of pills) {
      for (const [mode, grow] of [['destination-out', 7], ['source-over', 0]]) {
        ctx.globalCompositeOperation = mode;
        ctx.beginPath();
        ctx.ellipse(size / 2 + x * unit, size / 2, (rx + grow) * unit, (ry + grow) * unit, 0, 0, 2 * Math.PI);
        ctx.fill();
      }
    }
    ctx.globalCompositeOperation = 'source-over';
  }

  #draw() {
    const size = this.#canvas.width;
    if (!this.hasAttribute('shaded')) return this.#drawGlobe(size);
    this.#image ??= this.#ctx.createImageData(size, size);
    ParlaSphere.render(this.#image, this.#angle, this.#levels[0]);
    this.#ctx.putImageData(this.#image, 0, 0);
  }

  // Orthographic projection of the logo's five oblate spheroids. Their
  // common axis turns in a plane tilted towards us, so the faces exchange
  // places without the stack ever disappearing behind the outermost disc.
  static render({ data, width: size }, angle, level) {
    data.fill(0);
    const tilt = .49;
    const depth = tilt * Math.sin(angle);
    const span = Math.sqrt(1 - depth * depth);
    const c = Math.cos(angle) / span;
    const s = Math.sqrt(1 - tilt * tilt) * Math.sin(angle) / span;
    // Allow room for the outside slice at full extension, including its
    // projected face when it tilts towards the camera.
    const scale = size * (.39 + .02 * level);
    const mid = size / 2;
    const radii = [1, .828, .616];
    const thickness = [.24, .195, .154];
    const centers = [0, .44 + .067 * level, .79 + .138 * level];

    // Paint from the far end of the stack. In each projected ellipse (u,v)
    // the front surface is proportional to sqrt(1-u²-v²). Its derivatives
    // give a normal for the studio light, rim and shadow between neighbours.
    for (let j = -2; j <= 2; j++) {
      const i = depth < 0 ? -j : j;
      const k = Math.abs(i);
      const r = radii[k], h = thickness[k];
      const d = Math.sign(i) * centers[k] * span;
      const w = Math.hypot(h * span, r * depth);
      const x0 = mid + scale * d * c, y0 = mid + scale * d * s;
      const dx = scale * Math.hypot(w * c, r * s);
      const dy = scale * Math.hypot(w * s, r * c);
      const left = Math.max(0, Math.floor(x0 - dx));
      const right = Math.min(size, Math.ceil(x0 + dx));
      const top = Math.max(0, Math.floor(y0 - dy));
      const bottom = Math.min(size, Math.ceil(y0 + dy));
      const shear = (r * r - h * h) * span * depth / (w * w);
      const slope = h * r / (w * w);
      const prev = radii[Math.abs(i - 1)], next = radii[Math.abs(i + 1)];
      const border = 2 / (w * scale);
      const du = c / (scale * w), dv = -s / (scale * r);

      for (let y = top; y < bottom; y++) {
        let u = (left + .5 - x0) * du + (y + .5 - y0) * s / (scale * w);
        let v = (left + .5 - x0) * dv + (y + .5 - y0) * c / (scale * r);
        for (let x = left; x < right; x++, u += du, v += dv) {
          const t2 = 1 - u * u - v * v;
          if (t2 < -border) continue;
          // One pixel of coverage at the rim, including at small HUD sizes.
          const a = t2 > border ? 1 : Math.min(1, .5 + .5 * scale * t2 / Math.sqrt(u * u / (w * w) + v * v / (r * r)));
          if (a <= 0) continue;
          const t = Math.sqrt(Math.max(0, t2));
          const nu = slope * u + shear * t;
          const nv = h / w * v;
          const inv = 1 / Math.sqrt(nu * nu + nv * nv + t * t);
          const nx = (nu * c - nv * s) * inv;
          const ny = (nu * s + nv * c) * inv;
          const nz = t * inv;
          const face = (nu * span + t * depth) * inv;
          const neighbour = face < 0 ? prev : next;
          const rim = (1 - nz) ** 3;
          const key = -.48 * nx - .78 * ny + .4 * nz;
          const edge = (h * span * u + r * depth * t) / w;
          const radial = r * Math.sqrt(Math.max(0, 1 - edge * edge));
          const shade = neighbour ? Math.min(1, Math.max(0, (neighbour - radial + .155) * 2.45)) : 0;
          const occlusion = shade * face * face * (.79 - .16 * level);
          const shine = Math.max(0, -.26 * nx - .42 * ny + .868 * nz) ** 16;
          const bounce = Math.max(0, .97 * ny + .2 * nz) ** 8;
          const light = (180 + 74 * key + 28 * nz + 18 * shine + 28 * edge * edge) * (1 - occlusion);
          const value = light + (182 + 24 * key - .84 * light) * rim + 43 * bounce;
          const tint = 3 + (1 - key) * 3 + occlusion * 14;

          const p = (y * size + x) * 4;
          const back = (1 - a) * data[p + 3] / 255;
          const alpha = a + back;
          data[p] = ((value - tint * .18) * a + data[p] * back) / alpha;
          data[p + 1] = ((value - tint * .32) * a + data[p + 1] * back) / alpha;
          data[p + 2] = ((value + tint) * a + data[p + 2] * back) / alpha;
          data[p + 3] = 255 * alpha;
        }
      }
    }
  }
}

customElements.define('parla-sphere', ParlaSphere);
