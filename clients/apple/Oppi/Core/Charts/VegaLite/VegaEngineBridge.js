// The app's side of the Vega engine (`VegaEngine.swift`): evaluated first in a bare
// JSContext, then vega.min.js, vega-lite.min.js and vega-interpreter.js. No DOM, no network,
// no eval: expressions go through vega-interpreter (`ast: true`), data arrives inline, and a
// chart is one synchronous `view.run()`, so no timer ever fires.
//
// Host functions the app defines before evaluating this file:
//   __hostNow()                         milliseconds, for `performance.now`
//   __hostTextWidth(text, size, bold)   the width CoreText gives the app's chart font

(function (global) {
  "use strict";

  // vega-interpreter builds `new Set([Function, eval, setTimeout, setInterval])` while it loads,
  // so the timer names must exist; a synchronous run never calls them.
  function noTimer() { return 0; }
  global.setTimeout = global.setTimeout || noTimer;
  global.clearTimeout = global.clearTimeout || noTimer;
  global.setInterval = global.setInterval || noTimer;
  global.clearInterval = global.clearInterval || noTimer;
  if (typeof global.console === "undefined") {
    var quiet = function () {};
    global.console = { log: quiet, warn: quiet, error: quiet, info: quiet, debug: quiet };
  }
  global.performance = global.performance || { now: function () { return __hostNow(); } };

  // vega-lite 6.5 reads `structuredClone` at module scope. It clones specs and data values:
  // plain objects, arrays and dates.
  function clone(value, seen) {
    if (value === null || typeof value !== "object") return value;
    if (value instanceof Date) return new Date(value.getTime());
    if (value instanceof RegExp) return new RegExp(value.source, value.flags);
    for (var i = 0; i < seen.length; i++) if (seen[i][0] === value) return seen[i][1];
    var out = Array.isArray(value) ? [] : {};
    seen.push([value, out]);
    if (Array.isArray(value)) {
      for (var j = 0; j < value.length; j++) out[j] = clone(value[j], seen);
    } else {
      for (var key in value) {
        if (Object.prototype.hasOwnProperty.call(value, key)) out[key] = clone(value[key], seen);
      }
    }
    return out;
  }
  global.structuredClone = global.structuredClone || function (value) { return clone(value, []); };

  // Date-only ISO text ("2025-09-01", "2025-09", "2025") is local midnight, as the native renderer
  // reads it (VegaLiteDateParser): JavaScript's UTC midnight shows the day before west of Greenwich.
  // Vega parses data dates through Date.parse (vega-util toDate) and formats them in local time.
  var parseDate = Date.parse;
  var dateOnly = /^\s*(\d{4})(?:-(\d{2})(?:-(\d{2}))?)?\s*$/;
  Date.parse = function (text) {
    var match = typeof text === "string" ? dateOnly.exec(text) : null;
    if (match) {
      var month = match[2] ? +match[2] : 1, day = match[3] ? +match[3] : 1;
      if (month < 1 || month > 12 || day < 1 || day > 31) return NaN;
      return new Date(+match[1], month - 1, day).getTime();
    }
    return parseDate.apply(Date, arguments);
  };
})(globalThis);

var OppiVega = (function () {
  "use strict";

  // Text widths from the host, cached by font and text: Vega asks for every label it places,
  // truncates, or packs into a legend, and headless it would otherwise guess 0.8 em a letter.
  var widths = new Map();
  function isBold(item) {
    var weight = item.fontWeight;
    return weight === "bold" || weight === "bolder" || (+weight >= 600);
  }
  function textWidth(item, text) {
    var size = vega.fontSize(item);
    text = text == null ? "" : String(text);
    if (size <= 0 || !text) return 0;
    var bold = isBold(item);
    var key = size + (bold ? "b" : "r") + text;
    var width = widths.get(key);
    if (width === undefined) {
      if (widths.size > 20000) widths.clear();
      width = __hostTextWidth(text, size, bold);
      widths.set(key, width);
    }
    return width;
  }

  // vega-scenegraph's own truncation, with the host's widths: the drawn lines are exactly the
  // ones Vega laid out.
  function truncate(item, text) {
    var limit = +item.limit;
    if (!(limit > 0) || !text.length || textWidth(item, text) < limit) return text;
    var ellipsis = item.ellipsis || "\u2026";
    var lo = 0, hi = text.length, mid;
    limit -= textWidth(item, ellipsis);
    if (item.dir === "rtl") {
      while (lo < hi) {
        mid = (lo + hi) >>> 1;
        if (textWidth(item, text.slice(mid)) > limit) lo = mid + 1; else hi = mid;
      }
      return ellipsis + text.slice(lo);
    }
    while (lo < hi) {
      mid = 1 + ((lo + hi) >>> 1);
      if (textWidth(item, text.slice(0, mid)) < limit) lo = mid; else hi = mid - 1;
    }
    return text.slice(0, lo) + ellipsis;
  }

  function textLines(item) {
    var text = item.text;
    if (item.lineBreak && text && !Array.isArray(text)) text = String(text).split(item.lineBreak);
    var lines = Array.isArray(text) ? text : [text];
    var out = [];
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i] == null ? "" : String(lines[i]).trim();
      out.push(truncate(item, line));
    }
    return out;
  }

  // A compound view lays out its own cells; a single view or layer fills the design width.
  function isCompound(spec) {
    var encoding = spec.encoding || {};
    return !!(spec.facet || spec.repeat || spec.concat || spec.hconcat || spec.vconcat ||
      encoding.row || encoding.column || encoding.facet);
  }

  // Oppi themes every chart, as the native renderer does: the spec's own config, background,
  // padding and autosize give way to the app's.
  function prepare(spec, options) {
    delete spec.config;
    delete spec.background;
    delete spec.padding;
    delete spec.autosize;
    if (!isCompound(spec) && spec.width === undefined) {
      spec.width = options.width;
      spec.autosize = { type: "fit-x", contains: "padding" };
    }
    return spec;
  }

  // Item properties a drawer reads, by kind. Everything else (bounds, mark, context, aria) stays.
  var STYLE = ["fill", "stroke", "opacity", "fillOpacity", "strokeOpacity", "strokeWidth", "strokeDash",
    "strokeDashOffset", "strokeCap", "strokeJoin", "strokeMiterLimit"];
  var TEXT = ["x", "y", "dx", "dy", "radius", "theta", "angle", "align", "baseline", "fontSize", "fontWeight",
    "fontStyle", "lineHeight", "fill", "opacity", "fillOpacity"];

  function copy(out, item, keys) {
    for (var i = 0; i < keys.length; i++) {
      var value = item[keys[i]];
      if (value === undefined || value === null || typeof value === "function") continue;
      if (typeof value === "object" && !Array.isArray(value)) {
        if (!value.gradient) continue;
        value = { gradient: value.gradient, x1: value.x1, y1: value.y1, x2: value.x2, y2: value.y2,
          r1: value.r1, r2: value.r2, stops: value.stops };
      }
      out[keys[i]] = value;
    }
    return out;
  }

  // The tap readout: Vega-Lite's tooltip (Oppi's config turns it on from the encoding), else the
  // datum's own fields.
  function readout(item) {
    var tip = item.tooltip;
    var lines = [];
    if (tip !== undefined && tip !== null && typeof tip === "object") {
      for (var key in tip) {
        if (Object.prototype.hasOwnProperty.call(tip, key)) lines.push(key + ": " + display(tip[key]));
      }
      return lines;
    }
    if (tip !== undefined && tip !== null && tip !== "") return [display(tip)];
    var datum = item.datum;
    if (!datum || typeof datum !== "object") return lines;
    for (var field in datum) {
      if (!Object.prototype.hasOwnProperty.call(datum, field) || field.charAt(0) === "_") continue;
      var value = datum[field];
      if (value === null || typeof value === "object" && !(value instanceof Date)) continue;
      lines.push(field + ": " + display(value));
      if (lines.length >= 8) break;
    }
    return lines;
  }

  function display(value) {
    if (value instanceof Date) {
      var pad = function (n) { return (n < 10 ? "0" : "") + n; };
      return value.getFullYear() + "-" + pad(value.getMonth() + 1) + "-" + pad(value.getDate());
    }
    if (typeof value === "number") return String(Math.round(value * 1000) / 1000);
    return String(value);
  }

  // One SVG path for a mark's item, from Vega's own generators, so curves, symbols and arcs
  // are the ones its renderers draw.
  function itemPath(marktype, item) {
    var d = null;
    vega.Marks[marktype].attr(function (name, value) { if (name === "d") d = value; }, item);
    return d;
  }

  var PATH_ITEMS = { rect: 1, arc: 1, symbol: 1, path: 1, shape: 1 };
  var SERIES = { line: 1, area: 1, trail: 1 };

  // The colour legends of the chart being exported, and per data mark the field its fill or
  // stroke reads through one of their scales: a legend chip hides the marks whose value of
  // that field is the chip's, never marks that merely share its colour.
  var colour = { scales: {}, fields: {} };
  var colourLegendDepth = 0;

  function colourFields(spec) {
    var scales = {}, fields = {};
    (function legends(node) {
      (node.legends || []).forEach(function (legend) {
        if (legend.fill) scales[legend.fill] = 1;
        if (legend.stroke) scales[legend.stroke] = 1;
      });
      (node.marks || []).forEach(legends);
    })(spec);
    (function marks(node) {
      (node.marks || []).forEach(function (m) {
        var encode = m.encode || {};
        ["enter", "update"].forEach(function (set) {
          var channels = encode[set] || {};
          ["fill", "stroke"].forEach(function (channel) {
            var rules = Array.isArray(channels[channel]) ? channels[channel] : [channels[channel]];
            rules.forEach(function (rule) {
              if (m.name && rule && scales[rule.scale] && typeof rule.field === "string") fields[m.name] = rule.field;
            });
          });
        });
        marks(m);
      });
    })(spec);
    return { scales: scales, fields: fields };
  }

  // The legend value a data item stands for, as its legend entry names it.
  function colourKey(node, item) {
    var field = node.name && colour.fields[node.name];
    if (!field || !item || !item.datum) return undefined;
    var value = vega.field(field)(item.datum);
    return value == null ? undefined : display(value);
  }

  function group(item) {
    var out = copy({ x: item.x || 0, y: item.y || 0 }, item, STYLE);
    if (item.width) out.width = item.width;
    if (item.height) out.height = item.height;
    if (item.clip) out.clip = true;
    if (item.cornerRadius) out.cornerRadius = item.cornerRadius;
    if (item.strokeForeground) out.strokeForeground = true;
    // A legend group's datum names its scales: only a fill or stroke colour legend gets chips.
    var scales = item.datum && item.datum.scales;
    var colourLegend = !!(scales && (colour.scales[scales.fill] || colour.scales[scales.stroke]));
    if (colourLegend) colourLegendDepth++;
    var entry = colourLegendDepth > 0 ? legendEntry(item) : null;
    if (entry) out.entry = entry;
    out.marks = (item.items || []).map(mark);
    if (colourLegend) colourLegendDepth--;
    return out;
  }

  // A legend entry is the group holding a legend symbol; the symbol's datum names the value.
  function legendEntry(item) {
    var marks = item.items || [];
    for (var i = 0; i < marks.length; i++) {
      var first = marks[i].role === "legend-symbol" && marks[i].items && marks[i].items[0];
      if (first && first.datum && first.datum.label !== undefined) {
        return { label: String(first.datum.label), value: display(first.datum.value) };
      }
    }
    return null;
  }

  function mark(node) {
    var type = node.marktype;
    var out = { type: type, role: node.role || "" };
    if (node.clip) out.clip = true;
    if (node.zindex) out.zindex = node.zindex;
    if (node.interactive === false) out.interactive = false;
    var items = node.items || [];
    var hit = out.role === "mark" && node.interactive !== false;
    if (type === "group") {
      out.items = items.map(group);
      return out;
    }
    if (SERIES[type]) {
      // One path for the whole mark, styled by its first item, as Vega draws it.
      if (items.length) {
        out.path = itemPath(type, items[0]);
        out.style = copy({}, items[0], STYLE);
        var key = hit ? colourKey(node, items[0]) : undefined;
        if (key !== undefined) out.key = key;
      }
      out.items = hit ? items.map(function (item) {
        return { x: item.x || 0, y: item.y || 0, readout: readout(item) };
      }) : [];
      return out;
    }
    out.items = items.map(function (item) {
      var o;
      if (type === "text") {
        o = copy({ lines: textLines(item) }, item, TEXT);
      } else if (type === "rule") {
        o = copy({ x: item.x || 0, y: item.y || 0 }, item, STYLE);
        o.x2 = item.x2 != null ? item.x2 : o.x;
        o.y2 = item.y2 != null ? item.y2 : o.y;
      } else if (type === "image") {
        o = { x: item.x || 0, y: item.y || 0, width: item.width, height: item.height, url: item.url,
          align: item.align, baseline: item.baseline, aspect: item.aspect !== false, opacity: item.opacity };
      } else if (PATH_ITEMS[type]) {
        o = copy({ x: item.x || 0, y: item.y || 0, path: itemPath(type, item) }, item, STYLE);
        if (item.angle && type !== "rect") o.angle = item.angle;
        if (type === "rect") { o.width = item.width || 0; o.height = item.height || 0; }
        if (type === "arc") {
          o.startAngle = item.startAngle || 0;
          o.endAngle = item.endAngle || 0;
          o.outerRadius = item.outerRadius || 0;
        }
      } else {
        o = { x: item.x || 0, y: item.y || 0 };
      }
      if (hit) {
        o.readout = readout(item);
        var key = colourKey(node, item);
        if (key !== undefined) o.key = key;
      }
      return o;
    });
    return out;
  }

  // `sequence()` capped at the chart's row budget: with `flatten` it is how a spec makes rows of
  // its own, which no input check can count. Vega logs an operator's error and runs on, so the
  // cap is also remembered for `render` to answer with.
  var sequenceLimit = 5000;
  var sequenceOver = null;
  function cappedSequence(original) {
    return function (start, stop, step) {
      var from = arguments.length > 1 ? +start : 0;
      var to = arguments.length > 1 ? +stop : +start;
      var by = arguments.length > 2 ? +step : 1;
      var count = by ? Math.ceil((to - from) / by) : Infinity;
      if (!(count <= sequenceLimit)) {
        sequenceOver = "sequence() makes " + (isFinite(count) ? count.toLocaleString("en-US") : "endless") +
          " values (cap " + sequenceLimit.toLocaleString("en-US") + ")";
        throw new Error(sequenceOver);
      }
      return original.apply(this, arguments);
    };
  }

  function render(specJson, optionsJson) {
    var stage = "compile";
    try {
      var options = JSON.parse(optionsJson);
      var spec = prepare(JSON.parse(specJson), options);
      var warnings = [];
      var logger = vega.logger(vega.Warn);
      logger.warn = function () { warnings.push(Array.prototype.join.call(arguments, " ")); return logger; };
      logger.info = logger.debug = function () { return logger; };
      var t0 = performance.now();
      var compiled = vegaLite.compile(spec, { config: options.config, logger: logger });
      colour = colourFields(compiled.spec);
      colourLegendDepth = 0;
      sequenceLimit = options.maxRows || sequenceLimit;
      sequenceOver = null;
      stage = "parse";
      var t1 = performance.now();
      var runtime = vega.parse(compiled.spec, null, { ast: true });
      var view = new vega.View(runtime, {
        renderer: "none",
        expr: vegaInterpreter.expressionInterpreter,
        logLevel: vega.Error
      });
      stage = "run";
      var t2 = performance.now();
      view.run();
      if (sequenceOver) {
        view.finalize();
        return JSON.stringify({ error: sequenceOver, stage: "run", tooLarge: true });
      }
      stage = "scene";
      var t3 = performance.now();
      var padding = view.padding();
      var root = view.scenegraph().root;
      var out = {
        width: Math.max(0, view._viewWidth + padding.left + padding.right),
        height: Math.max(0, view._viewHeight + padding.top + padding.bottom),
        originX: padding.left + view._origin[0],
        originY: padding.top + view._origin[1],
        root: mark(root),
        warnings: warnings.slice(0, 8)
      };
      view.finalize();
      var t4 = performance.now();
      out.timings = { compile: t1 - t0, parse: t2 - t1, run: t3 - t2, scene: t4 - t3 };
      return JSON.stringify(out);
    } catch (error) {
      if (sequenceOver) return JSON.stringify({ error: sequenceOver, stage: stage, tooLarge: true });
      return JSON.stringify({ error: String(error && error.message || error), stage: stage });
    }
  }

  function install() {
    vega.textMetrics.width = textWidth;
    vega.expressionFunction("sequence", cappedSequence(vega.expressionFunction("sequence")));
    return JSON.stringify({ vega: vega.version, vegaLite: vegaLite.version, interpreter: !!vegaInterpreter });
  }

  return { install: install, render: render };
})();
