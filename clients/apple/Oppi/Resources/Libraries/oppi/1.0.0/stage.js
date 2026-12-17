// oppi/stage: a page-ready three.js stage for sandboxed Oppi HTML pages.
//   import * as THREE from "three";
//   import { stage } from "oppi/stage";
//   const { scene, onFrame, dispose } = stage();
import * as THREE from "three";
import { OrbitControls } from "three/addons/controls/OrbitControls.js";

function parseCSSColor(raw) {
  if (!raw) return null;
  const value = raw.trim();
  if (!value || value.toLowerCase() === "transparent") return null;

  const slashAlpha = /\/\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(%?)\s*\)$/.exec(value);
  if (slashAlpha && parseFloat(slashAlpha[1]) <= 0) return null;

  const rgba =
    /^rgba?\(\s*([0-9.]+)\s*,\s*([0-9.]+)\s*,\s*([0-9.]+)\s*(?:,\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)%?\s*)?\)$/i.exec(
      value,
    );
  if (rgba) {
    if (rgba[4] !== undefined && parseFloat(rgba[4]) <= 0) return null;
    return new THREE.Color().setRGB(
      Math.min(255, parseFloat(rgba[1])) / 255,
      Math.min(255, parseFloat(rgba[2])) / 255,
      Math.min(255, parseFloat(rgba[3])) / 255,
      THREE.SRGBColorSpace,
    );
  }

  const srgb =
    /^color\(\s*srgb\s+([+-]?(?:\d+\.?\d*|\.\d+))\s+([+-]?(?:\d+\.?\d*|\.\d+))\s+([+-]?(?:\d+\.?\d*|\.\d+))(?:\s*\/\s*[^)]+)?\)$/i.exec(
      value,
    );
  if (srgb) {
    return new THREE.Color().setRGB(
      Math.min(1, Math.max(0, parseFloat(srgb[1]))),
      Math.min(1, Math.max(0, parseFloat(srgb[2]))),
      Math.min(1, Math.max(0, parseFloat(srgb[3]))),
      THREE.SRGBColorSpace,
    );
  }

  const hsla =
    /^hsla?\([^,]+,[^,]+,[^,]+,\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)%?\s*\)$/i.exec(value);
  if (hsla && parseFloat(hsla[1]) <= 0) return null;

  const color = new THREE.Color();
  color.r = NaN;
  color.g = NaN;
  color.b = NaN;
  color.setStyle(value, THREE.SRGBColorSpace);
  return Number.isFinite(color.r) && Number.isFinite(color.g) && Number.isFinite(color.b)
    ? color
    : null;
}

function themeFromCSS(el, prefersDark) {
  const cs = getComputedStyle(el);
  const parsedBg = parseCSSColor(cs.backgroundColor);
  const tokens = new Set((cs.colorScheme || "").toLowerCase().split(/\s+/).filter(Boolean));
  const hasDark = tokens.has("dark");
  const hasLight = tokens.has("light");
  const dark = parsedBg
    ? (() => {
        const hsl = {};
        parsedBg.getHSL(hsl, THREE.SRGBColorSpace);
        return hsl.l < 0.5;
      })()
    : hasDark && !hasLight
      ? true
      : hasLight && !hasDark
        ? false
        : prefersDark;
  const background = parsedBg ?? new THREE.Color(dark ? 0x111318 : 0xf7f8fa);
  return { background, dark };
}

export function stage({
  container = document.body,
  fov = 50,
  camera: camPos = [4, 3, 8],
  autoRotate = false,
} = {}) {
  // When mounted on document.body, fill the viewport and turn a default block body into a
  // column flex container so the canvas takes remaining height beside any sibling HUD.
  let bodyFlex = false;
  if (container === document.body) {
    document.documentElement.style.height ||= "100%";
    container.style.margin ||= "0";
    container.style.height ||= "100%";
    if (getComputedStyle(container).display === "block") {
      container.style.display = "flex";
      container.style.flexDirection = "column";
      bodyFlex = true;
    }
  }

  const renderer = new THREE.WebGLRenderer({ antialias: true });
  renderer.setPixelRatio(Math.min(devicePixelRatio || 1, 2));
  const canvas = renderer.domElement;
  canvas.tabIndex = 0;
  canvas.style.cssText =
    "display:block;width:100%;height:100%;touch-action:none;outline:none;user-select:none;-webkit-user-select:none;-webkit-touch-callout:none" +
    (bodyFlex ? ";flex:1 1 0;min-height:0" : "");
  container.appendChild(canvas);

  const scene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(fov, 1, 0.1, 1000);
  camera.position.set(...camPos);

  const hemi = new THREE.HemisphereLight(0xffffff, 0x444444, 1.2);
  const key = new THREE.DirectionalLight(0xffffff, 2.5);
  key.position.set(5, 8, 4);
  scene.add(hemi, key);

  const controls = new OrbitControls(camera, canvas);
  controls.enableDamping = true;
  controls.autoRotate = autoRotate;
  controls.autoRotateSpeed = 2;

  const frameFns = new Set();
  let rafId = 0;
  let lastTime = null;
  let elapsed = 0;
  let interacting = false;
  let dirty = false;
  let rendering = false;
  let disposed = false;

  const tick = (t) => {
    rafId = 0;
    if (disposed) return;
    dirty = false;
    rendering = true;
    let moved = false;
    try {
      const now = typeof t === "number" ? t : performance.now();
      let dt = 0;
      if (document.hidden) {
        lastTime = null;
      } else if (lastTime === null) {
        lastTime = now;
      } else {
        dt = Math.min(Math.max((now - lastTime) / 1000, 0), 0.1);
        lastTime = now;
      }
      elapsed += dt;

      for (const fn of [...frameFns]) {
        if (disposed || !frameFns.has(fn)) continue;
        try {
          fn(dt, elapsed);
        } catch (err) {
          console.error(err);
        }
      }
      if (disposed) return;

      if (!controls.enabled) {
        interacting = false;
      } else {
        moved = controls.update(dt);
      }
      renderer.render(scene, camera);
    } finally {
      rendering = false;
      if (
        !disposed &&
        (dirty ||
          frameFns.size > 0 ||
          (controls.enabled && (interacting || moved || controls.autoRotate)))
      ) {
        rafId = requestAnimationFrame(tick);
      }
    }
  };

  const requestRender = () => {
    if (disposed) return;
    dirty = true;
    if (!rafId && !rendering) {
      lastTime = null;
      rafId = requestAnimationFrame(tick);
    }
  };

  const onVisibilityChange = () => {
    if (!document.hidden) lastTime = null;
  };
  document.addEventListener("visibilitychange", onVisibilityChange);

  const onControlStart = () => {
    if (disposed || !controls.enabled) return;
    interacting = true;
    requestRender();
  };
  const onControlEnd = () => {
    interacting = false;
    if (!disposed && controls.enabled) requestRender();
  };
  controls.addEventListener("start", onControlStart);
  controls.addEventListener("end", onControlEnd);
  controls.addEventListener("change", requestRender);

  const colorSchemeQuery = matchMedia("(prefers-color-scheme: dark)");
  let ownBackground = null;
  const theme = {};
  const applyTheme = () => {
    if (disposed) return;
    const next = themeFromCSS(container, colorSchemeQuery.matches);
    Object.assign(theme, next);
    if (scene.background === null || scene.background === ownBackground) {
      scene.background = next.background;
      ownBackground = next.background;
    }
    hemi.groundColor.set(next.dark ? 0x222233 : 0x888899);
    requestRender();
  };
  applyTheme();
  colorSchemeQuery.addEventListener("change", applyTheme);

  const resize = () => {
    if (disposed) return;
    const rect = canvas.getBoundingClientRect();
    const isBody = container === document.body;
    const w = Math.round(rect.width) || canvas.clientWidth || (isBody ? innerWidth : 0);
    const h = Math.round(rect.height) || canvas.clientHeight || (isBody ? innerHeight : 0);
    if (w <= 0 || h <= 0) return;
    renderer.setPixelRatio(Math.min(devicePixelRatio || 1, 2));
    renderer.setSize(w, h, false);
    camera.aspect = w / h;
    camera.updateProjectionMatrix();
    requestRender();
  };
  const resizeObserver = new ResizeObserver(resize);
  resizeObserver.observe(canvas);
  resize();

  const onFrame = (fn) => {
    if (disposed) return () => {};
    frameFns.add(fn);
    requestRender();
    return () => {
      frameFns.delete(fn);
    };
  };

  const dispose = () => {
    if (disposed) return;
    disposed = true;
    if (rafId) {
      cancelAnimationFrame(rafId);
      rafId = 0;
    }
    resizeObserver.disconnect();
    colorSchemeQuery.removeEventListener("change", applyTheme);
    document.removeEventListener("visibilitychange", onVisibilityChange);
    controls.removeEventListener("start", onControlStart);
    controls.removeEventListener("end", onControlEnd);
    controls.removeEventListener("change", requestRender);
    frameFns.clear();
    controls.dispose();
    renderer.dispose();
    canvas.remove();
  };

  return {
    THREE,
    scene,
    camera,
    renderer,
    controls,
    theme,
    onFrame,
    render: requestRender,
    dispose,
  };
}
