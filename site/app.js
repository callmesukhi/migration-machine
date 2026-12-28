// migration-machine site: small progressive enhancements. No dependencies.
// Everything here is optional; the pages are readable with JavaScript off.
(function () {
  "use strict";
  window.mmReady = true; // tells the inline <head> script that app.js loaded (see the .js .rv rules in style.css)
  var $ = function (id) { return document.getElementById(id); };
  var reduce = window.matchMedia && matchMedia("(prefers-reduced-motion: reduce)").matches;
  var ICON = function (name) { return '<svg class="i" aria-hidden="true"><use href="icons.svg#' + name + '"/></svg>'; };

  // ---- reveal on scroll (hierarchy: content arrives in reading order) ----
  var rvs = document.querySelectorAll(".rv");
  if ("IntersectionObserver" in window && !reduce) {
    var io = new IntersectionObserver(function (es) {
      es.forEach(function (x) { if (x.isIntersecting) { x.target.classList.add("in"); io.unobserve(x.target); } });
    }, { threshold: 0.12 });
    rvs.forEach(function (n) { io.observe(n); });
  } else {
    rvs.forEach(function (n) { n.classList.add("in"); });
  }

  // ---- stamp: lands once, when most of it is on screen (feedback that the section's point was made) ----
  var stamps = document.querySelectorAll("[data-stamp]");
  if ("IntersectionObserver" in window && !reduce) {
    var so = new IntersectionObserver(function (es) {
      es.forEach(function (x) { if (x.isIntersecting) { x.target.classList.add("in"); so.unobserve(x.target); } });
    }, { threshold: 0.9 });
    stamps.forEach(function (n) { so.observe(n); });
  } else {
    stamps.forEach(function (n) { n.classList.add("in"); });
  }

  // ---- copy buttons: data-copy text, or the nearest code block ----
  function copyText(text) {
    if (navigator.clipboard && navigator.clipboard.writeText) return navigator.clipboard.writeText(text);
    return new Promise(function (resolve, reject) {
      var ta = document.createElement("textarea");
      ta.value = text; ta.setAttribute("readonly", ""); ta.style.cssText = "position:fixed;opacity:0";
      document.body.appendChild(ta); ta.select();
      var ok = false;
      try { ok = document.execCommand("copy"); } catch (e) { /* fall through */ }
      document.body.removeChild(ta);
      ok ? resolve() : reject(new Error("copy failed"));
    });
  }
  document.addEventListener("click", function (e) {
    var b = e.target.closest && e.target.closest(".copy");
    if (!b || b.hasAttribute("data-nocopy")) return;
    var t = b.getAttribute("data-copy");
    if (t == null) {
      var pre = b.closest(".cb, .term, .codewrap");
      pre = pre && pre.querySelector("pre, .term-body");
      // Nothing to copy: leave the clipboard alone.
      if (!pre) return;
      t = pre.innerText;
    }
    copyText(t.trim()).then(function () {
      var prev = b.textContent; b.textContent = "copied"; b.classList.add("done");
      setTimeout(function () { b.textContent = prev; b.classList.remove("done"); }, 1300);
    }, function () {
      var prev = b.textContent; b.textContent = "press ⌘C"; setTimeout(function () { b.textContent = prev; }, 1500);
    });
  });

  // ---- theme: remembered across pages (the first paint is set by a tiny inline script in <head>) ----
  var tt = document.querySelector("[data-theme-toggle]");
  if (tt) tt.addEventListener("click", function () {
    var d = document.documentElement;
    var cur = d.getAttribute("data-theme") || (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
    var next = cur === "light" ? "dark" : "light";
    d.setAttribute("data-theme", next);
    try { localStorage.setItem("mm-theme", next); } catch (e) { /* private mode */ }
  });

  // ---- mobile menu ----
  var nav = document.querySelector(".nav"), nt = document.querySelector(".nav-toggle");
  function menu(open) {
    if (!nav || !nt) return;
    if (open) nav.setAttribute("data-open", ""); else nav.removeAttribute("data-open");
    nt.setAttribute("aria-expanded", open ? "true" : "false");
  }
  if (nt) {
    nt.addEventListener("click", function () { menu(!nav.hasAttribute("data-open")); });
    nav.addEventListener("click", function (e) { if (e.target.closest(".nav-links a")) menu(false); });
  }

  // ---- docs: tabs, saved checklist, scroll-spy ----
  [].forEach.call(document.querySelectorAll("[data-tabs]"), function (box) {
    box.addEventListener("click", function (e) {
      var b = e.target.closest("[data-t]"); if (!b) return;
      [].forEach.call(box.querySelectorAll("[data-t]"), function (x) { x.setAttribute("aria-selected", x === b ? "true" : "false"); });
      [].forEach.call(box.querySelectorAll("[data-p]"), function (p) { p.hidden = p.getAttribute("data-p") !== b.getAttribute("data-t"); });
    });
  });

  var cl = $("cl");
  if (cl) {
    var inputs = [].slice.call(cl.querySelectorAll("input")), KEY = "mm-runbook-checklist", saved = [];
    try { saved = JSON.parse(localStorage.getItem(KEY) || "[]"); } catch (e) { saved = []; }
    inputs.forEach(function (i, n) { i.checked = saved.indexOf(n) > -1; });
    var paint = function () {
      var c = inputs.filter(function (i) { return i.checked; }).length;
      if ($("pbar")) $("pbar").style.transform = "scaleX(" + c / inputs.length + ")";
      if ($("plabel")) $("plabel").textContent = c + " of " + inputs.length + " done";
    };
    cl.addEventListener("change", function () {
      try { localStorage.setItem(KEY, JSON.stringify(inputs.map(function (i, n) { return i.checked ? n : -1; }).filter(function (n) { return n > -1; }))); } catch (e) { /* ignore */ }
      paint();
    });
    paint();
  }

  // scroll-spy: an observer fires when a heading crosses the line under the nav, then we pick the last heading above it
  var heads = [].slice.call(document.querySelectorAll("article h2[id]"));
  var tocLinks = [].slice.call(document.querySelectorAll(".toc a"));
  if (heads.length && tocLinks.length && "IntersectionObserver" in window) {
    var spy = function () {
      var cur = heads[0].id;
      heads.forEach(function (h) { if (h.getBoundingClientRect().top < 150) cur = h.id; });
      tocLinks.forEach(function (a) { a.classList.toggle("on", a.getAttribute("href") === "#" + cur); });
    };
    var spyIo = new IntersectionObserver(spy, { rootMargin: "-150px 0px 0px 0px", threshold: [0, 1] });
    heads.forEach(function (h) { spyIo.observe(h); });
    spy();
  }

  // ---- manifest viewer on the home page: one pane per step, arrow keys move between them ----
  [].forEach.call(document.querySelectorAll("[data-viewer]"), function (v) {
    var tabs = [].slice.call(v.querySelectorAll('[role="tab"]'));
    var panes = [].slice.call(v.querySelectorAll('[role="tabpanel"]'));
    function show(t, focus) {
      tabs.forEach(function (x) { var on = x === t; x.setAttribute("aria-selected", on ? "true" : "false"); x.tabIndex = on ? 0 : -1; });
      panes.forEach(function (p) { p.hidden = p.id !== t.getAttribute("aria-controls"); });
      if (focus) t.focus();
    }
    tabs.forEach(function (t, i) {
      t.addEventListener("click", function (e) { e.preventDefault(); show(t); });
      t.addEventListener("keydown", function (e) {
        var to = -1;
        if (e.key === "ArrowDown" || e.key === "ArrowRight") to = (i + 1) % tabs.length;
        else if (e.key === "ArrowUp" || e.key === "ArrowLeft") to = (i - 1 + tabs.length) % tabs.length;
        else if (e.key === "Home") to = 0;
        else if (e.key === "End") to = tabs.length - 1;
        else if (e.key === " " || e.key === "Enter") { e.preventDefault(); show(t); return; }
        if (to > -1) { e.preventDefault(); show(tabs[to], true); }
      });
    });
    show(tabs[0]);
  });

  // ---- site-wide search (⌘K / Ctrl+K, "/" or any [data-open-search] button) ----
  var ITEMS = [
    ["Guided setup (one-line install)", "Docs", "docs.html#wizard"],
    ["Install: git clone or Homebrew", "Docs", "docs.html#install"],
    ["Tool vs data folder", "Docs", "docs.html#data"],
    ["Commands", "Docs", "docs.html#commands"],
    ["On the old Mac", "Docs", "docs.html#old-mac"],
    ["On the new Mac", "Docs", "docs.html#new-mac"],
    ["Manual checklist", "Docs", "docs.html#checklist"],
    ["Safety: what the installer and manifests can do", "Docs", "docs.html#safety"],
    ["Troubleshooting", "Docs", "docs.html#troubleshooting"],
    ["migrate audit: what would a capture miss?", "Command", "docs.html#old-mac"],
    ["migrate capture", "Command", "docs.html#old-mac"],
    ["migrate verify: is the data folder complete and untouched?", "Command", "docs.html#new-mac"],
    ["migrate restore --plan: look before you restore", "Command", "docs.html#new-mac"],
    ["migrate doctor: does this Mac match the capture?", "Command", "docs.html#new-mac"],
    ["migrate undo: roll a restore back", "Command", "docs.html#new-mac"],
    ["migrate provision -m MANIFEST --dry-run", "Command", "docs.html#new-mac"],
    ["migrate bootstrap -m MANIFEST", "Command", "docs.html#new-mac"],
    ["migrate provision -m MANIFEST --only ID", "Command", "docs.html#commands"],
    ["migrate provision --list", "Command", "docs.html#commands"],
    ["migrate restore --only PHASE", "Command", "docs.html#commands"],
    ["migrate provision -m FILE --trust", "Command", "manifest.html#trust"],
    ["MIGRATION_MACHINE_REF (pin an installer version)", "Command", "docs.html#safety"],
    ["Manifest shape", "Manifest", "manifest.html#shape"],
    ["config keys (packageManager, dotfilesRepo, brewfile…)", "Manifest", "manifest.html#config"],
    ["steps fields (id, title, run, validation, required)", "Manifest", "manifest.html#steps"],
    ["Trust and safety (--trust, run paths, config keys)", "Manifest", "manifest.html#trust"],
    ["Execution model", "Manifest", "manifest.html#model"],
    ["Step script contract (CFG_*, MIGRATE_ROOT…)", "Manifest", "manifest.html#contract"],
    ["xcode-clt: Xcode Command Line Tools", "Step", "builder.html"],
    ["package-manager: Homebrew or MacPorts", "Step", "builder.html"],
    ["secrets: SSH & GPG keys", "Step", "builder.html"],
    ["packages: Brewfile / port list", "Step", "builder.html"],
    ["dotfiles: clone + install", "Step", "builder.html"],
    ["macos-defaults: system settings", "Step", "builder.html"],
    ["restore-config: app preferences", "Step", "builder.html"],
    ["touchid-sudo: TouchID for sudo", "Step", "builder.html"],
    ["toolchains: node, python, ruby and global tools", "Step", "builder.html"],
    ["Manifest builder", "Page", "builder.html"],
    ["What a run looks like (simulated demo)", "Page", "demo.html"],
    ["Home", "Page", "index.html"],
    ["A file is missing from capture (Full Disk Access)", "Fix", "docs.html#troubleshooting"],
    ["restore says the data folder is incomplete or changed", "Fix", "docs.html#troubleshooting"],
    ["undo kept a file I edited", "Fix", "docs.html#troubleshooting"],
    ["An app ignored its restored preferences", "Fix", "docs.html#troubleshooting"],
    ["The MacPorts step stops (macportsPkgUrl)", "Fix", "docs.html#troubleshooting"],
    ["VS Code extensions did not install", "Fix", "docs.html#troubleshooting"],
    ["Checksum mismatch from the installer", "Fix", "docs.html#safety"],
    ["Refusing to use a manifest (needs --trust)", "Fix", "manifest.html#trust"]
  ];

  function esc(s) { return String(s).replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); }
  function pageOf(url) { return url.split("#")[0].replace(/\.html$/, "").replace(/^\/|\/$/g, "") || "index"; }
  var here = pageOf(location.pathname.split("/").pop() || "index.html");

  var scrim = document.createElement("div");
  scrim.className = "scrim";
  scrim.innerHTML =
    '<div class="pal" role="dialog" aria-modal="true" aria-label="Search the site">' +
      '<div class="in">' + ICON("magnifying-glass") +
      '<input id="mm-q" type="text" placeholder="Search docs, commands, steps…" autocomplete="off" spellcheck="false" ' +
      'role="combobox" aria-expanded="true" aria-controls="mm-res" aria-label="Search"></div>' +
      '<ul id="mm-res" role="listbox" aria-label="Results"></ul>' +
      '<div class="ft"><span>↑↓ navigate</span><span>↵ open</span><span>esc close</span></div>' +
    "</div>";
  document.body.appendChild(scrim);
  var q = $("mm-q"), res = $("mm-res"), sel = 0, shown = ITEMS, opener = null;

  function draw() {
    res.innerHTML = shown.length ? shown.map(function (it, i) {
      var t = it[1] === "Command" ? "<code>" + esc(it[0]) + "</code>" : esc(it[0]);
      return '<li role="option" id="mm-o' + i + '" aria-selected="' + (i === sel) + '" data-i="' + i + '"><span>' + t + '</span><span class="kind">' + it[1] + "</span></li>";
    }).join("") : '<li class="empty" role="presentation">No matches. Try “dry-run”, “keychain” or “trust”.</li>';
    var s = res.querySelector('[aria-selected="true"]');
    if (s) { s.scrollIntoView({ block: "nearest" }); q.setAttribute("aria-activedescendant", s.id); } else { q.removeAttribute("aria-activedescendant"); }
  }
  function filter() {
    var toks = q.value.toLowerCase().split(/\s+/).filter(Boolean);
    shown = ITEMS.filter(function (it) { var h = (it[0] + " " + it[1]).toLowerCase(); return toks.every(function (t) { return h.indexOf(t) > -1; }); });
    sel = 0; draw();
  }
  function open(from) { opener = from || document.activeElement; scrim.classList.add("open"); q.value = ""; filter(); q.focus(); }
  function close() { scrim.classList.remove("open"); if (opener && opener.focus) opener.focus(); }
  function go(i) {
    var it = shown[i]; if (!it) return;
    var url = it[2], hash = url.indexOf("#") > -1 ? url.slice(url.indexOf("#")) : "";
    close();
    if (pageOf(url) === here) {
      var t = hash && document.querySelector(hash);
      if (t) { t.scrollIntoView({ behavior: reduce ? "auto" : "smooth", block: "start" }); history.replaceState(null, "", hash); }
    } else { location.href = url; }
  }
  [].forEach.call(document.querySelectorAll("[data-open-search]"), function (b) { b.addEventListener("click", function () { open(b); }); });
  scrim.addEventListener("mousedown", function (e) { if (e.target === scrim) close(); });
  res.addEventListener("click", function (e) { var li = e.target.closest("li[data-i]"); if (li) go(+li.getAttribute("data-i")); });
  q.addEventListener("input", filter);
  addEventListener("keydown", function (e) {
    var isOpen = scrim.classList.contains("open");
    var typing = /^(input|textarea|select)$/i.test((e.target.tagName || "")) || e.target.isContentEditable;
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") { e.preventDefault(); isOpen ? close() : open(); return; }
    if (!isOpen) {
      if (e.key === "/" && !typing && !e.metaKey && !e.ctrlKey && !e.altKey) { e.preventDefault(); open(); }
      else if (e.key === "Escape") menu(false);
      return;
    }
    if (e.key === "Escape") close();
    else if (e.key === "ArrowDown") { e.preventDefault(); sel = Math.min(sel + 1, shown.length - 1); draw(); }
    else if (e.key === "ArrowUp") { e.preventDefault(); sel = Math.max(sel - 1, 0); draw(); }
    else if (e.key === "Enter") { e.preventDefault(); go(sel); }
    else if (e.key === "Tab") { e.preventDefault(); q.focus(); }
  });
})();
