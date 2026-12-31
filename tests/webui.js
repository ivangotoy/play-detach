// Test of WebUI logic in module/webroot/app.js, called by tests/run.sh:
//   node tests/webui.js <repo root> <scratch folder>
// The functions are taken by name from the real app.js (never a copy) and run
// with a fake root bridge: exec() runs the command with sh, and STORAGE (internal
// storage as root sees it) is a folder in the scratch folder.
// Prints "ok <name>" / "FAIL <name>"; exits 1 when a check failed.
"use strict";
const fs = require("fs");
const path = require("path");
const cp = require("child_process");

const [root, work] = process.argv.slice(2);
const src = fs.readFileSync(path.join(root, "module/webroot/app.js"), "utf8");

// "const <name> = ...;" on one line
function constLine(name) {
  const m = src.match(new RegExp(`^const ${name} = .*;$`, "m"));
  if (!m) throw new Error(`app.js: const ${name} not found`);
  return m[0];
}
// "[async ]function <name>(...) {" up to the first "}" at the start of a line
function fn(name) {
  const start = src.search(new RegExp(`^(async )?function ${name}\\(`, "m"));
  if (start < 0) throw new Error(`app.js: function ${name} not found`);
  const end = src.indexOf("\n}\n", start);
  if (end < 0) throw new Error(`app.js: end of function ${name} not found`);
  return src.slice(start, end + 2);
}

function load(storage, exec) {
  const body = [constLine("sq"), constLine("BACKUP_DIR"), fn("startDir"), "return { sq, startDir, BACKUP_DIR };"].join("\n");
  return new Function("STORAGE", "exec", body)(storage, exec);
}

const shExec = (cmd) => {
  const r = cp.spawnSync("sh", ["-c", cmd], { cwd: work, encoding: "utf8" });
  return Promise.resolve({ errno: r.status, stdout: r.stdout || "", stderr: r.stderr || "" });
};

let fails = 0;
function check(name, good) {
  console.log(`${good ? "ok" : "FAIL"} ${name}`);
  if (!good) fails++;
}

async function main() {
  // startDir: the Play-Detach folder, Download when Play-Detach is missing or
  // a link, internal storage when neither can be used
  const s1 = path.join(work, "s1");
  fs.mkdirSync(path.join(s1, "Play-Detach"), { recursive: true });
  fs.mkdirSync(path.join(s1, "Download"));
  check("startDir: the Play-Detach folder", (await load(s1, shExec).startDir()) === `${s1}/Play-Detach`);

  const s2 = path.join(work, "s2");
  fs.mkdirSync(path.join(s2, "Download"), { recursive: true });
  fs.mkdirSync(path.join(work, "elsewhere"));
  fs.symlinkSync(path.join(work, "elsewhere"), path.join(s2, "Play-Detach"));
  check("startDir: Play-Detach as a link is not used, Download is", (await load(s2, shExec).startDir()) === `${s2}/Download`);

  const s3 = path.join(work, "s3");
  fs.mkdirSync(s3);
  fs.symlinkSync(path.join(work, "elsewhere"), path.join(s3, "Download"));
  check("startDir: no usable folder, internal storage", (await load(s3, shExec).startDir()) === s3);

  const outside = async () => ({ errno: 0, stdout: "/etc\n", stderr: "" });
  check("startDir: an answer outside internal storage is not used", (await load(s1, outside).startDir()) === s1);

  // sq: any text reaches the shell as one argument, never as shell code
  const { sq } = load(s1, shExec);
  const texts = [
    ["a quote", "it's"],
    ["a command substitution", "$(touch pwned)"],
    ["backquotes", "`touch pwned`"],
    ["quotes and a backslash", "a'b'\\'c"],
    ["a newline", "line\nline"],
    ["an empty text", ""],
  ];
  for (const [label, text] of texts) {
    const r = cp.spawnSync("sh", ["-c", `printf %s ${sq(text)}`], { cwd: work, encoding: "utf8" });
    check(`sq: ${label} passed as text`, r.status === 0 && r.stdout === text);
  }
  check("sq: nothing ran from a quoted text", !fs.existsSync(path.join(work, "pwned")));

  // syncLangFromFile: the language file and the module description are
  // written only when they differ from the language on the page
  const lw = path.join(work, "lang");
  fs.mkdirSync(lw);
  const langFile = path.join(lw, "lang");
  const prop = path.join(lw, "module.prop");
  const sync = (saved, pageLang) => {
    const calls = { save: [], set: [] };
    const I18N = {
      lang: pageLang,
      hasSaved: () => saved,
      isLang: (l) => ["en", "ru", "zh"].includes(l),
      description: (l) => `Desc ${l} - text`,
      set(l) {
        calls.set.push(l);
        this.lang = l;
      },
    };
    const body = [fn("syncLangFromFile"), "return syncLangFromFile;"].join("\n");
    const f = new Function("exec", "LANG_FILE", "MODDIR", "I18N", "relabel", "saveLang", body)(
      shExec,
      langFile,
      lw,
      I18N,
      () => {},
      (l) => calls.save.push(l)
    );
    return f().then(() => calls);
  };
  const setFiles = (lang, desc) => {
    if (lang === null) fs.rmSync(langFile, { force: true });
    else fs.writeFileSync(langFile, lang);
    fs.writeFileSync(prop, `id=play-detach\ndescription=${desc}\nversion=x\n`);
  };
  setFiles("en\n", "Desc en - text");
  let c = await sync(true, "en");
  check("syncLang: file and description match, nothing written", c.save.length === 0);
  setFiles(null, "Desc en - text");
  c = await sync(true, "en");
  check("syncLang: no language file, it is written", c.save.join() === "en");
  setFiles("en\n", "Old text");
  c = await sync(true, "en");
  check("syncLang: other description, it is written", c.save.join() === "en");
  setFiles("ru\n", "Desc ru - text");
  c = await sync(false, "en");
  check("syncLang: no saved choice, the file language is used", c.set.join() === "ru" && c.save.length === 0);

  // readState: the status line decision (state and phase) from the output of
  // `play-detach status`, the number of detached apps and, only while the
  // self-check has no answer, the last module log line
  const stateBody = [constLine("FAIL_STEPS"), constLine("lines"), 'let logCache = { loaded: -1, line: "" };', "let lastStatus = null;",
    fn("readState"), "return readState;"].join("\n");
  const state = async (status, detached, logLine) => {
    const calls = [];
    const fake = async (cmd) => {
      calls.push(cmd);
      if (cmd === "CLI status") return { errno: 0, stdout: status, stderr: "" };
      if (cmd.startsWith("logcat")) {
        // the last n lines when the command ends with "| tail -n <n>"
        const tl = cmd.match(/\| tail -n (\d+)$/);
        const all = (logLine || "").split("\n");
        return { errno: 0, stdout: tl ? all.slice(-Number(tl[1])).join("\n") : logLine || "", stderr: "" };
      }
      return { errno: 1, stdout: "", stderr: "" };
    };
    const s = await new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => detached)();
    return { s, logRead: calls.some((c) => c.startsWith("logcat")) };
  };
  const now = Math.floor(Date.now() / 1000);
  const st = (kv) => Object.entries({ loaded: now - 100, list_changed: now - 200, store_changed: 0, hook: "ok", not_loaded: 0, ...kv })
    .map(([k, v]) => `${k}=${v}`).join("\n") + "\nzygisk=Zygisk Next 1.0\nActive: the Play Store uses the current list.\n";
  const is = (r, stateName, phase) => r.s.state === stateName && r.s.phase === phase;
  let r = await state(st({}), 0);
  check("readState: no detached app = idle", is(r, "idle", "none"));
  r = await state(st({}), 2);
  check("readState: hook ok, list loaded = ok", is(r, "ok", "ok") && !r.logRead && r.s.zygisk === "Zygisk Next 1.0");
  for (const step of ["field", "binder", "plt", "api", "list", "reverted"]) {
    r = await state(st({ hook: step }), 2);
    check(`readState: hook ${step} = error`, is(r, "error", "fail"));
  }
  r = await state(st({ not_loaded: 1 }), 2);
  check("readState: not loaded by Zygisk = error", is(r, "error", "notloaded"));
  r = await state(st({ store_changed: now - 50 }), 2);
  check("readState: Play Store updated after the last start = warn", is(r, "warn", "store"));
  r = await state(st({ list_changed: now - 10 }), 2);
  check("readState: list changed after the last start = pending", is(r, "warn", "pending"));
  r = await state(st({ hook: "unknown" }), 2, `${now}.1 1 1 E PlayDetach: libbinder.so is not mapped`);
  check("readState: no self-check, error in the log = error with its text", is(r, "error", "log") && r.logRead && r.s.logError === "libbinder.so is not mapped");
  r = await state(st({ hook: "unknown", loaded: 0 }), 2, `${now}.1 1 1 I PlayDetach: active in Play Store, 2 package(s) detached, API 36`);
  check("readState: never loaded, active in the log = ok", is(r, "ok", "ok"));
  // Any app can log with the PlayDetach tag: only lines of root or of the
  // Play Store's uid (store_uid) count ("<date> <time> <uid> <pid> <tid> <level> ...")
  const ul = (uid, rest) => `12-08 10:00:00.000 ${uid} 1234 1234 ${rest}`;
  r = await state(st({ hook: "unknown", loaded: 0, store_uid: 10123 }), 2,
    [ul(" root", "I PlayDetach: active in Play Store, 2 package(s) detached, API 36"), ul("10999", "E PlayDetach: PLT hook failed")].join("\n"));
  check("readState: a later error line of another app makes no false error", is(r, "ok", "ok") && r.s.logError === "");
  r = await state(st({ hook: "unknown", store_uid: 10123 }), 2,
    [ul(" root", "E PlayDetach: libbinder.so is not mapped"), ul("10999", "I PlayDetach: active in Play Store, 2 package(s) detached, API 36")].join("\n"));
  check("readState: a later active line of another app hides no error", is(r, "error", "log") && r.s.logError === "libbinder.so is not mapped");
  // play-detach status fails: an error, never a green status from an old
  // log line, and the counters of the last read stay (no reload, no lost marks)
  {
    let res = { errno: 0, stdout: st({ apps_changed: 111, history_changed: 222, autodetach: "on", detached: 2 }), stderr: "" };
    const calls = [];
    const active = `${now}.1 1 1 I PlayDetach: active in Play Store, 2 package(s) detached, API 36`;
    const fake = async (cmd) => {
      calls.push(cmd);
      if (cmd === "CLI status") return res;
      if (cmd.startsWith("logcat")) return { errno: 0, stdout: active, stderr: "" };
      return { errno: 1, stdout: "", stderr: "" };
    };
    const read = new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => 2);
    let s = await read();
    check("readState: status read = ok", s.state === "ok" && s.ok);
    res = { errno: 1, stdout: "", stderr: "Error: cannot read the status" };
    calls.length = 0;
    s = await read();
    check("readState: status fails after a good read = error with its text",
      s.state === "error" && s.phase === "log" && s.logError === "Error: cannot read the status");
    check("readState: status fails, the counters of the last read stay",
      s.appsChanged === 111 && s.historyChanged === 222 && s.autodetach === true && s.detached === -1 && s.hook === "unknown");
    check("readState: status fails, the log is not read", !calls.some((c) => c.startsWith("logcat")));
    const first = new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => 2);
    res = { errno: 127, stdout: "", stderr: "" };
    s = await first();
    check("readState: first status read fails, an old active log line = error, not ok",
      s.state === "error" && s.phase === "log" && s.logError === "play-detach status gave no result");
    s = await (new Function("exec", "CLI", "updateCounts", stateBody)(fake, "CLI", () => 0))();
    // (the WebUI opened with a broken command line: no app marked detached)
    check("readState: status fails, no detached app known = error, not idle",
      s.state === "error" && s.phase === "log" && s.logError === "play-detach status gave no result");
  }

  // Texts: Russian and Chinese have every English key, and every key the
  // pages use by name exists
  const i18nSrc = fs.readFileSync(path.join(root, "module/webroot/i18n.js"), "utf8");
  const marker = "const STR = { en, ru, zh };";
  check("i18n: string tables found", i18nSrc.includes(marker));
  const win = {};
  new Function("window", "localStorage", "navigator", "document", i18nSrc.replace(marker, `${marker} window.__STR = STR;`))(
    win, { getItem: () => null, setItem() {} }, { language: "en" }, {});
  const STR = win.__STR || { en: {}, ru: {}, zh: {} };
  const enKeys = Object.keys(STR.en);
  for (const l of ["ru", "zh"]) {
    const missing = enKeys.filter((k) => !(k in STR[l]));
    check(`i18n: ${l} has every English key${missing.length ? ` (missing ${missing.join(" ")})` : ""}`, enKeys.length > 0 && missing.length === 0);
  }
  const used = new Set();
  for (const f of ["app.js", "help.js"]) {
    for (const m of fs.readFileSync(path.join(root, "module/webroot", f), "utf8").matchAll(/\bt\(\s*"([a-z0-9_]+)"\s*[,)]/g)) used.add(m[1]);
  }
  for (const f of ["index.html", "help.html"]) {
    for (const m of fs.readFileSync(path.join(root, "module/webroot", f), "utf8").matchAll(/data-i18n(?:-ph|-aria|-html)?="([a-z0-9_]+)"/g)) used.add(m[1]);
  }
  const unknown = [...used].filter((k) => !(k in STR.en));
  check(`i18n: every key used by name exists${unknown.length ? ` (unknown ${unknown.join(" ")})` : ""}`, used.size > 0 && unknown.length === 0);

  // the language save both pages send (i18n.js): run with the module's folders in the
  // scratch folder, it writes the language file and only the description line
  const I = win.PD_I18N;
  const sw = path.join(work, "save");
  fs.mkdirSync(path.join(sw, "mod"), { recursive: true });
  const swProp = path.join(sw, "mod/module.prop");
  for (const l of ["en", "ru", "zh"]) {
    fs.writeFileSync(swProp, "id=play-detach\ndescription=old text\nversion=x\n");
    let good = false;
    if (I && typeof I.saveCommand === "function") {
      const cmd = I.saveCommand(l).split(I.moddir).join(`${sw}/mod`).split(I.dataDir).join(`${sw}/data`);
      const r = cp.spawnSync("sh", ["-c", cmd], { cwd: work, encoding: "utf8" });
      const langOut = path.join(sw, "data/lang");
      good = r.status === 0 && fs.existsSync(langOut) && fs.readFileSync(langOut, "utf8") === `${l}\n` &&
        fs.readFileSync(swProp, "utf8") === `id=play-detach\ndescription=${STR[l].module_description}\nversion=x\n`;
    }
    check(`language save (${l}): the language file and the description line written, the rest kept`, good);
  }
  // both pages send that command when a language is chosen
  const saveI18N = { lang: "en", set(l) { this.lang = l; }, saveCommand: (l) => `SAVE ${l}` };
  const sent = [];
  const saveLang = new Function("exec", "I18N", [fn("saveLang"), "return saveLang;"].join("\n"))(async (c) => sent.push(c), saveI18N);
  await saveLang("ru");
  check("language save: the main page sends the command of i18n.js", sent.join() === "SAVE ru");
  const helpSrc = fs.readFileSync(path.join(root, "module/webroot/help.js"), "utf8");
  const hs = helpSrc.search(/^function chooseLang\(/m);
  const he = helpSrc.indexOf("\n}\n", hs);
  const helpSent = [];
  const helpWin = { scrollTo() {}, ksu: { exec: (c) => helpSent.push(c) } };
  if (hs >= 0 && he > hs) {
    new Function("I18N", "showLang", "window", `${helpSrc.slice(hs, he + 2)}\nreturn chooseLang;`)(saveI18N, () => {}, helpWin)("zh");
  }
  check("language save: the help page sends the command of i18n.js", helpSent.join() === "SAVE zh");

  // The installers the WebUI lists as never auto-detached are the ones the
  // command line skips (RESTORERS in module/play-detach)
  const cli = fs.readFileSync(path.join(root, "module/play-detach"), "utf8");
  const rm = cli.match(/^RESTORERS="([^"]*)"$/m);
  const builtin = new Function(`${constLine("BUILTIN_SKIP")} return BUILTIN_SKIP;`)();
  const restorers = rm ? rm[1].trim().split(/\s+/) : [];
  check("BUILTIN_SKIP matches RESTORERS of the command line",
    restorers.length > 0 && restorers.length === builtin.size && restorers.every((x) => builtin.has(x)));

  // App menu: the installed version, from the root manager's package info
  // (read with the labels when the list loads, and for apps pm finds later),
  // shown for installed apps only
  const elems = {};
  const el$ = (id) => (elems[id] = elems[id] || { id, hidden: true, textContent: "", replaceChildren() {} });
  const infos = {
    "com.example.a": { packageName: "com.example.a", appLabel: "App A", versionName: "4.2.1", isSystem: false },
    "com.example.b": { packageName: "com.example.b", appLabel: "App B", versionName: "", isSystem: false },
    "com.example.n": { packageName: "com.example.n", appLabel: "App N", versionName: "7.0", isSystem: false },
  };
  const appsMap = new Map();
  const menuBody = [
    constLine("PKG_RE"),
    fn("addApp"),
    fn("loadPackages"),
    fn("loadInstallers"),
    "let sheetApp = null;",
    fn("openAppSheet"),
    "return { loadPackages, loadInstallers, openAppSheet };",
  ].join("\n");
  const menu = new Function(
    "apps", "hasPkgApi", "listPackages", "getPackagesInfo", "nextFrame", "exec", "lines", "selected",
    "$", "t", "installerName", "lastChange", "when", "srcText", "makeIcon", menuBody
  )(
    appsMap, true,
    (type) => (type === "user" ? ["com.example.a", "com.example.b"] : []),
    (pkgs) => pkgs.map((p) => infos[p]).filter(Boolean),
    async () => {}, async () => ({ errno: 1, stdout: "", stderr: "" }),
    (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), new Set(),
    el$, (k, ...a) => `${k}:${a.join(",")}`, (i) => i, () => null, (x) => x, (x) => x, () => ({})
  );
  await menu.loadPackages();
  await menu.loadInstallers(Promise.resolve({
    errno: 0, stderr: "",
    stdout: "package:com.example.a  installer=com.android.vending\npackage:com.example.b  installer=null\npackage:com.example.n  installer=null\n",
  }));
  appsMap.set("com.example.gone", { pkg: "com.example.gone", label: "com.example.gone", system: false, installed: false, detached: true, version: "1.0" });
  const shown = (pkg) => {
    menu.openAppSheet(appsMap.get(pkg));
    return el$("app-ver").hidden ? null : el$("app-ver").textContent;
  };
  check("app menu: the installed version is shown", shown("com.example.a") === "app_version:4.2.1");
  check("app menu: an app installed after the list loaded shows its version", shown("com.example.n") === "app_version:7.0");
  check("app menu: no version known, no version line", shown("com.example.b") === null);
  check("app menu: an app that is not installed shows no version", shown("com.example.gone") === null);
  infos["com.example.a"] = { ...infos["com.example.a"], versionName: "4.3.0" };
  check("app menu: an app updated after the list loaded shows its new version", shown("com.example.a") === "app_version:4.3.0");
  delete infos["com.example.a"];
  check("app menu: no package info now, the known version stays", shown("com.example.a") === "app_version:4.3.0");

  // reloadList: the detached marks change only when the list could be read
  const listApps = new Map();
  let listRes = { errno: 0, stdout: "com.example.a\ncom.example.gone\n", stderr: "" };
  const reload = new Function(
    "apps", "exec", "CLI", "lines", "render", "loadAutoLog", "showAutoNote",
    [constLine("PKG_RE"), fn("loadDetached"), fn("reloadList"), "return reloadList;"].join("\n")
  )(
    listApps, async () => listRes, "CLI", (x) => x.split("\n").map((l) => l.trim()).filter(Boolean),
    () => {}, async () => {}, () => {}
  );
  listApps.set("com.example.a", { pkg: "com.example.a", installed: true, detached: false });
  listApps.set("com.example.b", { pkg: "com.example.b", installed: true, detached: true });
  await reload();
  check("reloadList: the list read marks the detached apps",
    listApps.get("com.example.a").detached && !listApps.get("com.example.b").detached && listApps.get("com.example.gone").detached);
  listRes = { errno: 1, stdout: "", stderr: "Error: cannot read the list" };
  await reload();
  check("reloadList: the list cannot be read, the shown marks stay",
    listApps.get("com.example.a").detached && listApps.has("com.example.gone"));

  // loadAutoLog: the log of automatically detached apps comes from play-detach autolog;
  // a failed read keeps the shown log (as loadHistory does)
  const autoCmds = [];
  let autoRes = { errno: 0, stdout: "1700000000 com.example.a\n1700000100 skip 7\nnot a line\n", stderr: "" };
  const autoLoad = new Function(
    "exec", "CLI", "lines",
    [constLine("PKG_RE"), "let autoLog = [];", fn("loadAutoLog"), "return { loadAutoLog, get: () => autoLog };"].join("\n")
  )(
    async (cmd) => (autoCmds.push(cmd), autoRes),
    "CLI", (x) => x.split("\n").map((l) => l.trim()).filter(Boolean)
  );
  await autoLoad.loadAutoLog();
  check("loadAutoLog: the log is read with play-detach autolog", autoCmds.join() === "CLI autolog");
  const autoWant = JSON.stringify([{ time: 1700000000, pkg: "com.example.a" }, { time: 1700000100, skip: 7 }]);
  check("loadAutoLog: an app entry and a skip entry, other lines left out", JSON.stringify(autoLoad.get()) === autoWant);
  autoRes = { errno: 1, stdout: "", stderr: "cat: /data/adb/play-detach/auto.log: I/O error" };
  await autoLoad.loadAutoLog();
  check("loadAutoLog: the log cannot be read, the shown log stays", JSON.stringify(autoLoad.get()) === autoWant);

  // loadSkip / setSkip: play-detach autoskip exits 1 when the auto-skip file
  // cannot be read; add/remove print the new list, exit 0 only when changed
  const skipCmds = [];
  let skipRes = { errno: 0, stdout: "com.example.inst\nnot a name!\n", stderr: "" };
  const skipToasts = [];
  const skip = new Function(
    "exec", "CLI", "lines", "sq", "toast", "t", "installerName",
    [constLine("PKG_RE"), "let skipSet = null;", fn("loadSkip"), fn("setSkip"), "return { loadSkip, setSkip, get: () => skipSet };"].join("\n")
  )(
    async (cmd) => (skipCmds.push(cmd), skipRes),
    "CLI", (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), (x) => `'${x}'`,
    (msg, bad) => skipToasts.push(`${bad ? "error" : "info"}:${msg}`), (k, ...a) => `${k}:${a.join(",")}`, (x) => x
  );
  await skip.loadSkip();
  check("loadSkip: the list is read with play-detach autoskip, other lines left out",
    skipCmds.join() === "CLI autoskip" && JSON.stringify([...skip.get()]) === '["com.example.inst"]');
  skipRes = { errno: 1, stdout: "", stderr: "Error: cannot read /data/adb/play-detach/auto-skip" };
  await skip.loadSkip();
  check("loadSkip: the list cannot be read, the installer box is hidden (no list)", skip.get() === null);
  const skipBox = { checked: true, disabled: false };
  skipRes = { errno: 1, stdout: "", stderr: "Error: cannot read /data/adb/play-detach/auto-skip" };
  await skip.setSkip("com.example.more", skipBox);
  check("setSkip: the change fails, the switch goes back with the error",
    skipCmds.pop() === "CLI autoskip add 'com.example.more'" && skipBox.checked === false && !skipBox.disabled &&
    skipToasts.pop() === "error:Error: cannot read /data/adb/play-detach/auto-skip");
  skipBox.checked = true;
  skipRes = { errno: 0, stdout: "com.example.inst\ncom.example.more\n", stderr: "" };
  await skip.setSkip("com.example.more", skipBox);
  check("setSkip: the printed new list is taken, the switch stays on",
    JSON.stringify([...skip.get()]) === '["com.example.inst","com.example.more"]' && skipBox.checked === true &&
    skipToasts.pop() === "info:t_skip_on:com.example.more");

  // restore: "Restored N" only when the restored list could be read
  const toasts = [];
  const restoreFn = new Function(
    "$", "change", "exec", "CLI", "sq", "toast", "STORAGE", "t", "apps", "lines", "render", "refreshStatus", "updateCounts",
    [constLine("PKG_RE"), fn("loadDetached"), fn("restore"), "return restore;"].join("\n")
  )(
    el$, async () => ({ errno: 0, stdout: "", stderr: "" }), async () => listRes, "CLI", (x) => `'${x}'`,
    (msg, bad) => toasts.push(`${bad ? "error" : "info"}:${msg}`), "/sdcard", (k, ...a) => `${k}:${a.join(",")}`,
    listApps, (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), () => {}, () => {}, () => 0
  );
  listRes = { errno: 0, stdout: "com.example.a\n", stderr: "" };
  await restoreFn("/sdcard/Play-Detach/b.txt");
  check("restore: the list read, Restored is shown", toasts.pop() === "info:t_restored:0");
  listRes = { errno: 1, stdout: "", stderr: "Error: cannot read the list" };
  toasts.length = 0;
  await restoreFn("/sdcard/Play-Detach/b.txt");
  check("restore: the list cannot be read, only the error is shown",
    toasts.length === 1 && toasts[0] === "error:Error: cannot read the list");

  // restore with merge (Add to list): the file's apps are added with play-detach import,
  // the shown marks stay; without merge it is still a restore
  const changed = [];
  const mergeFn = new Function(
    "$", "change", "exec", "CLI", "sq", "toast", "STORAGE", "t", "apps", "lines", "render", "refreshStatus", "updateCounts",
    [constLine("PKG_RE"), fn("loadDetached"), fn("restore"), "return restore;"].join("\n")
  )(
    el$, async (cmd) => (changed.push(cmd), { errno: 0, stdout: "", stderr: "" }), async () => listRes, "CLI", (x) => `'${x}'`,
    (msg, bad) => toasts.push(`${bad ? "error" : "info"}:${msg}`), "/sdcard", (k, ...a) => `${k}:${a.join(",")}`,
    listApps, (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), () => {}, () => {}, () => 0
  );
  listApps.clear();
  listApps.set("com.example.a", { pkg: "com.example.a", installed: true, detached: true });
  listApps.set("com.example.b", { pkg: "com.example.b", installed: true, detached: false });
  listApps.set("com.example.c", { pkg: "com.example.c", installed: true, detached: false });
  listRes = { errno: 0, stdout: "com.example.a\ncom.example.b\n", stderr: "" };
  toasts.length = 0;
  await mergeFn("/sdcard/Play-Detach/b.txt", true);
  check("restore, Add to list: the file is imported, not restored", changed.pop() === "CLI import '/sdcard/Play-Detach/b.txt'");
  check("restore, Add to list: the apps on the list stay detached, the added one is too, Added 1 is shown",
    listApps.get("com.example.a").detached && listApps.get("com.example.b").detached && !listApps.get("com.example.c").detached &&
    toasts.length === 1 && toasts[0] === "info:t_added:1");
  listRes = { errno: 1, stdout: "", stderr: "Error: cannot read the list" };
  toasts.length = 0;
  await mergeFn("/sdcard/Play-Detach/b.txt", true);
  check("restore, Add to list, the list cannot be read: the shown marks stay, only the error is shown",
    listApps.get("com.example.a").detached && listApps.get("com.example.b").detached &&
    toasts.length === 1 && toasts[0] === "error:Error: cannot read the list");
  listRes = { errno: 0, stdout: "com.example.c\n", stderr: "" };
  await mergeFn("/sdcard/Play-Detach/b.txt");
  check("restore without Add to list: still a restore that replaces the marks",
    changed.pop() === "CLI restore '/sdcard/Play-Detach/b.txt'" && !listApps.get("com.example.a").detached && listApps.get("com.example.c").detached);

  // loadHistory: a failed read keeps the shown history
  let histRes = { errno: 0, stdout: "1700000000 detach user com.example.a\n", stderr: "" };
  const hist = new Function(
    "exec", "CLI", "lines",
    [constLine("PKG_RE"), "let changes = [];", fn("loadHistory"), "return { loadHistory, get: () => changes };"].join("\n")
  )(async () => histRes, "CLI", (x) => x.split("\n").map((l) => l.trim()).filter(Boolean));
  await hist.loadHistory();
  check("loadHistory: the history is read", hist.get().length === 1 && hist.get()[0].pkg === "com.example.a");
  histRes = { errno: 1, stdout: "", stderr: "Error: cannot read the history" };
  await hist.loadHistory();
  check("loadHistory: the history cannot be read, the shown history stays", hist.get().length === 1);

  // askClear: once a log was cleared, nothing of it stays on screen, also when it
  // cannot be read again right after the clear
  for (const kind of ["auto", "hist"]) {
    let pending = null;
    const clr = new Function(
      "exec", "change", "CLI", "lines", "confirmAsk", "toast", "t", "showAutoNote", "refreshStatus",
      [constLine("PKG_RE"), 'let autoLog = [{ time: 1700000000, pkg: "com.example.a" }];',
        'let changes = [{ time: 1700000000, what: "detach", src: "user", pkg: "com.example.a" }];',
        fn("loadAutoLog"), fn("loadHistory"), fn("askClear"), "return { askClear, auto: () => autoLog, hist: () => changes };"].join("\n")
    )(
      async () => ({ errno: 1, stdout: "", stderr: "Error: cannot read" }), async () => ({ errno: 0, stdout: "", stderr: "" }), "CLI",
      (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), (a, b, c, action) => (pending = action()),
      () => {}, (k) => k, () => {}, async () => {}
    );
    clr.askClear(kind);
    await pending;
    check(`askClear (${kind}): cleared, the log cannot be read again, nothing of it is shown`, clr[kind]().length === 0);
  }

  // The confirm sheet: ask() with a second choice shows it and its button runs
  // that choice; without one the button is hidden and runs nothing
  const confirmSrc = (() => {
    const a = src.indexOf('  const confirm = $("confirm");');
    const b = src.indexOf("\n  };\n", a);
    const c = src.indexOf('  $("confirm-yes").addEventListener("click"');
    const alt = src.indexOf('  $("confirm-alt").addEventListener("click"', c);
    const d = src.indexOf("\n  });\n", alt);
    if (a < 0 || b < 0 || c < 0 || alt < 0 || d < 0) throw new Error("app.js: the confirm sheet code not found");
    return `${src.slice(a, b + 5)}\n${src.slice(c, d + 6)}`;
  })();
  const cfEls = {};
  const cf$ = (id) => (cfEls[id] ||= { hidden: true, textContent: "", on: {}, addEventListener(ev, h) { this.on[ev] = h; } });
  const ask = new Function("$", `${confirmSrc}\nreturn ask;`)(cf$);
  const ran = [];
  ask("title", "text", "yes", () => ran.push("yes"), ["second", () => ran.push("alt")]);
  check("confirm: a second choice is shown with its label", cfEls["confirm-alt"].hidden === false && cfEls["confirm-alt"].textContent === "second");
  cfEls["confirm-alt"].on.click();
  check("confirm: the second choice's button runs it and closes the sheet", ran.join() === "alt" && cfEls.confirm.hidden === true);
  ran.length = 0;
  ask("title", "text", "yes", () => ran.push("yes"));
  check("confirm: without a second choice its button is hidden", cfEls["confirm-alt"].hidden === true);
  cfEls["confirm-alt"].on.click();
  cfEls["confirm-yes"].on.click();
  check("confirm: without a second choice its button runs nothing, yes runs the action", ran.join() === "yes");

  // renderSettings: the lines of the self-check in Status and settings
  const sheetLines = (stv) => {
    const doc = { createElement: () => ({ append() {} }) };
    new Function(
      "st", "$", "t", "when", "document", "renderSkip", "renderHistory", "autoApps", "autoLog", "labelOf",
      [constLine("FAIL_STEPS"), fn("renderSettings"), "renderSettings();"].join("\n")
    )(stv, el$, (k, ...a) => `${k}:${a.join(",")}`, (x) => x, doc, () => {}, () => {}, () => [], [], (x) => x);
    return el$("check-lines").items.map((li) => li.textContent);
  };
  el$("check-lines").replaceChildren = function (...items) { this.items = items; };
  el$("recent-list").replaceChildren = () => {};
  el$("check").dataset = {};
  const base = { state: "error", phase: "log", loaded: 0, hook: "unknown", storeChanged: 0, storeVersion: "", zygisk: "", autodetach: false };
  let lns = sheetLines({ ...base, ok: true, logError: "libbinder.so is not mapped" });
  check("settings: status read, never started = the never-started line", lns.includes("chk_never:"));
  lns = sheetLines({ ...base, ok: false, logError: "Error: root is required" });
  check("settings: status not read = no never-started line, the error is shown",
    !lns.includes("chk_never:") && lns.includes("Error: root is required"));

  // The main list (fork rows). visibleApps: the tab, the Sideloaded filter and
  // the search (label or package name) pick the apps; not installed come
  // first, then detached, then by name in any case
  const listOf = () => new Map([
    ["com.example.zeta", { pkg: "com.example.zeta", label: "Zeta", system: false, installed: true, detached: false, sideloaded: true }],
    ["com.example.alpha", { pkg: "com.example.alpha", label: "alpha", system: false, installed: true, detached: false, sideloaded: false }],
    ["com.example.beta", { pkg: "com.example.beta", label: "Beta", system: false, installed: true, detached: true, sideloaded: false }],
    ["com.example.gone", { pkg: "com.example.gone", label: "com.example.gone", system: false, installed: false, detached: true, sideloaded: false }],
    ["com.android.sys", { pkg: "com.android.sys", label: "System One", system: true, installed: true, detached: true, sideloaded: false }],
  ]);
  const shownApps = (tabName, q, side) =>
    new Function("apps", "tab", "query", "sideOnly", [fn("visibleApps"), "return visibleApps();"].join("\n"))(listOf(), tabName, q, side)
      .map((a) => a.pkg).join(" ");
  check("list: User apps, not installed first, then detached, then by name in any case",
    shownApps("user", "", false) === "com.example.gone com.example.beta com.example.alpha com.example.zeta");
  check("list: User apps with Sideloaded on shows only sideloaded apps", shownApps("user", "", true) === "com.example.zeta");
  check("list: System apps", shownApps("system", "", false) === "com.android.sys");
  check("list: Detached shows the detached apps of both kinds", shownApps("detached", "", true) === "com.example.gone com.example.beta com.android.sys");
  check("list: the search finds a label in any case", shownApps("user", "ZET", false) === "com.example.zeta");
  check("list: the search finds a package name", shownApps("user", "example.al", false) === "com.example.alpha");
  check("list: the search finds a label that is not in the package name", shownApps("system", "one", false) === "com.android.sys");

  // toggle: the switch shows the new state at once and goes back with the
  // error when the command fails; a re-attached app that is not installed
  // leaves the list
  const tg = { sent: [], toasts: [], refreshed: 0, res: { errno: 0, stdout: "", stderr: "" } };
  const tgApps = listOf();
  const toggleFn = new Function(
    "apps", "change", "CLI", "toast", "t", "updateCounts", "refreshStatus", [fn("toggle"), "return toggle;"].join("\n")
  )(
    tgApps, async (cmd) => (tg.sent.push(cmd), tg.res), "CLI", (msg, bad) => tg.toasts.push(`${bad ? "error" : "info"}:${msg}`),
    (k, ...a) => `${k}:${a.join(",")}`, () => {}, () => tg.refreshed++
  );
  const tgRow = () => ({ on: null, removed: false, classList: { toggle(c, v) { if (c === "on") this.row.on = v; } }, remove() { this.removed = true; } });
  const mkRow = () => { const r = tgRow(); r.classList.row = r; return r; };
  let row = mkRow();
  let box = { checked: true, disabled: false };
  tg.res = { errno: 1, stdout: "", stderr: "Error: cannot write the list\n" };
  await toggleFn(tgApps.get("com.example.alpha"), box, row);
  check("toggle: a failed add puts the switch back and shows the error, the app stays attached",
    tg.sent.pop() === "CLI add com.example.alpha" && box.checked === false && row.on === false && box.disabled === false &&
    tgApps.get("com.example.alpha").detached === false && tg.toasts.pop() === "error:Error: cannot write the list" && tg.refreshed === 0);
  tg.res = { errno: 0, stdout: "", stderr: "" };
  row = mkRow();
  box = { checked: true, disabled: false };
  await toggleFn(tgApps.get("com.example.alpha"), box, row);
  check("toggle: an add that works marks the app detached",
    tgApps.get("com.example.alpha").detached === true && row.on === true && tg.toasts.pop() === "info:t_detached:alpha" && tg.refreshed === 1);
  row = mkRow();
  box = { checked: false, disabled: false };
  await toggleFn(tgApps.get("com.example.gone"), box, row);
  check("toggle: a re-attached app that is not installed leaves the list",
    tg.sent.pop() === "CLI remove com.example.gone" && !tgApps.has("com.example.gone") && row.removed === true);
  row = mkRow();
  box = { checked: false, disabled: false };
  await toggleFn(tgApps.get("com.example.beta"), box, row);
  check("toggle: a re-attached installed app stays on the list", tgApps.get("com.example.beta").detached === false && row.removed === false);

  // Several apps at once: one command for all of them; applySelected sends only
  // the apps that change, removeGhosts the detached apps that are not installed
  const bk = { sent: [], toasts: [], stopped: 0, res: { errno: 0, stdout: "", stderr: "" } };
  const bkApps = listOf();
  bkApps.set("com.example.ghost", { pkg: "com.example.ghost", label: "com.example.ghost", system: false, installed: false, detached: true });
  const bkSel = new Set();
  const many = new Function(
    "apps", "change", "CLI", "toast", "t", "selected", "stopSelect", "refreshStatus", "render",
    [fn("bulk"), fn("applySelected"), fn("removeGhosts"), "return { bulk, applySelected, removeGhosts };"].join("\n")
  )(
    bkApps, async (cmd) => (bk.sent.push(cmd), bk.res), "CLI", (msg, bad) => bk.toasts.push(`${bad ? "error" : "info"}:${msg}`),
    (k, ...a) => `${k}:${a.join(",")}`, bkSel, () => bk.stopped++, () => {}, () => {}
  );
  check("bulk: no apps, no command", (await many.bulk([], true)) === true && bk.sent.length === 0);
  ["com.example.alpha", "com.example.beta", "com.example.zeta", "com.example.unknown"].forEach((p) => bkSel.add(p));
  bk.res = { errno: 1, stdout: "", stderr: "Error: cannot write the list" };
  await many.applySelected(true);
  check("applySelected: a failed command changes no mark and keeps the selection",
    bk.sent.pop() === "CLI add com.example.alpha com.example.zeta" && !bkApps.get("com.example.alpha").detached &&
    !bkApps.get("com.example.zeta").detached && bk.stopped === 0 && bk.toasts.pop() === "error:Error: cannot write the list");
  bk.res = { errno: 0, stdout: "", stderr: "" };
  await many.applySelected(true);
  check("applySelected: only the selected apps that change are sent, then marked, the selection ends",
    bk.sent.pop() === "CLI add com.example.alpha com.example.zeta" && bkApps.get("com.example.alpha").detached &&
    bkApps.get("com.example.zeta").detached && bk.stopped === 1 && bk.toasts.pop() === "info:t_n_detached:2");
  await many.removeGhosts();
  check("removeGhosts: the detached apps that are not installed are removed with one command and leave the list",
    bk.sent.pop() === "CLI remove com.example.gone com.example.ghost" && !bkApps.has("com.example.gone") &&
    !bkApps.has("com.example.ghost") && bkApps.has("com.example.beta") && bk.toasts.pop() === "info:t_n_removed:2");
  await many.bulk(["com.example.beta"], false);
  check("bulk: a re-attached installed app stays on the list", bkApps.has("com.example.beta") && !bkApps.get("com.example.beta").detached);

  // cleanName: the backup file name has no folder part and ends in .txt
  const named = (v) => new Function("$", [fn("cleanName"), "return cleanName();"].join("\n"))(() => ({ value: v }));
  check("cleanName: slashes and backslashes are removed, .txt is added", named(" ../a/b\\c ") === "..abc.txt");
  check("cleanName: a name that ends in .txt in any case stays", named("list.TXT") === "list.TXT");
  check("cleanName: an empty name or only slashes stays empty", named("  ") === "" && named("/\\") === "");

  // listText: the copied list names the detached apps, sorted; tests/fork.sh
  // imports the written copy with the real play-detach
  const copied = new Function("apps", [fn("listText"), "return listText();"].join("\n"))(listOf());
  check("listText: a header line and the detached apps, sorted",
    copied.n === 3 && copied.text === "# Play Detach list, 3 package(s)\ncom.android.sys\ncom.example.beta\ncom.example.gone\n");
  fs.writeFileSync(path.join(work, "list-copy.txt"), copied.text);

  // The module version in the header: read with `play-detach version` (which prints
  // "<version> (versionCode N)"), shown as the version only; nothing shown when it fails.
  // The start code between the language sync and the app list is run with a fake exec.
  const vStart = src.indexOf("\n  syncLangFromFile();\n");
  const vEnd = src.indexOf("\n  // The app list from the root manager", vStart);
  const vSrc = vStart >= 0 && vEnd > vStart ? src.slice(vStart + "\n  syncLangFromFile();\n".length, vEnd) : "";
  const headerVersion = async (res) => {
    const sent = [];
    let shown = 0;
    const get = new Function("exec", "CLI", "MODDIR", "showVersion", `let moduleVersion = "";\n${vSrc}\nreturn () => moduleVersion;`)(
      async (cmd) => (sent.push(cmd), res), "CLI", "/mod", () => shown++
    );
    await new Promise((r) => setTimeout(r, 0));
    return { sent: sent.join("|"), version: get(), shown };
  };
  let hv = await headerVersion({ errno: 0, stdout: "v1.5.3-ci21 (versionCode 30)\n", stderr: "" });
  check("version: read with play-detach version, the version shown without its versionCode",
    hv.sent === "CLI version" && hv.version === "v1.5.3-ci21" && hv.shown === 1);
  hv = await headerVersion({ errno: 1, stdout: "", stderr: "Error: cannot read the version from /mod/module.prop" });
  check("version: play-detach version fails, no version shown", hv.version === "" && hv.shown === 0);

  // The commands the page sends, run by the real play-detach (with stand-ins
  // for the Android commands, a data folder and a storage folder of its own):
  // every call the page makes with arguments is taken and does its work
  const rc = path.join(work, "real-command");
  const rcData = path.join(rc, "data");
  const rcStorage = path.join(rc, "storage");
  const rcBackups = path.join(rcStorage, "Play-Detach");
  [path.join(rc, "stubs"), rcData, rcBackups].forEach((d) => fs.mkdirSync(d, { recursive: true }));
  const script = (file, text) => fs.writeFileSync(file, `#!/bin/sh\n${text}\n`, { mode: 0o755 });
  const rcStubs = { id: "echo 0", pidof: "exit 1", pm: "echo 'package:com.example.alpha  installer=com.example.store'" };
  for (const c of ["id", "am", "cmd", "su", "magisk", "logcat", "dumpsys", "pidof", "pm"]) script(path.join(rc, "stubs", c), rcStubs[c] || "exit 0");
  const rcCli = path.join(rc, "play-detach");
  script(rcCli, `PATH="${rc}/stubs:$PATH" PD_BB=1 PD_DATA_DIR="${rcData}" PD_STORAGE="${rcStorage}" \\\n` +
    `  exec "${process.env.SH || "sh"}" "${root}/module/play-detach" "$@"`);
  const rcLines = (file) => {
    const f = path.join(rcData, file);
    return fs.existsSync(f) ? fs.readFileSync(f, "utf8").split("\n").filter(Boolean).join(" ") : "";
  };
  const rcApps = listOf();
  for (const a of rcApps.values()) a.detached = false;
  const rcToasts = [];
  const rcEls = { "picker-name": { value: "" } };
  const rcPage = new Function(
    "$", "exec", "change", "CLI", "STORAGE", "apps", "toast", "t", "confirmAsk", "localStorage",
    [
      constLine("PKG_RE"), constLine("sq"), constLine("lines"),
      `const picker = { dir: "${rcBackups}" }; const st = null; const AUTO_SEEN_KEY = "k"; const selected = new Set();`,
      "let autoLog = [], changes = [], skipSet = null;",
      "const niceDir = (x) => x, installerName = (x) => x;",
      "const render = () => {}, refreshStatus = async () => {}, updateCounts = () => 0, stopSelect = () => {}, renderSkip = () => {}, showAutoNote = () => {};",
      ...["toggle", "bulk", "reattachAll", "cleanName", "saveBackup", "loadAutoBackup", "setAutoBackup", "loadDetached", "restore", "loadAutoLog",
        "loadHistory", "askClear", "loadSkip", "setSkip", "setAutoDetach"].map(fn),
      "return { toggle, bulk, reattachAll, saveBackup, loadAutoBackup, setAutoBackup, restore, loadAutoLog, loadHistory, askClear, loadSkip, setSkip,",
      "  setAutoDetach, autoLog: () => autoLog, changes: () => changes, skip: () => [...skipSet].join(\" \") };",
    ].join("\n")
  )(
    (id) => (rcEls[id] ||= { hidden: false, checked: false, disabled: false }), shExec, shExec, rcCli, rcStorage, rcApps,
    (msg, bad) => rcToasts.push(`${bad ? "error" : "info"}:${msg}`), (k) => k, (a, b, c, action) => (rcEls.pending = action()),
    { getItem: () => null, setItem: () => {} }
  );
  // the messages since the last call, none of them an error
  const rcFine = () => rcToasts.length > 0 && rcToasts.splice(0).every((m) => m.startsWith("info:"));
  const rcRow = { classList: { toggle() {} }, remove() {} };

  await rcPage.toggle(rcApps.get("com.example.alpha"), { checked: true }, rcRow);
  check("real command: one app detached", rcFine() && rcLines("detach.list") === "com.example.alpha");
  let rcGood = await rcPage.bulk(["com.example.beta", "com.example.zeta", "com.android.sys"], true);
  check("real command: several apps detached at once",
    rcGood && rcLines("detach.list") === "com.android.sys com.example.alpha com.example.beta com.example.zeta");
  await rcPage.toggle(rcApps.get("com.example.zeta"), { checked: false }, rcRow);
  rcGood = await rcPage.bulk(["com.android.sys", "com.example.alpha"], false);
  check("real command: one app and several apps re-attached", rcFine() && rcGood && rcLines("detach.list") === "com.example.beta");

  rcEls["picker-name"].value = "My list, it's $HOME";
  await rcPage.saveBackup();
  const rcFile = path.join(rcBackups, "My list, it's $HOME.txt");
  check("real command: a backup under a name with spaces, a quote and a dollar sign",
    rcFine() && fs.existsSync(rcFile) && /^com\.example\.beta$/m.test(fs.readFileSync(rcFile, "utf8")));
  await rcPage.reattachAll();
  check("real command: all apps re-attached", rcFine() && rcLines("detach.list") === "");
  await rcPage.toggle(rcApps.get("com.example.alpha"), { checked: true }, rcRow);
  await rcPage.restore(rcFile, true);
  check("real command: the apps of that backup added to the list", rcFine() && rcLines("detach.list") === "com.example.alpha com.example.beta");
  await rcPage.restore(rcFile);
  check("real command: that backup restored", rcFine() && rcLines("detach.list") === "com.example.beta");

  await rcPage.setAutoBackup(false, {});
  await rcPage.loadAutoBackup();
  rcGood = rcFine() && rcEls["auto-switch"].checked === false && fs.existsSync(path.join(rcData, "no-auto-backup"));
  await rcPage.setAutoBackup(true, {});
  await rcPage.loadAutoBackup();
  check("real command: the automatic backup switched off and on",
    rcGood && rcFine() && rcEls["auto-switch"].checked === true && !fs.existsSync(path.join(rcData, "no-auto-backup")));
  await rcPage.setAutoDetach(true);
  rcGood = rcFine() && fs.existsSync(path.join(rcData, "auto-detach"));
  await rcPage.setAutoDetach(false);
  check("real command: auto-detach switched on and off", rcGood && rcFine() && !fs.existsSync(path.join(rcData, "auto-detach")));
  await rcPage.setSkip("com.example.store", { checked: true });
  await rcPage.loadSkip();
  rcGood = rcFine() && rcPage.skip() === "com.example.store" && rcLines("auto-skip") === "com.example.store";
  await rcPage.setSkip("com.example.store", { checked: false });
  check("real command: an installer excluded and included again", rcGood && rcFine() && rcPage.skip() === "" && rcLines("auto-skip") === "");

  fs.writeFileSync(path.join(rcData, "auto.log"), "1700000000 com.example.beta\n");
  await rcPage.loadHistory();
  await rcPage.loadAutoLog();
  rcGood = rcPage.changes().length === rcLines("history.log").split(" detach ").length + rcLines("history.log").split(" reattach ").length - 2 &&
    rcPage.changes().length > 0 && rcPage.autoLog().length === 1;
  rcPage.askClear("hist");
  await rcEls.pending;
  rcPage.askClear("auto");
  await rcEls.pending;
  check("real command: the history and the log of auto-detached apps read, then cleared",
    rcGood && rcFine() && rcLines("history.log") === "" && rcLines("auto.log") === "" && rcPage.changes().length === 0 && rcPage.autoLog().length === 0);

  // Restore and Add to list with the real play-detach command (root and the
  // Play Store are stand-ins) and backup files that are whole, cut off, empty
  // or have a line taken out
  const rw = path.join(work, "restore");
  for (const d of ["bin", "data", "storage/Play-Detach", "storage/Download"]) fs.mkdirSync(path.join(rw, d), { recursive: true });
  fs.writeFileSync(path.join(rw, "bin/id"), "#!/bin/sh\necho 0\n", { mode: 0o755 });
  fs.writeFileSync(path.join(rw, "bin/am"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  const rs = `${rw}/storage`;
  const rsList = path.join(rw, "data/detach.list");
  const rsFile = `${rs}/Download/copy.txt`;
  const rsEnv = { ...process.env, PATH: `${rw}/bin:${process.env.PATH}`, PD_BB: "1", PD_DATA_DIR: `${rw}/data`, PD_STORAGE: rs };
  const rsExec = async (cmd) => {
    const r = cp.spawnSync("sh", ["-c", cmd], { cwd: work, encoding: "utf8", env: rsEnv });
    return { errno: r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
  };
  const restoreFile = async (text, merge) => {
    fs.writeFileSync(rsList, "com.example.keep\ncom.example.stay\n");
    fs.writeFileSync(rsFile, text);
    const shownApps = new Map(["keep", "stay", "a", "b"].map((n) => [`com.example.${n}`,
      { pkg: `com.example.${n}`, installed: true, detached: n === "keep" || n === "stay" }]));
    const marked = () => [...shownApps.values()].filter((a) => a.detached).map((a) => a.pkg).sort().join(" ");
    const said = [];
    const run = new Function(
      "$", "change", "exec", "CLI", "toast", "STORAGE", "t", "apps", "lines", "render", "refreshStatus", "updateCounts",
      [constLine("PKG_RE"), constLine("sq"), fn("loadDetached"), fn("restore"), "return restore;"].join("\n")
    )(
      el$, rsExec, rsExec, `${sq(process.env.SH || "sh")} ${sq(path.join(root, "module/play-detach"))}`,
      (msg, bad) => said.push(`${bad ? "error" : "info"}:${msg}`), rs, (k, ...a) => `${k}:${a.join(",")}`,
      shownApps, (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), () => {}, () => {},
      () => marked().split(" ").filter(Boolean).length
    );
    await run(rsFile, merge);
    return { said, marked: marked(), list: fs.readFileSync(rsList, "utf8").trim().split("\n").join(" ") };
  };
  const bkHead = (n) => `# Play Detach backup, 2001-02-03 04:05, ${n} package(s)\n`;
  const kept = "com.example.keep com.example.stay";
  // the command's own error, not the general text for a command that says nothing
  const refused = (r) => r.said.length === 1 && r.said[0].startsWith("error:") && !r.said[0].startsWith("error:e_restore_backup") &&
    r.marked === kept && r.list === kept;
  check("restore of a backup that was cut off: the error is shown, the list and its marks stay",
    refused(await restoreFile(`${bkHead(4)}com.example.a\ncom.exa`)));
  check("restore of an empty file: the error is shown, the list and its marks stay", refused(await restoreFile("")));
  let rf = await restoreFile(`${bkHead(2)}com.example.a\ncom.example.b\n`);
  check("restore of a whole backup: its apps are marked, only Restored 2 is shown",
    rf.said.join("|") === "info:t_restored:2" && rf.marked === "com.example.a com.example.b" && rf.list === rf.marked);
  rf = await restoreFile(`${bkHead(3)}com.example.a\ncom.example.b\n`);
  check("restore of a backup with a line taken out: its apps are marked, Restored 2 is shown, no error",
    rf.said.includes("info:t_restored:2") && !rf.said.some((m) => m.startsWith("error:")) &&
    rf.marked === "com.example.a com.example.b" && rf.list === rf.marked);
  rf = await restoreFile("com.example.a\ncom.example.b");
  check("restore of a plain list without a line end: its apps are marked, only Restored 2 is shown",
    rf.said.join("|") === "info:t_restored:2" && rf.marked === "com.example.a com.example.b" && rf.list === rf.marked);
  rf = await restoreFile(`${bkHead(4)}com.example.a\ncom.example.b`, true);
  check("Add to list with a backup that was cut off: its apps are added, only Added 2 is shown",
    rf.said.join("|") === "info:t_added:2" && rf.marked === `com.example.a com.example.b ${kept}` && rf.list === rf.marked);
  rf = await restoreFile("", true);
  check("Add to list with an empty file: the error is shown, the list and its marks stay",
    rf.said.length === 1 && rf.said[0].startsWith("error:Error: no packages in ") && rf.marked === kept && rf.list === kept);
}

main().then(
  () => process.exit(fails ? 1 : 0),
  (e) => {
    console.log(`FAIL webui test: ${e.message}`);
    process.exit(1);
  }
);
