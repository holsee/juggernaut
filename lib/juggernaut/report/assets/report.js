(function () {
  "use strict";

  var D = JSON.parse(document.getElementById("juggernaut-data").textContent);
  var O = D.overview;
  var byHash = {};
  D.mutants.forEach(function (m) { byHash[m.hash] = m; });

  // ---------- helpers ----------
  function esc(v) {
    return String(v == null ? "" : v)
      .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;").replace(/'/g, "&#39;");
  }
  function dur(ms) {
    if (ms == null) return "-";
    if (ms < 1000) return ms + " ms";
    if (ms < 59950) return (ms / 1000).toFixed(1) + " s";
    var s = Math.floor((ms + 500) / 1000);
    var r = s % 60;
    return Math.floor(s / 60) + " min " + (r < 10 ? "0" : "") + r + " s";
  }
  function pct(v) { return v == null ? "-" : Number(v).toFixed(1) + "%"; }
  function num(v) { return v == null ? "-" : String(v); }
  function plural(n, one, many) { return n + " " + (n === 1 ? one : many); }
  function label(s) { return String(s == null ? "" : s).replace(/_/g, " "); }
  function chip(cls, text) { return '<span class="chip ' + esc(cls) + '"><i></i>' + esc(text) + "</span>"; }
  function statusChip(shown) { return chip(shown, label(shown)); }
  function tag(cls, text) { return '<span class="chip ' + esc(cls) + '">' + esc(text) + "</span>"; }
  function card(title, body, basis) {
    return '<div class="card"><h2>' + esc(title) +
      (basis ? '<span class="basis">' + esc(basis) + "</span>" : "") + "</h2>" + body + "</div>";
  }
  // The mutants no other tile counts (killed, survived and no coverage have their own).
  function unscored(c) {
    var parts = [["ignored", "ignored"], ["equivalent", "equivalent"], ["compile_error", "not compiling"],
      ["unproven", "unproven"], ["harness_error", "harness errors"], ["pending", "not run"]].filter(function (p) { return c[p[0]]; });
    return parts.length ? parts.map(function (p) { return num(c[p[0]]) + " " + p[1]; }).join(" · ") : "all scored";
  }
  function tile(lbl, value, sub, id) {
    return '<div class="tile"' + (id ? ' id="' + esc(id) + '"' : "") + '><div class="label">' + esc(lbl) +
      '</div><div class="value">' + esc(value) + "</div>" + (sub ? '<div class="sub">' + esc(sub) + "</div>" : "") + "</div>";
  }
  function table(head, rows, empty) {
    if (!rows.length) return '<p class="empty">' + esc(empty || "none") + "</p>";
    return '<div class="table-wrap"><table><thead><tr>' + head.map(function (h) {
      var n = h.charAt(0) === "#";
      return "<th" + (n ? ' class="num"' : "") + ">" + esc(n ? h.slice(1) : h) + "</th>";
    }).join("") + "</tr></thead><tbody>" + rows.join("") + "</tbody></table></div>";
  }
  function td(v, cls) { return "<td" + (cls ? ' class="' + cls + '"' : "") + "><div class=\"cv\">" + v + "</div></td>"; }
  function mutantLink(id) {
    var h = id.split(":").pop();
    return '<a class="mono" href="#inspector/' + esc(h) + '">' + esc(id) + "</a>";
  }
  function shortFn(fn) { var p = fn.split("."); return p[p.length - 1]; }
  function hbars(rows, max) {
    if (!rows.length) return '<p class="empty">none recorded</p>';
    return '<div class="hbars">' + rows.map(function (r) {
      var w = max > 0 ? Math.max(0, Math.min(100, (r.value / max) * 100)) : 0;
      return '<div class="k">' + esc(r.key) + '</div><div class="bar" data-tip="' + esc(r.tip || "") +
        '"><span style="width:' + w.toFixed(2) + '%"></span></div><div class="v">' + esc(r.text) + "</div>";
    }).join("") + "</div>";
  }

  // Each cell names its column, so a narrow screen can show rows as cards (CSS).
  function labelTables(el) {
    Array.prototype.forEach.call(el.querySelectorAll(".table-wrap table"), function (t) {
      var heads = Array.prototype.map.call(t.querySelectorAll("thead th"), function (th) { return th.textContent; });
      Array.prototype.forEach.call(t.querySelectorAll("tbody tr"), function (tr) {
        Array.prototype.forEach.call(tr.children, function (cell, i) { if (heads[i]) cell.setAttribute("data-label", heads[i]); });
      });
    });
  }

  // ---------- theme ----------
  var root = document.documentElement;
  var themeBtn = document.getElementById("theme");
  var forced = (new URLSearchParams(location.search)).get("theme");
  function store(k, v) { try { if (v == null) localStorage.removeItem(k); else localStorage.setItem(k, v); } catch (e) { /* no storage */ } }
  function load(k) { try { return localStorage.getItem(k); } catch (e) { return null; } }
  function applyTheme(t) {
    if (t === "light" || t === "dark") root.setAttribute("data-theme", t); else root.removeAttribute("data-theme");
    themeBtn.textContent = t === "light" ? "Light" : t === "dark" ? "Dark" : "Auto";
  }
  var theme = forced || load("juggernaut-theme") || "auto";
  applyTheme(theme);
  themeBtn.addEventListener("click", function () {
    theme = theme === "auto" ? "light" : theme === "light" ? "dark" : "auto";
    store("juggernaut-theme", theme === "auto" ? null : theme);
    applyTheme(theme);
  });

  // ---------- tooltip ----------
  var tip = document.getElementById("tip");
  document.addEventListener("mousemove", function (e) {
    var t = e.target.closest ? e.target.closest("[data-tip]") : null;
    var text = t && t.getAttribute("data-tip");
    if (!text) { tip.hidden = true; return; }
    tip.textContent = text;
    tip.hidden = false;
    var x = Math.min(e.clientX + 12, window.innerWidth - tip.offsetWidth - 8);
    var y = e.clientY + 14 + tip.offsetHeight > window.innerHeight ? e.clientY - tip.offsetHeight - 10 : e.clientY + 14;
    tip.style.left = Math.max(8, x) + "px";
    tip.style.top = y + "px";
  });

  // ---------- charts ----------
  // A trend line over runs: values may hold nulls (gaps). One hover column per run.
  function spark(points, field, fmt) {
    var vals = points.map(function (p) { return p[field]; });
    var present = vals.filter(function (v) { return v != null; });
    var W = 200, H = 40;
    if (!present.length) return '<p class="empty">not recorded</p>';
    var lo = Math.min.apply(null, present), hi = Math.max.apply(null, present);
    var n = points.length;
    var x = function (i) { return n === 1 ? W / 2 : (i / (n - 1)) * W; };
    var y = function (v) { return hi === lo ? H / 2 : H - 3 - ((v - lo) / (hi - lo)) * (H - 6); };
    var segs = [], cur = [];
    vals.forEach(function (v, i) {
      if (v == null) { if (cur.length) segs.push(cur); cur = []; } else cur.push(x(i).toFixed(1) + "," + y(v).toFixed(1));
    });
    if (cur.length) segs.push(cur);
    var lines = segs.map(function (s) {
      return s.length === 1
        ? '<line class="line" vector-effect="non-scaling-stroke" x1="' + s[0].split(",")[0] + '" y1="' + s[0].split(",")[1] +
          '" x2="' + (Number(s[0].split(",")[0]) + 0.01) + '" y2="' + s[0].split(",")[1] + '" style="stroke-width:6"/>'
        : '<polyline class="line" vector-effect="non-scaling-stroke" points="' + s.join(" ") + '"/>';
    }).join("");
    var colW = W / n;
    var hits = points.map(function (p, i) {
      var t = (p.run_id || "?") + " · " + (p.commit || "no commit") + (p.dirty ? "+dirty" : "") + " · " +
        (p.lane || "?") + " · " + (vals[i] == null ? "not recorded" : fmt(vals[i]));
      // The column around a point, clipped to the plot so the end columns stay inside it.
      var x0 = Math.max(0, x(i) - colW / 2), x1 = Math.min(W, x(i) + colW / 2);
      var box = '" x="' + x0.toFixed(1) + '" y="0" width="' + (x1 - x0).toFixed(1) + '" height="' + H + '"/>';
      var sel = p.selected ? '<rect class="area' + box : "";
      return sel + '<rect class="hit" data-tip="' + esc(t) + box;
    }).join("");
    return '<svg viewBox="0 0 ' + W + " " + H + '" preserveAspectRatio="none" role="img">' + hits + lines + "</svg>";
  }
  function columns(values, tips, selected) {
    var W = 200, H = 40, n = values.length;
    var hi = Math.max.apply(null, values.map(function (v) { return v || 0; }).concat([1]));
    var colW = W / Math.max(n, 1);
    var gap = Math.min(2, colW * 0.2);
    return '<svg viewBox="0 0 ' + W + " " + H + '" preserveAspectRatio="none" role="img">' +
      values.map(function (v, i) {
        var h = v == null ? 0 : Math.max(1, (v / hi) * (H - 2));
        return '<rect class="col' + (selected[i] ? " sel" : "") + '" x="' + (i * colW + gap / 2).toFixed(2) + '" y="' + (H - h).toFixed(2) +
          '" width="' + (colW - gap).toFixed(2) + '" height="' + h.toFixed(2) + '"/>' +
          '<rect class="hit" data-tip="' + esc(tips[i]) + '" x="' + (i * colW).toFixed(2) + '" y="0" width="' + colW.toFixed(2) + '" height="' + H + '"/>';
      }).join("") + '<line class="base" vector-effect="non-scaling-stroke" x1="0" y1="' + H + '" x2="' + W + '" y2="' + H + '"/></svg>';
  }
  function trendCard(title, field, fmt) {
    var pts = D.trends;
    var vals = pts.map(function (p) { return p[field]; }).filter(function (v) { return v != null; });
    var last = vals.length ? fmt(vals[vals.length - 1]) : "-";
    var first = vals.length ? fmt(vals[0]) : "-";
    return '<div class="spark"><div class="head"><span>' + esc(title) + '</span><span class="last">' + esc(last) + "</span></div>" +
      spark(pts, field, fmt) + '<div class="range"><span>first ' + esc(first) + "</span><span>" + esc(plural(pts.length, "run", "runs")) + "</span></div></div>";
  }

  // ---------- overview ----------
  function renderOverview(el) {
    var r = D.run, c = O.counts || {};
    var verdict = O.verdict || "unknown";
    var meta = [
      ["lane", r.lane], ["scope", r.scope],
      ["commit", (r.commit || "none") + (r.dirty ? " +dirty" : "")],
      ["actor", r.actor || "-"], ["started", (r.started_at || "-").replace("T", " ").replace(/\.\d+Z$/, "Z")],
      ["workers", num(r.workers)], ["seed", num(r.seed)]
    ].map(function (kv) { return "<span>" + esc(kv[0]) + " <b>" + esc(kv[1]) + "</b></span>"; }).join("");
    var hero = '<div class="card hero" id="verdict"><div class="verdict ' + esc(verdict) + '"><span class="dot"></span>' +
      esc(verdict) + '</div><div><div class="meta"><span>exit <b>' + esc(num(O.exit_code)) + "</b></span>" + meta + "</div>" +
      (O.advisory ? '<p class="note">Advisory run: the verdict does not gate.</p>' : "") +
      '<p class="note">Juggernaut ' + esc(D.juggernaut) + " · Elixir " + esc(r.elixir) + " · OTP " + esc(r.otp) + "</p></div></div>";

    var th = O.thresholds || {};
    function thr(k) { var t = th[k] || {}; return num(t.value) + (t.basis === "configured" ? " (configured now)" : ""); }
    var tiles = '<div class="tiles">' +
      tile("Mutants", num(c.mutants), unscored(c)) +
      tile("Killed", num(c.killed), [c.timeout ? plural(c.timeout, "by timeout", "by timeout") : "",
        c.integration_only ? c.integration_only + " only by integration tests" : ""].filter(Boolean).join(" · ")) +
      tile("Survived", num(c.survived), "") +
      tile("No coverage", num(c.no_coverage), "") +
      tile("Run score", pct(O.score.run), "threshold " + num((th.changed || {}).value) + " per " + num((th.per || {}).value) +
        ((th.changed || {}).basis === "configured" || (th.per || {}).basis === "configured" ? " (configured now)" : "")) +
      tile("Core score", pct(O.score.core), "threshold " + thr("core")) +
      tile("Wall time", dur(O.wall_ms), "measured") +
      tile("Reused", num(O.reused.results), O.reused.results ? "recorded " + dur(O.reused.recorded_ms) : "nothing reused") +
      "</div>";

    var rules = table(["Rule", "Subject", "#Score", "#Threshold", "", "Result"], O.rules.map(function (x) {
      var bar = x.score == null ? "" : '<div class="bar" data-tip="' + esc(pct(x.score) + " against " + num(x.threshold)) +
        '"><span style="width:' + Math.min(100, x.score).toFixed(1) + "%;background:var(" + (x.passed ? "--good" : "--critical") + ')"></span>' +
        (x.threshold == null ? "" : '<span class="th" style="left:calc(' + x.threshold + '% - 1px)"></span>') + "</div>";
      return "<tr>" + td(esc(label(x.rule))) + td(esc(x.subject), "wrap mono") + td(esc(pct(x.score)), "num") +
        td(esc(num(x.threshold)) + (x.threshold_basis === "configured" && x.threshold != null ? '<div class="sub">configured now</div>' : ""), "num") + td(bar) + td(chip(x.passed ? "pass" : "fail", x.passed ? "passed" : "failed")) + "</tr>";
    }), "no gate rules recorded");

    var newCount = O.survivors.filter(function (s) { return s.new === true; }).length;
    var survBasis = O.compared ? newCount + " new since run " + D.previous : "no earlier run recorded to compare with";
    var surv = table(["", "Mutant", "Where", "Status"], O.survivors.map(function (s) {
      var tags = (s.new === true ? tag("new", "new") + " " : "") + (s.core ? tag("core", "core") : "");
      return '<tr class="link" data-go="#inspector/' + esc(s.hash) + '">' + td(tags) + td(mutantLink(s.id) + '<div class="sub">' + esc(s.family) + "</div>", "wrap") +
        td('<span class="mono">' + esc(s.file + ":" + s.line) + "</span>", "wrap") + td(statusChip(s.shown)) + "</tr>";
    }), "no survivors");

    // Kills only an integration test made: they count as killed, and no unit test catches them.
    var lanes = O.integration_only || [];
    var integration = lanes.length ? card("Killed only by integration tests (" + lanes.length + ")",
      table(["", "Mutant", "Where", "Killed by"], lanes.map(function (s) {
        return '<tr class="link" data-go="#inspector/' + esc(s.hash) + '">' + td(s.core ? tag("core", "core") : "") +
          td(mutantLink(s.id) + '<div class="sub">' + esc(s.family) + "</div>", "wrap") +
          td('<span class="mono">' + esc(s.file + ":" + s.line) + "</span>", "wrap") +
          td('<span class="mono">' + esc(s.killed_by || "-") + "</span>", "wrap") + "</tr>";
      }), "none"), "counted as killed; every unit test passed with the mutant on") : "";

    var kk = O.kill_kinds || [];
    var kkMax = Math.max.apply(null, kk.map(function (k) { return k.count; }).concat([0]));
    var kinds = hbars(kk.map(function (k) {
      return { key: k.kind, value: k.count, text: String(k.count), tip: plural(k.count, "mutant", "mutants") + " killed: " + k.kind };
    }), kkMax);

    var ign = O.new_ignores.map(function (i) {
      return "<tr>" + td('<span class="mono">' + esc(i.file + ":" + i.line) + "</span>", "wrap") + td(esc(i.prefix + "[" + (i.filter || []).join(",") + "]")) + td(esc(i.reason || ""), "wrap") + "</tr>";
    });
    var claims = O.triage_claims.map(function (t) {
      return "<tr>" + td(esc(t.id || t.key || "?"), "mono wrap") + td(esc(t.verdict || "")) + td(esc(t.by || "")) + td(esc(t.reason || ""), "wrap") + "</tr>";
    });
    // Nothing to compare with is not the same as nothing new.
    var since = O.new_ignores_since;
    var ignBasis = since ? "since " + (since.basis === "base" ? "the base " + since.commit : since.commit + " (run " + since.run_id + ")") : "";
    var notes = card("New ignores", table(["Where", "Comment", "Reason"], ign, since ? "none" : "not compared: there was nothing to compare with, the comparison failed, or the run is from before 0.6.1"), ignBasis) +
      card("Triage claims", table(["Mutant", "Verdict", "By", "Reason"], claims, "none"));

    var trends = '<div class="sparks">' +
      trendCard("Run score", "score", pct) + trendCard("Mutants", "mutants", num) +
      trendCard("Wall time", "wall_ms", dur) + trendCard("Reused results", "reused", num) + "</div>";

    el.innerHTML = hero + tiles +
      card("Gate rules", rules, "results as the run judged them (recorded); thresholds marked configured now are from today's config") +
      card("Survivors", surv, survBasis) + integration +
      '<div class="grid-2">' + card("Kill kinds", kinds, "counted") + "<div class=\"col\">" + notes + "</div></div>" +
      card("Trends", trends, "from the history, oldest to newest; the shaded column is this run; a gap is a run that did not record the value");
  }

  // ---------- code map ----------
  function bin(d) { return d == null ? "dn" : d === 0 ? "d0" : "d" + Math.min(5, Math.max(1, Math.ceil(d * 5))); }
  function renderCodeMap(el) {
    var legend = '<div class="ramp"><span>Survivor share of scored mutants:</span>' +
      '<span class="key"><span class="sw" style="background:var(--d0)"></span>none</span>' +
      ["1-20%", "21-40%", "41-60%", "61-80%", "81-100%"].map(function (t, i) {
        return '<span class="key"><span class="sw" style="background:var(--d' + (i + 1) + ')"></span>' + t + '</span>';
      }).join("") +
      '<span class="key"><span class="sw hatch"></span>nothing scored</span></div>';
    var files = D.files.map(function (f) {
      var fns = f.functions.map(function (fn) {
        var basis = Math.min(260, 120 + fn.total * 8);
        var t = fn.function + " · line " + fn.line + " · " + plural(fn.total, "mutant", "mutants") + ": " + fn.killed + " killed, " +
          fn.survivors + " survivors, " + fn.unscored + " not scored";
        return '<button type="button" class="fn ' + bin(fn.density) + '" style="flex:1 1 ' + basis + 'px;max-width:' + (basis + 120) + 'px" data-go="#inspector?fn=' +
          encodeURIComponent(fn.function) + '" data-tip="' + esc(t) + '"><span class="n">' + esc(shortFn(fn.function)) +
          (fn.core ? " ◆" : "") + '</span><span class="c">' + fn.killed + " killed · " + fn.survivors + " surv" +
          (fn.unscored ? " · " + fn.unscored + " other" : "") + "</span></button>";
      }).join("");
      return '<div class="cm-file"><div class="cm-head"><span class="path">' + esc(f.file) + "</span>" + (f.core ? tag("core", "core") : "") +
        '<span class="stats">recorded score ' + esc(pct(f.score)) + " · " + plural(f.total, "mutant", "mutants") + " · " + plural(f.survivors, "survivor", "survivors") + "</span></div>" +
        '<div class="cm-fns">' + fns + "</div></div>";
    }).join("");
    el.innerHTML = card("Code map", legend + '<p class="note">◆ core function. Click a function to inspect its mutants.</p>', "counted from the recorded statuses") +
      card("Files", files || '<p class="empty">no mutants</p>', plural(D.files.length, "file", "files"));
  }

  // ---------- inspector ----------
  var ins = { status: "", operator: "", file: "", fn: "", q: "", id: null };
  var shownStatuses = uniq(D.mutants.map(function (m) { return m.shown; }));
  var operators = uniq(D.mutants.map(function (m) { return m.operator; }));
  var filesList = uniq(D.mutants.map(function (m) { return m.file; }));
  function uniq(a) { return a.filter(function (v, i) { return a.indexOf(v) === i; }).sort(); }
  function options(values, current, all) {
    return '<option value="">' + esc(all) + "</option>" + values.map(function (v) {
      return '<option value="' + esc(v) + '"' + (v === current ? " selected" : "") + ">" + esc(label(v)) + "</option>";
    }).join("");
  }
  function filtered() {
    var q = ins.q.toLowerCase();
    return D.mutants.filter(function (m) {
      return (!ins.status || m.shown === ins.status) && (!ins.operator || m.operator === ins.operator) &&
        (!ins.file || m.file === ins.file) && (!ins.fn || m.function === ins.fn) &&
        (!q || (m.id + " " + m.function + " " + m.family + " " + m.file).toLowerCase().indexOf(q) >= 0);
    }).sort(function (a, b) { return a.file < b.file ? -1 : a.file > b.file ? 1 : a.line - b.line || (a.id < b.id ? -1 : 1); });
  }
  function renderInspector(el) {
    var list = filtered();
    if (!ins.id || !byHash[ins.id]) {
      var first = list.filter(function (m) { return m.survivor; })[0] || list[0];
      ins.id = first ? first.hash : null;
    }
    var filters = '<div class="filters">' +
      '<label>Status<select id="f-status">' + options(shownStatuses, ins.status, "all") + "</select></label>" +
      '<label>Operator<select id="f-operator">' + options(operators, ins.operator, "all") + "</select></label>" +
      '<label class="wide">File<select id="f-file">' + options(filesList, ins.file, "all files") + "</select></label>" +
      '<label class="wide">Search<input id="f-q" type="search" placeholder="id, function, operator" value="' + esc(ins.q) + '"></label>' +
      (ins.fn ? '<div class="wide">' + tag("core", "function " + ins.fn) + ' <a href="#" id="f-fn-clear">clear</a></div>' : "") + "</div>";
    var group = null;
    var items = list.map(function (m) {
      var g = m.file !== group ? '<div class="grp">' + esc(m.file) + "</div>" : "";
      group = m.file;
      return g + '<button type="button" class="mitem" role="option" aria-selected="' + (m.hash === ins.id) + '" data-id="' + esc(m.hash) + '">' +
        '<span class="sdot ' + esc(m.shown) + '" title="' + esc(label(m.shown)) + '"></span><span class="t">' + esc(shortFn(m.function) + " " + m.family) +
        '</span><span class="l">' + esc(label(m.shown)) + " · L" + m.line + "</span></button>";
    }).join("");
    el.innerHTML = '<div class="insp"><div class="card"><h2>Mutants<span class="basis">' + esc(list.length + " of " + D.mutants.length) + "</span></h2>" +
      filters + '<div class="mlist" role="listbox" aria-label="Mutants">' + (items || '<p class="empty">no mutant matches</p>') + "</div></div>" +
      '<div class="detail" id="detail">' + detail(byHash[ins.id]) + "</div></div>";
    bindInspector(el);
    labelTables(el);
    centreSource(el);
    var list = el.querySelector(".mlist"), sel = el.querySelector(".mitem[aria-selected=\"true\"]");
    if (list && sel) list.scrollTop = Math.max(0, sel.offsetTop - list.offsetTop - list.clientHeight / 2);
  }
  // Scrolls the source box (not the page) so the mutated line sits in its middle. The box
  // is positioned, so the row's offsetTop is from the box's top whatever it shows now;
  // it runs again once layout settles (a frame, then fonts and load), each time for the
  // row still shown, so a late layout change cannot leave the box at its top.
  function centreSource(el) {
    var go = function () {
      var box = el.querySelector(".src"), cur = el.querySelector(".src tr.cur");
      if (!box || !cur) return;
      box.scrollTop = Math.max(0, cur.offsetTop + cur.offsetHeight / 2 - box.clientHeight / 2);
    };
    go();
    if (window.requestAnimationFrame) window.requestAnimationFrame(go);
    if (document.fonts && document.fonts.ready) document.fonts.ready.then(go);
    if (document.readyState !== "complete") window.addEventListener("load", go, { once: true });
  }
  function bindInspector(el) {
    ["status", "operator", "file"].forEach(function (k) {
      el.querySelector("#f-" + k).addEventListener("change", function (e) { ins[k] = e.target.value; ins.id = null; renderInspector(el); });
    });
    var q = el.querySelector("#f-q");
    q.addEventListener("input", function (e) {
      ins.q = e.target.value; ins.id = null; renderInspector(el);
      var again = el.querySelector("#f-q"); again.focus(); again.setSelectionRange(ins.q.length, ins.q.length);
    });
    var clear = el.querySelector("#f-fn-clear");
    if (clear) clear.addEventListener("click", function (e) { e.preventDefault(); ins.fn = ""; ins.id = null; renderInspector(el); });
  }
  function diffHtml(diff) {
    return '<pre class="diff">' + String(diff || "").split("\n").map(function (l) {
      var cls = l.indexOf("@@") === 0 ? "hunk" : l.charAt(0) === "-" ? "del" : l.charAt(0) === "+" ? "add" : "";
      return cls ? '<span class="' + cls + '">' + esc(l) + "</span>" : esc(l);
    }).join("\n") + "</pre>";
  }
  // What each selection runs, in the CLI's words (Juggernaut.View.selection_text/1).
  var selectionText = D.selections || {};
  function testName(t) { return '<span class="mono">' + esc(t.id) + '</span><div class="sub">' + esc(t.name) + "</div>"; }
  // A mutant's test, [index into D.test_refs, duration_ms, outcome], as one object.
  function ran(r) {
    var t = (D.test_refs || [])[r[0]] || { id: "?", name: "" };
    return { id: t.id, name: t.name, file: t.file, line: t.line, duration_ms: r[1], outcome: r[2] };
  }
  function detail(m) {
    if (!m) return card("Mutant", '<p class="empty">Select a mutant.</p>');
    m = Object.assign({}, m, { tests: (m.tests || []).map(ran), killed_by: m.killed_by && ran(m.killed_by) });
    var kv = [
      ["Function", '<span class="mono">' + esc(m.function) + "</span>"],
      ["Where", '<span class="mono">' + esc(m.file + ":" + m.line + ":" + m.column) + "</span>"],
      ["Operator", esc(m.family + " (" + m.category + ", " + m.position + ")")],
      ["Status", statusChip(m.status) + (m.shown !== m.status ? " scored as " + statusChip(m.shown) : "")],
      m.kill_kind ? ["Kill kind", esc(m.kill_kind)] : null,
      m.test_lane ? ["Test lane", m.test_lane === "integration" ?
        tag("new", "integration only") + " every unit test passed with the mutant on" : esc(m.test_lane)] : null,
      m.killed_by ? ["Killed by", testName(m.killed_by) + (m.killed_by.duration_ms != null ? '<div class="sub">' + esc(dur(m.killed_by.duration_ms)) + " recorded</div>" : "")] : null,
      ["Selection", esc(m.selection + ": " + (selectionText[m.selection] || ""))],
      m.nearest_miss && m.status !== "killed" ? ["Nearest miss", '<span class="mono">' + esc(m.nearest_miss.test) + "</span> reached it " + esc(plural(m.nearest_miss.site_hits, "time", "times")) + " and passed"] : null,
      ["Duration", esc(dur(m.duration_ms)) + (m.reused_from ? " (recorded by run " + esc(m.reused_from) + ", reused)" : " (measured)")],
      m.worker != null ? ["Worker", esc(m.worker)] : null,
      m.control ? ["Control", esc(m.control)] : null,
      m.reason ? ["Reason", esc(m.reason)] : null,
      m.origin ? ["Origin", esc(m.origin)] : null,
      m.ignore ? ["Ignore", esc(m.ignore.prefix + " (" + m.ignore.scope + ") line " + m.ignore.line + ": " + (m.ignore.reason || ""))] : null
    ].filter(Boolean).map(function (r) { return "<dt>" + esc(r[0]) + "</dt><dd>" + r[1] + "</dd>"; }).join("");
    var head = '<div class="dhead"><span class="id">' + esc(m.id) + "</span>" + statusChip(m.shown) +
      (m.core ? tag("core", "core") : "") + (m.new === true ? tag("new", "new") : "") + "</div>";
    var tests = table(["Outcome", "Test", "#Time"], m.tests.map(function (t) {
      return "<tr>" + td(t.outcome ? chip(t.outcome === "failed" ? "survived" : t.outcome === "passed" ? "killed" : "", t.outcome) : "-") +
        td(testName(t), "wrap") + td(esc(dur(t.duration_ms)), "num") + "</tr>";
    }), "no test ran this mutant");
    return '<div class="card">' + head + '<dl class="kv" style="margin-top:12px">' + kv + "</dl></div>" +
      '<div class="grid-2"><div class="card"><h2>Diff</h2>' + diffHtml(m.diff) +
      '<h3 style="margin-top:12px">Re-check</h3><div class="cmd">' + esc(m.verify) + "</div></div>" +
      card("Tests run", tests, "outcomes and times recorded with the mutant on") + "</div>" + source(m);
  }
  function source(m) {
    var text = D.sources[m.file];
    if (text == null) return card("Source", '<p class="empty">' + esc(m.file) + " cannot be read now.</p>");
    var marks = {};
    D.mutants.forEach(function (x) { if (x.file === m.file) (marks[x.line] = marks[x.line] || []).push(x); });
    var rows = text.replace(/\n$/, "").split("\n").map(function (line, i) {
      var n = i + 1;
      var all = marks[n] || [], shown = shownMarks(all, m);
      var dots = shown.map(function (x) {
        return '<button type="button" class="sdot ' + esc(x.shown) + (x.hash === m.hash ? " sel" : "") + '" data-id="' + esc(x.hash) +
          '" data-tip="' + esc(x.id + " · " + label(x.shown)) + '" aria-label="' + esc(x.id) + '"></button>';
      }).join("") + (all.length > shown.length ? '<span class="more" data-tip="' + (all.length - shown.length) +
        ' more mutants on this line: pick them in the list">+' + (all.length - shown.length) + "</span>" : "");
      var code = n === m.line ? highlight(line, m) : esc(line);
      return '<tr id="L' + n + '"' + (n === m.line ? ' class="cur"' : "") + '><td class="gut">' + n + '</td><td class="mk"><span class="marks">' + dots +
        "</span></td><td>" + code + "</td></tr>";
    }).join("");
    return card("Source", '<div class="src"><table>' + rows + "</table></div>", "as the file reads now, which may differ from the run's commit");
  }
  // At most MARKS dots a line, the open mutant's among them, so a crowded line never
  // widens the marker column and pushes the code away from it.
  var MARKS = 5;
  function shownMarks(all, m) {
    var shown = all.slice(0, MARKS);
    var open = all.filter(function (x) { return x.hash === m.hash; })[0];
    if (open && shown.indexOf(open) < 0) shown = [open].concat(all.slice(0, MARKS - 1));
    return shown;
  }
  function highlight(line, m) {
    var start = m.column - 1;
    var end = m.end_line === m.line ? m.end_column - 1 : line.length;
    if (start < 0 || start >= line.length || end <= start) return esc(line);
    return esc(line.slice(0, start)) + "<mark>" + esc(line.slice(start, end)) + "</mark>" + esc(line.slice(end));
  }

  // ---------- tests ----------
  function renderTests(el) {
    var T = D.tests;
    var tiles = '<div class="tiles">' + tile("Mutant jobs", num(T.jobs), "measured in this run") +
      tile("Tests that ran", num(T.tests.length), "passed or failed in a job") + tile("Never killed", num(T.never_kill.length), "ran, killed nothing") +
      tile("Killing tests", num(T.slow_killers.length), "recorded killer of a mutant") +
      tile("Reused results", num(T.reused), "not counted here") + "</div>";
    var never = table(["Test", "#Jobs", "#Time in jobs"], T.never_kill.map(function (t) {
      return "<tr>" + td(testName(t), "wrap") + td(t.jobs, "num") + td(esc(dur(t.total_ms)), "num") + "</tr>";
    }), "every test that ran killed at least one mutant");
    var slow = table(["Test", "#Kills", "#Mean when killing", "#Total", "Mutants"], T.slow_killers.map(function (t) {
      return "<tr>" + td(testName(t), "wrap") + td(t.kills, "num") + td(esc(dur(t.kill_mean_ms)), "num") + td(esc(dur(t.total_ms)), "num") +
        td(t.killed.map(mutantLink).join("<br>"), "wrap") + "</tr>";
    }), "no test killed a mutant");
    var maxMs = Math.max.apply(null, T.tests.map(function (t) { return t.total_ms; }).concat([0]));
    var all = table(["Test", "#Jobs", "#Kills", "Time in jobs", "#"], T.tests.map(function (t) {
      return "<tr>" + td(testName(t), "wrap") + td(t.jobs, "num") + td(t.kills, "num") +
        td('<div class="bar" data-tip="' + esc(dur(t.total_ms) + " over " + plural(t.jobs, "job", "jobs")) + '"><span style="width:' +
          (maxMs ? (t.total_ms / maxMs) * 100 : 0).toFixed(1) + '%"></span></div>') + td(esc(dur(t.total_ms)), "num") + "</tr>";
    }), "no test ran");
    el.innerHTML = tiles + '<div class="grid-2">' + card("Tests that never kill", never, "costliest first") +
      card("Slow killers", slow, "mean recorded time in the jobs where the test killed (rounded down)") + "</div>" +
      card("All tests", all, T.basis);
  }

  // ---------- performance ----------
  function renderPerformance(el) {
    var P = D.performance;
    var mut = P.phases.filter(function (p) { return p.name === "mutants"; })[0];
    var recycles = P.recycles.reduce(function (a, r) { return a + r.count; }, 0);
    var tiles = '<div class="tiles">' + tile("Wall time", dur(P.wall_ms), "measured") +
      tile("Mutants phase", mut ? dur(mut.ms) : "-", "measured") + tile("Mutant jobs", num(P.jobs), "ran in this run") +
      tile("Reused", num(P.reused.results), P.reused.results ? "recorded " + dur(P.reused.recorded_ms) : "nothing reused") +
      tile("Recycles", num(recycles), "") + tile("Selection misses", num(P.misses.length), "found by reconfirmation") + "</div>";
    var wall = P.wall_ms || 0;
    var phases = hbars(P.phases.map(function (p) {
      var share = wall ? " · " + ((p.ms * 100) / wall).toFixed(1) + "%" : "";
      return { key: p.name, value: p.ms, text: dur(p.ms) + share, tip: p.name + ": " + dur(p.ms) + share + " of wall" };
    }), Math.max.apply(null, P.phases.map(function (p) { return p.ms; }).concat([0])));
    var selMax = Math.max.apply(null, P.selection.map(function (s) { return s.max; }).concat([0]));
    var sel = table(["Selection", "#Jobs", "#p50", "#p90", "#p99", "#Max", "#Total", "p50 to max"], P.selection.map(function (s) {
      var left = selMax ? (s.p50 / selMax) * 100 : 0, right = selMax ? (s.max / selMax) * 100 : 0;
      return "<tr>" + td(esc(s.selection)) + td(s.jobs, "num") + td(esc(dur(s.p50)), "num") + td(esc(dur(s.p90)), "num") +
        td(esc(dur(s.p99)), "num") + td(esc(dur(s.max)), "num") + td(esc(dur(s.total)), "num") +
        td('<div class="bar" data-tip="' + esc("p50 " + dur(s.p50) + " · p90 " + dur(s.p90) + " · max " + dur(s.max)) + '"><span style="left:' + left.toFixed(1) +
          "%;width:" + Math.max(1, right - left).toFixed(1) + '%"></span></div>') + "</tr>";
    }), "no mutant job ran");
    var fall = P.fallbacks.length ? P.fallbacks.map(function (f) {
      return "<h3>" + esc(f.selection + ": " + plural(f.mutants, "mutant", "mutants") + ", " + dur(f.total_ms)) + "</h3><p class=\"note\">" + esc(f.cause) + "</p>" +
        table(["Function", "#Mutants", "#Time"], f.functions.map(function (x) {
          return "<tr>" + td(esc(x.function), "mono wrap") + td(x.mutants, "num") + td(esc(dur(x.total_ms)), "num") + "</tr>";
        }));
    }).join("") : '<p class="empty">none: every job ran only the tests that reached its mutant</p>';
    var workers = hbars(P.workers.map(function (w) {
      return { key: "worker " + w.worker, value: w.share || 0, text: plural(w.jobs, "job", "jobs") + " · " + dur(w.busy_ms) + (w.share != null ? " · " + w.share + "%" : ""),
        tip: "busy " + dur(w.busy_ms) + " in mutant jobs" + (w.share != null ? ", " + w.share + "% of the mutants phase" : "") };
    }), 100);
    var rec = table(["Reason", "#Count", "Workers"], P.recycles.map(function (r) {
      return "<tr>" + td(esc(r.reason), "wrap") + td(r.count, "num") + td(esc(r.workers.join(", "))) + "</tr>";
    }), "no worker was recycled");
    var misses = P.misses.length ? P.misses.map(mutantLink).join("<br>") : '<p class="empty">none found by reconfirmation</p>';
    var B = P.boot_set;
    var boot = B ? '<div class="tiles">' + tile("Boot set", num(B.boot_set), "mutants run while the app starts") +
      tile("Killed warm", num(B.warm_killed), "of " + plural(B.warm_tried, "tried", "tried") + ", " + dur(B.warm_ms) + " of job time; strikes, not verdicts") +
      tile("Boot lane", num(B.boot_lane), (B.concurrency ? B.concurrency + " at once" : "none run") + ", " + plural(B.strike_killed, "killed by its strike", "killed by their strike")) + "</div>" +
      '<p class="note">' + esc("boot lane: " + B.reason) + "</p>" : '<p class="empty">no mutant ran while the application started</p>';

    var H = P.phase_history;
    var sel2 = H.runs.map(function (r) { return r.run_id === D.run.id; });
    var multiples = H.names.length ? '<div class="multiples">' + H.names.map(function (name) {
      var vals = H.runs.map(function (r) { return r.phases[name] == null ? null : r.phases[name]; });
      var tips = H.runs.map(function (r, i) { return (r.run_id || "?") + " · " + (r.commit || "no commit") + " · " + name + " " + (vals[i] == null ? "not recorded" : dur(vals[i])); });
      var last = vals.filter(function (v) { return v != null; }).pop();
      return '<div class="spark"><div class="head"><span>' + esc(name) + '</span><span class="last">' + esc(last == null ? "-" : dur(last)) + "</span></div>" +
        columns(vals, tips, sel2) + '<div class="range"><span>' + esc(plural(H.runs.length, "run", "runs")) + "</span><span>latest right</span></div></div>";
    }).join("") + "</div>" : '<p class="empty">no phase clocks in the history</p>';
    var reuse = '<div class="sparks">' + trendCard("Reused results", "reused", num) + trendCard("Recorded time of reused results", "reused_ms", dur) + "</div>";

    el.innerHTML = tiles + '<div class="grid-2">' + card("Phase clocks", phases, "measured; share of wall time") +
      card("Workers", workers + '<h3 style="margin-top:14px">Recycles</h3>' + rec, "busy time in mutant jobs, share of the mutants phase; boot: of the boot lane's slots") + "</div>" +
      card("Per-mutant job time by test selection", sel, "measured; nearest-rank percentiles; reused results excluded") +
      '<div class="grid-2">' + card("Fallbacks", fall, "measured") + card("Selection misses", misses, "survivors killed only when reconfirmed") + "</div>" +
      card("Boot set", boot, "recorded by the run: tried on a warm worker for a strike, then each run on a fresh worker") +
      card("Phase clocks over runs", multiples, "recorded in the history; the darker column is this run; an empty column is a run that did not record the phase") +
      card("Reuse over runs", reuse, "recorded durations of reused results, never measured");
  }

  // ---------- routing ----------
  var renderers = { overview: renderOverview, codemap: renderCodeMap, inspector: renderInspector, tests: renderTests, performance: renderPerformance };
  var rendered = {};
  var current = null;
  // A malformed escape (e.g. %E0) selects nothing rather than throwing and leaving a blank page.
  function decodeHash(s) { try { return decodeURIComponent(s); } catch (e) { return null; } }
  function route() {
    var h = location.hash.replace(/^#/, "");
    var page = h.split(/[/?]/)[0] || "overview";
    if (!renderers[page]) page = "overview";
    if (page === "inspector") {
      var rest = h.slice("inspector".length);
      if (rest.charAt(0) === "/") { ins.id = decodeHash(rest.slice(1)); }
      if (rest.charAt(0) === "?") {
        var params = new URLSearchParams(rest.slice(1));
        // A link names the whole filter: anything set before would hide what it points at.
        ins.fn = params.get("fn") || ""; ins.status = params.get("status") || "";
        ins.file = ""; ins.operator = ""; ins.q = ""; ins.id = null;
      }
    }
    Object.keys(renderers).forEach(function (id) {
      var el = document.getElementById(id);
      el.hidden = id !== page;
      var a = document.querySelector('.tabs a[data-page="' + id + '"]');
      if (id === page) a.setAttribute("aria-current", "page"); else a.removeAttribute("aria-current");
    });
    if (page === "inspector" || !rendered[page]) {
      renderers[page](document.getElementById(page));
      labelTables(document.getElementById(page));
      rendered[page] = true;
    }
    // A hash names an element, so the browser scrolls to the section; start each page at the top.
    if (page !== current) { window.scrollTo(0, 0); current = page; }
    document.title = "Juggernaut · " + D.run.id + " · " + document.querySelector('.tabs a[data-page="' + page + '"]').textContent;
  }
  document.addEventListener("click", function (e) {
    var t = e.target.closest ? e.target.closest("[data-go], .mitem, .marks .sdot") : null;
    if (!t) return;
    if (t.hasAttribute("data-go")) { location.hash = t.getAttribute("data-go"); return; }
    var id = t.getAttribute("data-id");
    if (id) {
      if (location.hash === "#inspector/" + id) { ins.id = id; renderInspector(document.getElementById("inspector")); }
      else location.hash = "#inspector/" + id;
    }
  });
  window.addEventListener("hashchange", route);
  route();
  document.body.setAttribute("data-ready", "true");
})();
