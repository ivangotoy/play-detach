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

// What the taken functions use of app.js besides the names a row gives them:
// state on one line (let, or a const with a plain value) and helper functions.
// Put before the body, so a function of app.js can keep state of its own.
function withOwn(given, body) {
  const own = new Map();
  for (const m of src.matchAll(/^(?:let (\w+)\b.*;|const (\w+) = (?:new (?:Weak)?(?:Map|Set)\(\)|[{[(\d"'`].*);)(?: *\/\/.*)?$/gm)) own.set(m[1] || m[2], () => m[0]);
  for (const m of src.matchAll(/^(?:async )?function (\w+)\(/gm)) own.set(m[1], () => fn(m[1]));
  for (const m of body.matchAll(/^(?:async )?function (\w+)\(|\b(?:let|const) (\w+) =|, (\w+) = /gm)) own.delete(m[1] || m[2] || m[3]);
  for (const name of given) own.delete(name);
  let all = body;
  for (let more = true; more; ) {
    more = false;
    for (const [name, text] of own) {
      if (!new RegExp(`(?<![.\\w"])${name}\\b`).test(all)) continue;
      own.delete(name);
      all = `${text()}\n${all}`;
      more = true;
    }
  }
  return all;
}

// A function with these given names around parts of app.js and what they use
const taken = (given, ...parts) => new Function(...given, withOwn(given, parts.join("\n")));

function load(storage, exec) {
  const body = [constLine("sq"), constLine("BACKUP_DIR"), fn("startDir"), "return { sq, startDir, BACKUP_DIR };"].join("\n");
  return new Function("STORAGE", "exec", body)(storage, exec);
}

const shExec = (cmd) => {
  const r = cp.spawnSync("sh", ["-c", cmd], { cwd: work, encoding: "utf8" });
  return Promise.resolve({ errno: r.status, stdout: r.stdout || "", stderr: r.stderr || "" });
};

// The programs of Android 10, the oldest version the module takes
// (https://android.googlesource.com/platform/system/core/+/main/shell_and_utilities/README.md)
const PHONE_TOOLS = `grep bzcat bzip2 bunzip2 awk getprop acpi base64 basename bc blkid blockdev cal cat chattr chcon chgrp chmod chown
  chroot chrt cksum clear cmp comm cp cpio cut date dd df diff dirname dmesg dos2unix du echo egrep env expand expr fallocate false fgrep
  file find flock fmt free getconf getenforce getfattr groups gunzip gzip head hostname iconv id install ionice kill killall ln log logname
  ls lsattr lsmod lsof md5sum microcom mkdir mkfifo mknod mktemp more mountpoint mv nc netstat nice nl nohup nproc od paste patch pgrep
  pidof pkill pmap printenv printf ps pwd pwdx readlink realpath renice rev rm rmdir sed seq setsid sha1sum sha224sum sha256sum sha384sum
  sha512sum sleep sort split stat strings stty sync tac tail tar taskset tee time timeout touch tr true truncate tty uname uniq unix2dos
  unlink uptime usleep uudecode uuencode uuidgen vmstat wc which whoami xargs xxd yes zcat`.split(/\s+/);
// the program with this name in the folders of PATH, or nothing
const onPath = (name) => (name.includes("/") ? [path.resolve(name)] : (process.env.PATH || "").split(":").filter(path.isAbsolute).map((d) => path.join(d, name)))
  .find((f) => { try { fs.accessSync(f, fs.constants.X_OK); return fs.statSync(f).isFile(); } catch { return false; } });

// The shells a command of the page can meet, each with only the programs of a phone
// (those of busybox when it is there) and these stand-ins: the sh of the tests, mksh
// (Android's), the busybox ash of a root manager, and dash. { name, run(cmd),
// started(): the programs started since the last call }; one that is not on PATH is
// named as skipped.
function phoneShells(what, dir, standIns = {}) {
  const bin = path.join(dir, "bin"), log = path.join(dir, "started");
  fs.mkdirSync(bin, { recursive: true });
  const busybox = onPath("busybox");
  const applets = new Set(busybox ? cp.spawnSync(busybox, ["--list"], { encoding: "utf8" }).stdout.split("\n") : []);
  const put = (name, text) => fs.writeFileSync(path.join(bin, name), `#!/bin/sh\necho ${name} >>"${log}"\n${text}\n`, { mode: 0o755 });
  for (const t of PHONE_TOOLS) {
    const own = applets.has(t) ? `"${busybox}" ${t}` : onPath(t) && `"${onPath(t)}"`;
    if (own) put(t, `exec ${own} "$@"`);
  }
  for (const [name, text] of Object.entries(standIns)) put(name, text);
  const started = () => { const all = fs.existsSync(log) ? fs.readFileSync(log, "utf8").split("\n").filter(Boolean) : []; fs.rmSync(log, { force: true }); return all; };
  const shells = [];
  for (const [name, file, ...args] of [["sh", onPath(process.env.SH || "sh")], ["mksh", onPath("mksh")], ["busybox ash", busybox, "ash"], ["dash", onPath("dash")]]) {
    if (!file) {
      console.log(`skip ${what}, in ${name} (no ${name})`);
      continue;
    }
    shells.push({ name, started, run(cmd) {
      const r = cp.spawnSync(file, [...args, "-c", cmd], { cwd: work, encoding: "utf8", env: { ...process.env, PATH: bin }, timeout: 30000, maxBuffer: 1 << 26 });
      return { errno: r.status === null ? 255 : r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
    } });
  }
  return shells;
}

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
  const stateBody = withOwn(["exec", "CLI", "updateCounts"], [constLine("FAIL_STEPS"), constLine("lines"), 'let logCache = { loaded: -1, line: "" };', "let lastStatus = null;",
    fn("readState"), "return readState;"].join("\n"));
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
  const st = (kv) => {
    const all = { loaded: now - 100, list_changed: now - 200, store_changed: 0, hook: "ok", not_loaded: 0, ...kv };
    // the last start has the current list, and the Play Store was not updated since
    const has = all.loaded > 0 && all.loaded >= all.list_changed && all.loaded >= all.store_changed;
    return Object.entries({ list_loaded: has ? 1 : 0, ...all }).map(([k, v]) => `${k}=${v}`).join("\n") + "\nzygisk=Zygisk Next 1.0\nActive: the Play Store uses the current list.\n";
  };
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
  for (const level of ["S", "?"]) {
    r = await state(st({ hook: "unknown", loaded: 0, store_uid: 10123 }), 2, ul("10999", `${level} PlayDetach: active in Play Store, 2 package(s) detached, API 36`));
    check(`readState: a line of another app at level ${level} that comes through is skipped by the page too`, is(r, "warn", "pending"));
  }
  // The same with the page's own command, run by the shells of a phone; logcat is a
  // stand-in that gives the whole log. A level of 8 is printed as S, a higher one as ?
  // (https://android.googlesource.com/platform/system/logging/+/main/liblog/logprint.cpp)
  const logDir = path.join(work, "phone-log"), logFile = path.join(logDir, "log");
  const logShells = phoneShells("readState: the log", logDir, { logcat: `exec cat "${logFile}"` });
  const ACTIVE = "PlayDetach: active in Play Store, 2 package(s) detached, API 36", LIBBINDER = "E PlayDetach: libbinder.so is not mapped";
  const ERROR = "error,log,libbinder.so is not mapped", PENDING = "warn,pending", STORE_LOG = { hook: "unknown", loaded: 0, store_uid: 10123 };
  const others = (n, level = "I") => Array(n).fill(ul("10999", `${level} PlayDetach: x`));
  // a page in this shell: look(status, log lines) gives what it makes of them; sent: its
  // commands that read the log, over: the lines each of them gave the page
  const logPage = (shell) => {
    const p = { sent: [], over: [] };
    let status = "";
    const read = new Function("exec", "CLI", "updateCounts", stateBody)(async (cmd) => {
      if (cmd === "CLI status") return { errno: 0, stdout: status, stderr: "" };
      if (!/\blogcat\b/.test(cmd)) return { errno: 1, stdout: "", stderr: "" };
      const res = shell.run(cmd);
      p.sent.push(cmd);
      p.over.push(res.stdout.split("\n").filter(Boolean).length);
      return res;
    }, "CLI", () => 2);
    p.look = async (kv, log) => {
      status = st(kv);
      fs.writeFileSync(logFile, log.map((l) => `${l}\n`).join(""));
      const s = await read();
      return [s.state, s.phase, s.logError].filter(Boolean).join();
    };
    return p;
  };
  // [what, log lines, wanted], ... each on a page of its own
  const logLooks = async (shell, kv, ...list) => {
    const seen = [];
    for (const [what, log, want] of list) seen.push([what, await logPage(shell).look(kv, log), want]);
    return alike(...seen);
  };
  for (const shell of logShells) {
    const row = (name, f) => pageRow(`readState: ${name} (${shell.name})`, f);
    for (const level of ["S", "?"]) {
      await row(`a line of another app at level ${level} is not the module's own`, () =>
        logLooks(shell, STORE_LOG, ...["10999", "1010999", "shell"].flatMap((uid) => [
          [`"active" of ${uid}`, [ul(uid, `${level} ${ACTIVE}`)], PENDING],
          [`an error in the text of ${uid}`, [ul(uid, `${level} PlayDetach: root 1234 1234 E PlayDetach: text of the other app`)], PENDING],
          [`"active" of ${uid} after the module's error`, [ul(" root", LIBBINDER), ul(uid, `${level} ${ACTIVE}`)], ERROR],
        ])));
    }
    await row("50 and more later lines of another app hide no error of the module", () =>
      logLooks(shell, STORE_LOG, ...[49, 50, 30000].map((n) => [`${n} lines`, [ul(" root", LIBBINDER), ...others(n)], ERROR])));
    await row("50 later lines of another app at the levels S and ? hide no error of the module", () =>
      logLooks(shell, STORE_LOG, ...["S", "?"].map((level) => [`level ${level}`, [ul(" root", LIBBINDER), ...others(50, level)], ERROR])));
    // logcat prints a divider before the first line from another log buffer
    // (https://android.googlesource.com/platform/system/logging/+/main/logcat/logcat.cpp)
    await row("the divider before another log buffer is not the module's own line", async () => {
      const look = (kv) => logLooks(shell, kv, ...[[LIBBINDER, ERROR], [`I ${ACTIVE}`, "ok,ok"]].map(([text, want]) =>
        [text, ["--------- beginning of main", ul(" root", text), "--------- beginning of crash"], want]));
      return alike(["the uid of the Play Store is known", await look(STORE_LOG), true], ["it is not known", await look({ ...STORE_LOG, store_uid: "" }), true]);
    });
    await row("lines of root and of the Play Store in every user count, at every level", () =>
      logLooks(shell, STORE_LOG, ...[" root", "    0", "10123", "1010123"].flatMap((uid) => [
        [`an error of ${uid}`, [...others(3), ul(uid, LIBBINDER), ...others(3)], ERROR],
        ...["I", "S", "?"].map((level) => [`"active" of ${uid} at level ${level}`, [...others(3), ul(uid, `${level} ${ACTIVE}`), ...others(3)], "ok,ok"]),
      ])));
    await row("a line without the uid column counts", () =>
      logLooks(shell, STORE_LOG, ["an error", [...others(3), `12-08 10:00:00.000  1234  1234 ${LIBBINDER}`], ERROR], ["the column is blank", [...others(3), `12-08 10:00:00.000        1234  1234 ${LIBBINDER}`], ERROR],
        ["active", [...others(3), `12-08 10:00:00.000  1234  1234 I ${ACTIVE}`], "ok,ok"]));
    await row("the uid of the Play Store is not known: a line of every app counts", async () => {
      const seen = [];
      for (const uid of [undefined, ""]) {
        const { store_uid: _, ...kv } = STORE_LOG;
        seen.push(await logLooks(shell, uid === undefined ? kv : { ...kv, store_uid: uid }, ["an error", [ul("10999", LIBBINDER)], ERROR], ["active", [ul("10999", `I ${ACTIVE}`)], "ok,ok"]));
      }
      return alike(["no uid, an empty one", seen.join("; "), "true; true"]);
    });
    await row("at most 50 lines of the log reach the page, the last ones of the module", async () => {
      const own = Array(200).fill(ul(" root", `I ${ACTIVE}`)), seen = [];
      for (const [what, kv, log] of [["the module's own", STORE_LOG, own], ["mixed", STORE_LOG, own.flatMap((l) => [l, ...others(1)])], ["the uid of the Play Store is not known", { hook: "unknown", loaded: 0 }, [...others(200), ...own]]]) {
        const p = logPage(shell);
        seen.push([what, await p.look(kv, [...log, ul(" root", LIBBINDER)]), ERROR], [`${what}: lines`, p.over.every((n) => n <= 50) || p.over.join(), true]);
      }
      return alike(...seen);
    });
    await row("the log is read once for a start of the Play Store, at each look in its first minute, with a command that begins with logcat", async () => {
      const p = logPage(shell), log = [ul(" root", LIBBINDER), ...others(60)], seen = [];
      const [old, later] = [now - 7200, now - 3600];
      shell.started();
      for (const loaded of [old, old, old, later, later, Math.floor(Date.now() / 1000), Math.floor(Date.now() / 1000)]) {
        await p.look({ ...STORE_LOG, loaded }, log);
        seen.push(shell.started().filter((c) => c === "logcat").length);
      }
      return alike(["readings at each look", seen.join(), "1,0,0,1,0,1,1"], ["other commands", p.sent.filter((c) => !c.startsWith("logcat ")).join() || "none", "none"]);
    });
  }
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
  // (read with the labels when the list loads, for apps pm finds later, and
  // again each time the menu opens), shown for installed apps only
  const elems = {};
  const el$ = (id) => (elems[id] = elems[id] || { id, hidden: true, textContent: "", replaceChildren() {} });
  const infos = {
    "com.example.a": { packageName: "com.example.a", appLabel: "App A", versionName: "4.2.1", isSystem: false },
    "com.example.b": { packageName: "com.example.b", appLabel: "App B", versionName: "", isSystem: false },
    "com.example.n": { packageName: "com.example.n", appLabel: "App N", versionName: "7.0", isSystem: false },
  };
  const appsMap = new Map();
  const menu = taken(
    ["apps", "hasPkgApi", "listPackages", "getPackagesInfo", "nextFrame", "exec", "lines", "selected",
      "$", "t", "installerName", "lastChange", "when", "srcText", "makeIcon", "CLI"],
    constLine("PKG_RE"),
    fn("addApp"),
    fn("loadPackages"),
    fn("loadInstallers"),
    "let sheetApp = null;",
    fn("openAppSheet"),
    "return { loadPackages, loadInstallers, openAppSheet };"
  )(
    appsMap, true,
    (type) => (type === "user" ? ["com.example.a", "com.example.b"] : []),
    (pkgs) => pkgs.map((p) => infos[p]).filter(Boolean),
    async () => {}, async () => ({ errno: 1, stdout: "", stderr: "" }),
    (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), new Set(),
    el$, (k, ...a) => `${k}:${a.join(",")}`, (i) => i, () => null, (x) => x, (x) => x, () => ({}), "CLI"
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
  const reload = taken(
    ["apps", "exec", "CLI", "lines", "render", "loadAutoLog", "showAutoNote"],
    constLine("PKG_RE"), fn("loadDetached"), fn("reloadList"), "return reloadList;"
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

  // loadSkip: play-detach autoskip exits 1 when the auto-skip file cannot be
  // read (the switches of the installers: with the rows of the whole page)
  const skipCmds = [];
  let skipRes = { errno: 0, stdout: "com.example.inst\nnot a name!\n", stderr: "" };
  const skipGiven = ["exec", "CLI", "lines", "renderSkip", "renderSettings"];
  const skip = new Function(...skipGiven,
    withOwn(skipGiven, [constLine("PKG_RE"), "let skipSet = null;", fn("loadSkip"), "return { loadSkip, get: () => skipSet };"].join("\n"))
  )(
    async (cmd) => (skipCmds.push(cmd), skipRes),
    "CLI", (x) => x.split("\n").map((l) => l.trim()).filter(Boolean), () => {}, () => {}
  );
  await skip.loadSkip();
  check("loadSkip: the list is read with play-detach autoskip, other lines left out",
    skipCmds.join() === "CLI autoskip" && JSON.stringify([...skip.get()]) === '["com.example.inst"]');
  skipRes = { errno: 1, stdout: "", stderr: "Error: cannot read /data/adb/play-detach/auto-skip" };
  await skip.loadSkip();
  check("loadSkip: the list cannot be read, the installer box is hidden (no list)", skip.get() === null);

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
  const hist = taken(
    ["exec", "CLI", "lines"],
    constLine("PKG_RE"), "let changes = [];", fn("loadHistory"), "return { loadHistory, get: () => changes };"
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
    const clr = taken(
      ["exec", "change", "CLI", "lines", "confirmAsk", "toast", "t", "showAutoNote", "refreshStatus"],
      constLine("PKG_RE"), 'let autoLog = [{ time: 1700000000, pkg: "com.example.a" }];',
        'let changes = [{ time: 1700000000, what: "detach", src: "user", pkg: "com.example.a" }];',
        fn("loadAutoLog"), fn("loadHistory"), fn("askClear"), "return { askClear, auto: () => autoLog, hist: () => changes };"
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
    const given = ["st", "$", "t", "when", "document", "renderSkip", "renderHistory", "autoApps", "autoLog", "labelOf"];
    new Function(...given,
      withOwn(given, [constLine("FAIL_STEPS"), fn("renderSettings"), "renderSettings();"].join("\n"))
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
  const rcGiven = ["$", "exec", "change", "CLI", "STORAGE", "apps", "toast", "t", "confirmAsk", "localStorage"];
  const rcPage = new Function(...rcGiven,
    withOwn(rcGiven, [
      constLine("PKG_RE"), constLine("sq"), constLine("lines"),
      `const picker = { dir: "${rcBackups}" }; const st = null; const AUTO_SEEN_KEY = "k"; const selected = new Set();`,
      "let autoLog = [], changes = [], skipSet = null;",
      "const niceDir = (x) => x, installerName = (x) => x;",
      "const render = () => {}, refreshStatus = async () => {}, updateCounts = () => 0, stopSelect = () => {}, renderSkip = () => {}, renderSettings = () => {}, showAutoNote = () => {};",
      ...["toggle", "bulk", "reattachAll", "cleanName", "saveBackup", "loadAutoBackup", "setAutoBackup", "loadDetached", "restore", "loadAutoLog",
        "loadHistory", "askClear", "loadSkip", "setSkip", "setAutoDetach"].map(fn),
      "return { toggle, bulk, reattachAll, saveBackup, loadAutoBackup, setAutoBackup, restore, loadAutoLog, loadHistory, askClear, loadSkip, setSkip,",
      "  setAutoDetach, autoLog: () => autoLog, changes: () => changes, skip: () => [...skipSet].join(\" \") };",
    ].join("\n"))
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

  // The status line after a reboot, from the output of the real play-detach
  // (root, pidof and the log are stand-ins): a report from before the boot is
  // not "Active", the list waits for the Play Store; a report of this boot is,
  // also with a clock corrected by a few seconds since
  const aw = path.join(work, "after-boot");
  for (const d of ["bin", "data", "storage", "noproc"]) fs.mkdirSync(path.join(aw, d), { recursive: true });
  const awBin = { id: 'echo "${AW_UID:-0}"', pidof: '[ -n "$AW_PID" ] && echo "$AW_PID"', logcat: '[ -z "$AW_LOG" ] || echo "$AW_LOG"', magisk: "exit 1" };
  for (const [c, text] of Object.entries(awBin)) fs.writeFileSync(path.join(aw, "bin", c), `#!/bin/sh\n${text}\n`, { mode: 0o755 });
  const awFile = (n) => path.join(aw, "data", n);
  // one status read of a page: rep = the last report in seconds after the
  // boot (null: none), its step (null: no saved self-check), env, the detached
  // apps the page knows, and the store file; the list is a minute older
  const awPage = () => {
    const env = { ...process.env, PATH: `${aw}/bin:${process.env.PATH}`, PD_BB: "1", PD_DATA_DIR: `${aw}/data`,
      PD_STORAGE: `${aw}/storage`, PD_PROC: `${aw}/noproc`, PD_FS_ROOT: aw };
    const now = {};
    const read = new Function("exec", "CLI", "updateCounts", stateBody)(
      async (cmd) => {
        const r = cp.spawnSync("sh", ["-c", cmd], { cwd: work, encoding: "utf8", env: { ...env, ...now.env } });
        return { errno: r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
      }, `${sq(process.env.SH || "sh")} ${sq(path.join(root, "module/play-detach"))}`, () => now.count);
    return async (rep, { step = "ok", env: e = {}, count = 1, store = "" } = {}) => {
      const boot = Math.floor(Date.now() / 1000) - Math.floor(Number(fs.readFileSync("/proc/uptime", "utf8").split(" ")[0]));
      const at = rep === null ? 0 : boot + rep;
      for (const n of ["status", "hook", "store"]) fs.rmSync(awFile(n), { force: true });
      fs.writeFileSync(awFile("detach.list"), "com.example.app\n");
      fs.utimesSync(awFile("detach.list"), (at || boot) - 60, (at || boot) - 60);
      if (at) fs.writeFileSync(awFile("status"), `loaded=${at} packages=1\n`);
      if (at && step) fs.writeFileSync(awFile("hook"), `hook=${step} api=36 at=${at}\n`);
      if (store) fs.writeFileSync(awFile("store"), store);
      Object.assign(now, { env: e, count });
      return { s: await read(), at };
    };
  };
  const awRead = (...a) => awPage()(...a);
  check("status after a reboot, the last report is an hour older than the boot = pending", is(await awRead(-3600), "warn", "pending"));
  check("status after a reboot, the last report is two minutes older than the boot = pending", is(await awRead(-120), "warn", "pending"));
  check("status after a reboot, the last report has no saved self-check = pending", is(await awRead(-3600, { step: null }), "warn", "pending"));
  for (const [n, s] of [["3 s before the boot by a clock corrected since", -3], ["in the second of the boot", 0], ["3 s after the boot", 3]]) {
    check(`status, a report ${n} = ok`, is(await awRead(s), "ok", "ok"));
  }
  r = await awRead(-3600);
  check("status after a reboot, before the Play Store reports: the time and the self-check of the last report stay",
    r.s.loaded === r.at && r.s.hook === "ok" && r.s.api === 36 && r.s.detached === 1);
  for (const step of ["plt", "reverted"]) {
    check(`status after a reboot, step ${step} of the last start = error`, is(await awRead(-3600, { step }), "error", "fail"));
  }
  check("status after a reboot, the Play Store runs without the module = error",
    is(await awRead(-3600, { env: { AW_PID: String(process.pid) } }), "error", "notloaded"));
  check("status after a reboot, the Play Store was updated since = warn",
    is(await awRead(-3600, { store: `code=84021 name=44.1 changed=${now}\n` }), "warn", "store"));
  check("status after a reboot, no detached app = idle", is(await awRead(-3600, { count: 0 }), "idle", "none"));
  check("status, no report saved but active in the log = ok",
    is(await awRead(null, { env: { AW_LOG: `${now}.1 root 1 1 I PlayDetach: active in Play Store, 1 package(s) detached, API 36` } }), "ok", "ok"));
  {
    // one page that stays open
    const page = awPage();
    const { at } = await page(-3600);
    r = await page(-3600, { env: { AW_UID: "2000" } });
    check("status after a reboot, then a status that cannot be read = error, the values of the last read stay",
      is(r, "error", "log") && r.s.logError.startsWith("Error: root is required") && r.s.loaded === at);
    r = await page(3);
    check("status after a reboot, once the Play Store reported = ok", is(r, "ok", "ok"));
    r = await page(3, { env: { AW_UID: "2000" } });
    check("status, a report of this boot, then a status that cannot be read = error, not ok", is(r, "error", "log"));
  }

  await pageRows();
}

// ---------------------------------------------------------------------------
// The whole page: index.html, i18n.js and app.js run in a small document, every
// command they send is run by sh with the real play-detach (stand-ins only for
// Android's commands and for the root manager's calls). The page has a clock of
// its own that is moved by hand: waits take no time, and every run is the same.
// The rows look only at what a person sees and at what is on the list.
// ---------------------------------------------------------------------------

// A small document: what a WebView does as far as the pages can use it
const VOID_TAGS = new Set(["meta", "link", "input", "br", "hr", "img"]);
const unEsc = (x) => x.replace(/&(amp|lt|gt|quot|nbsp);/g, (_, k) => ({ amp: "&", lt: "<", gt: ">", quot: '"', nbsp: "\u00a0" })[k]);
const camel = (k) => k.replace(/-(.)/g, (_, c) => c.toUpperCase());
const kebab = (k) => k.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);

class PageNode {
  constructor(doc) { this.ownerDocument = doc; this.parentNode = null; this.childNodes = []; this.handlers = []; }
  get parentElement() { return this.parentNode instanceof PageElement ? this.parentNode : null; }
  get isConnected() { let n = this; while (n.parentNode) n = n.parentNode; return n === this.ownerDocument || n.isDoc === true; }
  get firstChild() { return this.childNodes[0] || null; }
  get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
  get children() { return this.childNodes.filter((n) => n instanceof PageElement); }
  get firstElementChild() { return this.children[0] || null; }
  get lastElementChild() { return this.children[this.children.length - 1] || null; }
  get childElementCount() { return this.children.length; }
  sibling(d, list) { const l = this.parentNode ? this.parentNode[list] : []; return l[l.indexOf(this) + d] || null; }
  get nextSibling() { return this.sibling(1, "childNodes"); }
  get previousSibling() { return this.sibling(-1, "childNodes"); }
  get nextElementSibling() { return this.sibling(1, "children"); }
  get previousElementSibling() { return this.sibling(-1, "children"); }
  get textContent() { return this.childNodes.map((n) => n.textContent).join(""); }
  set textContent(v) { this.replaceChildren(...(v === "" || v === null ? [] : [String(v)])); }
  contains(n) { for (; n; n = n.parentNode) if (n === this) return true; return false; }
  insertAt(at, nodes) {
    for (const x of nodes) {
      const n = x instanceof PageNode ? x : this.ownerDocument.createTextNode(String(x));
      const next = n.isFragment ? [...n.childNodes] : [n];
      for (const c of next) {
        const mark = this.childNodes[at];
        if (c.parentNode) c.parentNode.drop(c);
        if (mark && mark !== c) at = this.childNodes.indexOf(mark);
        c.parentNode = this;
        this.childNodes.splice(at++, 0, c);
      }
    }
  }
  drop(n) {
    const active = this.ownerDocument.activeElement;
    if (active && n.contains(active)) this.ownerDocument.activeElement = this.ownerDocument.body;
    this.childNodes.splice(this.childNodes.indexOf(n), 1);
    n.parentNode = null;
  }
  append(...nodes) { this.insertAt(this.childNodes.length, nodes); }
  prepend(...nodes) { this.insertAt(0, nodes); }
  appendChild(n) { this.append(n); return n; }
  removeChild(n) { this.drop(n); return n; }
  insertBefore(n, ref) { this.insertAt(ref ? this.childNodes.indexOf(ref) : this.childNodes.length, [n]); return n; }
  replaceChild(n, old) { old.replaceWith(n); return old; }
  replaceChildren(...nodes) { for (const c of [...this.childNodes]) this.drop(c); this.append(...nodes); }
  before(...nodes) { this.parentNode.insertAt(this.parentNode.childNodes.indexOf(this), nodes); }
  after(...nodes) { this.parentNode.insertAt(this.parentNode.childNodes.indexOf(this) + 1, nodes); }
  replaceWith(...nodes) { if (!this.parentNode) return; this.before(...nodes); this.remove(); }
  remove() { if (this.parentNode) this.parentNode.drop(this); }
  addEventListener(type, fn, opt) { if (fn) this.handlers.push({ type, fn, once: !!(opt && opt.once) }); }
  removeEventListener(type, fn) { this.handlers = this.handlers.filter((h) => h.type !== type || h.fn !== fn); }
  dispatchEvent(e) {
    e.target = e.target || this;
    for (let n = this; n && !e.stopped; n = e.bubbles ? n.parentNode || (n.isDoc ? n.defaultView : null) : null) {
      e.currentTarget = n;
      for (const h of [...n.handlers]) {
        if (h.type !== e.type) continue;
        if (h.once) n.removeEventListener(h.type, h.fn);
        if (typeof h.fn === "function") h.fn.call(n, e);
        else h.fn.handleEvent(e);
      }
    }
    return !e.defaultPrevented;
  }
  *walk() { for (const c of this.childNodes) if (c instanceof PageElement) { yield c; yield* c.walk(); } }
  querySelectorAll(sel) { return [...this.walk()].filter((e) => e.matches(sel)); }
  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
}
class PageText extends PageNode {
  constructor(doc, text) { super(doc); this.data = text; }
  get textContent() { return this.data; }
  set textContent(v) { this.data = String(v); }
}
class PageEvent {
  constructor(type, o = {}) { Object.assign(this, { bubbles: false, defaultPrevented: false, clientX: 0, clientY: 0 }, o); this.type = type; }
  preventDefault() { this.defaultPrevented = true; }
  stopPropagation() { this.stopped = true; }
  stopImmediatePropagation() { this.stopped = true; }
}
class PageElement extends PageNode {
  constructor(doc, tag) {
    super(doc);
    this.localName = tag;
    this.attrs = new Map();
    this.style = { setProperty(k, v) { this[k] = v; }, removeProperty(k) { delete this[k]; } };
    this.dataset = new Proxy({}, {
      get: (_, k) => (typeof k === "string" && this.attrs.has(`data-${kebab(k)}`) ? this.attrs.get(`data-${kebab(k)}`) : undefined),
      set: (_, k, v) => (this.setAttribute(`data-${kebab(k)}`, v), true),
      has: (_, k) => this.attrs.has(`data-${kebab(k)}`),
      deleteProperty: (_, k) => (this.removeAttribute(`data-${kebab(k)}`), true),
    });
    Object.assign(this, { checked: false, disabled: false, value: "", scrollTop: 0 });
  }
  get tagName() { return this.localName.toUpperCase(); }
  getAttribute(k) { return this.attrs.has(k) ? this.attrs.get(k) : null; }
  hasAttribute(k) { return this.attrs.has(k); }
  setAttribute(k, v) {
    this.attrs.set(k, String(v));
    if (k === "checked" || k === "disabled") this[k] = true;
    if (k === "value") this.value = String(v);
    this.ownerDocument.changed(this, k);
  }
  removeAttribute(k) { this.attrs.delete(k); if (k === "disabled") this.disabled = false; this.ownerDocument.changed(this, k); }
  toggleAttribute(k, on = !this.attrs.has(k)) { if (on) this.setAttribute(k, ""); else this.removeAttribute(k); return on; }
  get classList() {
    const names = () => this.className.split(/\s+/).filter(Boolean);
    const put = (l) => (this.className = l.join(" "));
    return {
      contains: (c) => names().includes(c),
      add: (...cs) => put([...new Set([...names(), ...cs])]),
      remove: (...cs) => put(names().filter((n) => !cs.includes(n))),
      toggle(c, on = !names().includes(c)) { if (on) this.add(c); else this.remove(c); return on; },
    };
  }
  set innerHTML(html) { this.replaceChildren(); parseHtml(html, this); }
  matches(sel) { return sel.split(/,(?![^(]*\))/).some((s) => matchPath(this, s.trim().split(/\s*(>)\s*|\s+/).filter(Boolean))); }
  closest(sel) { for (let n = this; n instanceof PageElement; n = n.parentNode) if (n.matches(sel)) return n; return null; }
  focus() { if (this.isConnected) this.ownerDocument.activeElement = this; }
  blur() { this.ownerDocument.activeElement = this.ownerDocument.body; }
  select() {}
  scrollIntoView() {}
  getBoundingClientRect() { return { top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
  // A click: a label hands it on to its switch, as a browser does
  click() {
    if (this.disabled) return;
    const box = this.localName === "input" && this.getAttribute("type") === "checkbox";
    if (box) this.checked = !this.checked;
    const kept = this.dispatchEvent(new PageEvent("click", { bubbles: true }));
    if (box && !kept) this.checked = !this.checked;
    else if (box) for (const type of ["input", "change"]) this.dispatchEvent(new PageEvent(type, { bubbles: true }));
    else if (kept && this.localName === "label") { const i = this.querySelector("input"); if (i) i.click(); }
  }
}
for (const [prop, attr] of [["id", "id"], ["className", "class"], ["type", "type"], ["title", "title"], ["lang", "lang"], ["src", "src"], ["href", "href"]]) {
  Object.defineProperty(PageElement.prototype, prop, {
    get() { return this.getAttribute(attr) || ""; },
    set(v) { this.setAttribute(attr, v); },
  });
}
for (const attr of ["hidden", "inert"]) {
  Object.defineProperty(PageElement.prototype, attr, { get() { return this.hasAttribute(attr); }, set(v) { this.toggleAttribute(attr, !!v); } });
}
function matchPath(el, path) {
  if (!matchOne(el, path[path.length - 1])) return false;
  if (path.length === 1) return true;
  if (path[path.length - 2] === ">") return el.parentElement !== null && matchPath(el.parentElement, path.slice(0, -2));
  for (let n = el.parentElement; n; n = n.parentElement) if (matchPath(n, path.slice(0, -1))) return true;
  return false;
}
function matchOne(el, one) {
  const parts = one.match(/:not\([^)]*\)|\[[^\]]*\]|[#.:]?[\w*-]+/g) || [];
  if (!parts.length || parts.join("") !== one) throw new Error(`the test's document does not know the selector ${one}`);
  return parts.every((p) => {
    if (p === "*") return true;
    if (p[0] === "#") return el.id === p.slice(1);
    if (p[0] === ".") return el.classList.contains(p.slice(1));
    if (p.startsWith(":not(")) return !el.matches(p.slice(5, -1));
    if (p === ":checked" || p === ":disabled") return el[p.slice(1)];
    if (p === ":first-child") return el.previousElementSibling === null;
    if (p === ":last-child") return el.nextElementSibling === null;
    if (p[0] === "[") {
      const m = p.match(/^\[([\w-]+)(?:([~^$*]?)=["']?(.*?)["']?)?\]$/);
      const v = el.getAttribute(m[1]);
      if (v === null || m[3] === undefined) return v !== null;
      const w = m[3].replace(/\\(.)/g, "$1");
      return { "": v === w, "~": v.split(/\s+/).includes(w), "^": v.startsWith(w), $: v.endsWith(w), "*": v.includes(w) }[m[2]];
    }
    if (p[0] === ":") throw new Error(`the test's document does not know the selector ${one}`);
    return el.localName === p.toLowerCase();
  });
}
function parseHtml(html, into) {
  let at = into;
  for (const m of html.matchAll(/<!--[\s\S]*?-->|<!\w[^>]*>|<\/([\w-]+)\s*>|<([\w-]+)((?:\s+[\w:-]+(?:\s*=\s*"[^"]*")?)*)\s*(\/?)>|[^<]+/g)) {
    if (m[1]) {
      for (let n = at; n !== into; n = n.parentNode) if (n.localName === m[1].toLowerCase()) { at = n.parentNode; break; }
    } else if (m[2]) {
      const el = new PageElement(into.ownerDocument, m[2].toLowerCase());
      for (const a of m[3].matchAll(/([\w:-]+)(?:\s*=\s*"([^"]*)")?/g)) el.setAttribute(a[1], unEsc(a[2] || ""));
      at.append(el);
      if (!m[4] && !VOID_TAGS.has(el.localName)) at = el;
    } else if (m[0][0] !== "<") at.append(new PageText(into.ownerDocument, unEsc(m[0])));
  }
}

// The page's clock: timers run in their order when it is moved
class PageClock {
  constructor(now) { Object.assign(this, { now, seq: 0, timers: new Map(), after: null }); }
  set(fn, ms = 0, every = 0) {
    this.timers.set(++this.seq, { at: this.now + Math.max(0, Number(ms) || 0), n: this.seq, fn, every });
    return this.seq;
  }
  clear(id) { this.timers.delete(id); }
  async move(ms) {
    const end = this.now + ms;
    for (;;) {
      await new Promise((r) => setImmediate(r)); // everything that waits for no timer
      if (this.after) this.after();
      let id = 0, next = null;
      for (const [i, x] of this.timers) if (x.at <= end && (!next || x.at < next.at || (x.at === next.at && x.n < next.n))) [id, next] = [i, x];
      if (!next) break;
      this.now = next.at;
      if (next.every) Object.assign(next, { at: this.now + next.every, n: ++this.seq });
      else this.timers.delete(id);
      try { next.fn(); } catch (e) { console.log(`# ${e.stack}`); }
    }
    this.now = end;
  }
}

// The phone: the module's folders, Android's commands and the installed apps.
// Its files are kept here and written to the scratch folder when a command has
// to run: a command that was run before with the same files, at the same time
// when it changes something, gives what it gave then.
class Phone {
  constructor(dir) {
    this.dir = dir;
    this.known = new Map();
    this.onDisk = null;
    for (const d of ["bin", "mod", "proc", "storage/Play-Detach", "storage/Download"]) fs.mkdirSync(path.join(dir, d), { recursive: true });
    const put = (file, text) => fs.writeFileSync(path.join(dir, file), `#!/bin/sh\n${text}\n`, { mode: 0o755 });
    for (const c of ["am", "su", "magisk", "logcat"]) put(`bin/${c}`, "exit 0");
    // every app the phone knows; one on an adopted SD card has the card's volume, also
    // while the card is away
    put("bin/dumpsys", `[ "$*" = "package packages" ] || exit 0
echo "Packages:"
while read -r p k i there work id card; do
    printf '  Package [%s] (6f1d2ab):\\n    appId=%s\\n' "$p" "$id"
    [ "$card" != 1 ] || echo "    volumeUuid=5f3b1c9e-6a0d-4c57-9e0b-2d8f4a71c603"
done <"${dir}/data/pm-apps"`);
    put("bin/id", "echo 0");
    put("bin/pidof", "exit 1");
    // the time of the page's clock
    put("bin/date", 'case "$1" in +%s) echo "$PAGE_NOW" ;; *) echo "2001-02-03 04:05" ;; esac');
    const mv = cp.spawnSync("sh", ["-c", "command -v mv"], { encoding: "utf8" }).stdout.trim();
    put("bin/mv", `[ ! -f "${dir}/data/disk-full" ] || { echo "mv: No space left on device" >&2; exit 1; }\nexec "${mv}" "$@"`);
    // cmd hands these on to pm and to the list of users
    put("bin/cmd", `case "$1 $2" in "package "*) shift; exec "${dir}/bin/pm" "$@" ;; "user list") exec "${dir}/bin/pm" list users ;; esac`);
    put("bin/getprop", `v=13; [ ! -f "${dir}/data/pm-android" ] || read -r v <"${dir}/data/pm-android"
case "$1" in ro.build.version.release) echo "$v" ;; ro.build.version.sdk) case "$v" in 10) echo 29 ;; 11) echo 30 ;; 12) echo 31 ;; *) echo 33 ;; esac ;; esac`);
    // pm list packages: one line per app in no order, two spaces before
    // installer=; -u also names the apps that are removed for the user; pm path
    // says nothing and exits 1 for an app that is not there.
    // The users (AOSP, PackageManagerShellCommand.java and PackageManagerService.java):
    // without --user Android 13 lists the apps of all users, each line once, 10 to
    // 12 those of the main user 0 only. --user all: 13 the same, 11 and 12 every app
    // that is known, also one that was removed and has left its data, 10 nothing. An
    // unknown user has no apps. -U adds the ids last, " uid:10123"; since Android 13 one
    // for each user of the app, with commas (1010123 is app 10123 of user 10). The files
    // pm-android (the version, 13 without it) and pm-profile (there is a work profile,
    // user 10: running or off) say which
    put("bin/pm", `d="${dir}/data"
[ ! -f "$d/pm-fails" ] || { echo "cmd: Can't find service: package" >&2; exit 20; }
[ ! -f "$d/pm-empty" ] || exit 0
v=13; [ ! -f "$d/pm-android" ] || read -r v <"$d/pm-android"
if [ "$1 $2" = "list users" ]; then
    printf 'Users:\\n\\tUserInfo{0:Owner:c13} running\\n'
    [ ! -f "$d/pm-profile" ] || { read -r run <"$d/pm-profile"; [ "$run" = running ] && run=" running" || run=; printf '\\tUserInfo{10:Work profile:1030}%s\\n' "$run"; }
    exit 0
fi
what="$1 $2"
case "$what" in "list packages") shift 2; who=0; [ "$v" -lt 13 ] || who=all ;; "path "*) shift; who=0 ;; *) exit 255 ;; esac
kind= inst= gone= dis= uid= filter=
while [ $# -gt 0 ]; do
    case "$1" in
        -U) uid=1 ;; -3) kind=user ;; -s) kind=system ;; -i) inst=1 ;; -u) gone=1 ;; -d) dis=1 ;; -e) ;;
        --user)
            [ ! -f "$d/pm-no-user" ] || { echo "Error: Unknown option: --user"; exit 255; }
            shift; who=$1
            case "$who" in cur | current) who=0 ;; all) ;; '' | *[!0-9]*) echo "Error: java.lang.IllegalArgumentException: Bad user number: $who"; exit 255 ;; esac ;;
        -*) echo "Error: Unknown option: $1"; exit 255 ;;
        *) filter=$1 ;;
    esac
    shift
done
[ -z "$dis" ] || exit 0
[ "$who" != 10 ] || [ ! -f "$d/pm-fails-work" ] || { echo "cmd: Failure calling service package: Broken pipe (32)" >&2; exit 224; }
while read -r p k i there work id card; do
    case "$who$v" in
        0*) h=$there ;;
        all10) h=0 ;;
        all11 | all12) h=1 ;;
        all*) h=$there; [ "$work" != 1 ] || h=1 ;;
        *) h=0; [ "$who" != 10 ] || [ ! -f "$d/pm-profile" ] || h=$work ;;
    esac
    [ "$h" = 1 ] || [ -n "$gone" ] || continue
    case "$what" in
        path*) [ "$p" != "$filter" ] || { echo "package:/data/app/$p/base.apk"; exit 0; } ;;
        *)
            [ -z "$kind" ] || [ "$kind" = "$k" ] || continue
            u=$id
            case "$who$there$work" in 10*) u=10$id ;; all11) u=$id,10$id ;; all01) u=10$id ;; esac
            case "$p" in *"$filter"*) echo "package:$p\${inst:+  installer=$i}\${uid:+ uid:$u}" ;; esac ;;
    esac
done <"$d/pm-apps"
case "$what" in path*) exit 1 ;; esac
exit 0`);
    // the command's own folder is the repository: the copy only starts it
    put("mod/play-detach", `exec "${process.env.SH || "sh"}" "${root}/module/play-detach" "$@"`);
    this.env = { ...process.env, PATH: `${dir}/bin:${process.env.PATH}`, PD_BB: "1", PD_DATA_DIR: `${dir}/data`, PD_STORAGE: `${dir}/storage`, PD_PROC: `${dir}/proc` };
  }
  // an app keeps its id, unless it is said (id: it was installed again)
  idOf(a) {
    this.ids = this.ids || new Map();
    if (!this.ids.has(a.pkg)) this.ids.set(a.pkg, 10101 + this.ids.size);
    return a.id || this.ids.get(a.pkg);
  }
  setApps(apps) { this.files = { ...this.files, "data/pm-apps": { text: apps.map((a) => `${a.pkg} ${a.system ? "system" : "user"} ${a.by} ${a.gone ? 0 : 1} ${a.work ? 1 : 0} ${this.idOf(a)} ${a.card ? 1 : 0}\n`).join(""), time: 1 } }; }
  put(name, text) { this.files = { ...this.files, [`data/${name}`]: { text, time: Math.floor(this.clock.now / 1000) } }; }
  drop(name) { const { [`data/${name}`]: _, ...rest } = this.files; this.files = rest; }
  run(cmd) {
    const now = Math.floor(this.clock.now / 1000);
    const had = `${cmd}\n${JSON.stringify(Object.entries(this.files).sort())}`;
    const old = this.known.get(had) || this.known.get(`${now} ${had}`);
    if (old) {
      this.files = old.files;
      return old.res;
    }
    const at = (name) => path.join(this.dir, name);
    if (this.onDisk !== this.files) {
      fs.rmSync(at("data"), { recursive: true, force: true });
      fs.mkdirSync(at("data"));
      for (const [name, f] of Object.entries(this.files)) {
        fs.writeFileSync(at(name), f.text);
        fs.utimesSync(at(name), f.time, f.time);
      }
    }
    const real = cmd.split("/data/system/users").join(at("users")).split("/data/user").join(at("user")).split("/data/adb/modules/play-detach").join(at("mod")).split("/data/adb/play-detach").join(at("data")).split("/data/media/0").join(at("storage"));
    const r = cp.spawnSync("sh", ["-c", real], { cwd: work, encoding: "utf8", env: { ...this.env, PAGE_NOW: String(now) } });
    const back = (x) => (x || "").split(at("data")).join("/data/adb/play-detach").split(at("storage")).join("/data/media/0");
    const res = { errno: r.status, stdout: back(r.stdout), stderr: back(r.stderr) };
    const files = {};
    let same = true;
    for (const name of ["mod/module.prop", ...fs.readdirSync(at("data")).map((f) => `data/${f}`)]) {
      const s = fs.statSync(at(name));
      if (!s.isFile()) continue;
      const before = this.files[name];
      if (before && s.mtimeMs === before.time * 1000) files[name] = before;
      else {
        files[name] = { text: fs.readFileSync(at(name), "utf8"), time: now };
        fs.utimesSync(at(name), now, now);
        same = false;
      }
    }
    same = same && Object.keys(this.files).length === Object.keys(files).length;
    if (!same) this.files = files;
    this.onDisk = this.files;
    this.known.set(same ? had : `${now} ${had}`, { files: this.files, res });
    return res;
  }
  // the command line, used outside the page
  cli(args) {
    const r = this.run(`/data/adb/modules/play-detach/play-detach ${args}`);
    if (r.errno !== 0) throw new Error(`play-detach ${args}: ${r.stderr}`);
    return r.stdout;
  }
  listed() { return this.cli("list").split("\n").filter(Boolean).sort().join(" "); }
}

const PAGE_APPS = [
  { pkg: "com.example.gamma", label: "Gamma", by: "com.google.android.packageinstaller" },
  { pkg: "com.example.alpha", label: "Alpha", by: "com.android.vending" },
  { pkg: "com.example.delta", label: "Delta", by: "com.android.vending" },
  { pkg: "com.example.beta", label: "Beta", by: "com.android.vending" },
  { pkg: "com.example.video", label: "Video", system: true, by: "com.android.vending" },
  { pkg: "com.android.settings", label: "Settings", system: true, by: "null" },
];
const [ALPHA, BETA, GAMMA, DELTA, VIDEO, GONE] = ["alpha", "beta", "gamma", "delta", "video", "gone"].map((n) => `com.example.${n}`);
const PAGE_START = Math.floor(Date.now() / 1000) * 1000;
let phone = null;

// Opens the page. o.list: the detached apps; o.apps: the apps on the phone (gone:
// not there for the main user, work: there in the work profile, card: on an adopted
// SD card, with gone while the card is away, id: its app id);
// o.api false: a manager without the package calls; o.manager(what, apps,
// seconds since the start): what it answers for "user", "system" (names) and
// "info" (entries), undefined = as a manager that works; o.files: files in the
// data folder; o.fresh: the list was changed just now; o.each(p): called at
// every step of the clock; o.first: how long to wait for the first drawing;
// o.lang: the language the page remembers, null = none; o.bridge false: opened
// without a root manager; o.android: the version of the phone, o.profile: its work
// profile, "running" or "off"
async function openPage(o = {}) {
  phone = phone || new Phone(path.join(work, "page"));
  const clock = new PageClock(PAGE_START);
  phone.clock = clock;
  const hour = Math.floor(PAGE_START / 1000) - 3600;
  phone.files = { "mod/module.prop": { text: fs.readFileSync(path.join(root, "module/module.prop"), "utf8"), time: hour } };
  let apps = o.apps || PAGE_APPS;
  phone.setApps(apps);
  phone.put("no-auto-backup", "");
  phone.put("lang", "en\n");
  if (o.android) phone.put("pm-android", `${o.android}\n`);
  if (o.profile) phone.put("pm-profile", `${o.profile}\n`);
  for (const d of ["user", "users"]) fs.rmSync(path.join(phone.dir, d), { recursive: true, force: true });
  for (const u of o.profile ? ["0", "10"] : ["0"]) {
    for (const d of ["user", "users"]) fs.mkdirSync(path.join(phone.dir, d, u), { recursive: true });
    fs.writeFileSync(path.join(phone.dir, "users", `${u}.xml`), "");
  }
  // the Play Store has started since the list was changed, the module works
  phone.put("status", `loaded=${hour + 600} packages=1 api=4\n`);
  phone.put("hook", `hook=ok api=36 at=${hour + 600}\n`);
  if (o.list !== null) phone.put("detach.list", (o.list || []).map((n) => `${n}\n`).join(""));
  phone.put("seen.list", apps.filter((a) => !a.system && !a.gone).map((a) => `${a.pkg}\n`).sort().join(""));
  for (const [name, text] of Object.entries(o.files || {})) phone.put(name, text);
  for (const f of Object.values(phone.files)) f.time = Math.min(f.time, hour);
  if (o.fresh) phone.files["data/detach.list"].time = PAGE_START / 1000;

  const doc = new PageNode(null);
  doc.ownerDocument = doc;
  const win = { handlers: [], parentNode: null, scrollY: 0 };
  let watching = [];
  Object.assign(doc, {
    isDoc: true, defaultView: win, hidden: false, activeElement: null, readyState: "complete",
    get visibilityState() { return this.hidden ? "hidden" : "visible"; },
    createElement: (tag) => new PageElement(doc, tag.toLowerCase()),
    createElementNS: (_, tag) => new PageElement(doc, tag),
    createTextNode: (x) => new PageText(doc, String(x)),
    createDocumentFragment: () => Object.assign(new PageNode(doc), { isFragment: true }),
    getElementById: (id) => { for (const e of doc.walk()) if (e.id === id) return e; return null; },
    changed(target, attributeName) {
      for (const w of watching) {
        if (w.target !== target) continue;
        if (!w.records.length) queueMicrotask(() => w.fn(w.records.splice(0)));
        w.records.push({ type: "attributes", target, attributeName });
      }
    },
  });
  parseHtml(fs.readFileSync(path.join(root, "module/webroot/index.html"), "utf8"), doc);
  doc.documentElement = doc.querySelector("html");
  doc.head = doc.querySelector("head");
  doc.body = doc.activeElement = doc.querySelector("body");
  const box = new Map();
  const storage = { getItem: (k) => (box.has(k) ? box.get(k) : null), setItem: (k, v) => void box.set(k, String(v)), removeItem: (k) => void box.delete(k) };
  if (o.lang !== null) storage.setItem("pd-lang", o.lang || "en");
  const entries = [null];
  const go = (n) => clock.set(() => {
    if (n >= 0 || entries.length + n < 1) return;
    entries.splice(entries.length + n);
    win.dispatchEvent(new PageEvent("popstate"));
  });
  const p = { doc, win, clock, sent: [], holds: [], answers: [], scrolled: 0 };
  Object.assign(win, {
    document: doc, console, queueMicrotask, isSecureContext: true, innerHeight: 800,
    addEventListener: PageNode.prototype.addEventListener, removeEventListener: PageNode.prototype.removeEventListener, dispatchEvent: PageNode.prototype.dispatchEvent,
    localStorage: storage, sessionStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    navigator: { language: "en", languages: ["en"], clipboard: { writeText: async () => {} }, vibrate() {} },
    location: { href: "https://page.invalid/index.html", search: "", hash: "", reload() {} },
    history: { get state() { return entries[entries.length - 1]; }, get length() { return entries.length; }, pushState: (s) => void entries.push(s), replaceState: (s) => void (entries[entries.length - 1] = s), back: () => go(-1), go },
    MutationObserver: class {
      constructor(fn) { this.fn = fn; }
      observe(target) { watching.push({ target, fn: this.fn, records: [] }); }
      disconnect() { watching = watching.filter((w) => w.fn !== this.fn); }
    },
    Event: PageEvent, CustomEvent: PageEvent, HTMLElement: PageElement, Element: PageElement, Node: PageNode, CSS: { escape: (x) => x.replace(/[^\w-]/g, "\\$&") },
    setTimeout: (fn, ms) => clock.set(fn, ms), clearTimeout: (id) => clock.clear(id),
    setInterval: (fn, ms) => clock.set(fn, ms, Math.max(1, ms)), clearInterval: (id) => clock.clear(id),
    requestAnimationFrame: (fn) => clock.set(() => fn(clock.now - PAGE_START), 16), cancelAnimationFrame: (id) => clock.clear(id),
    requestIdleCallback: (fn) => clock.set(() => fn({ didTimeout: false, timeRemaining: () => 10 }), 1), cancelIdleCallback: (id) => clock.clear(id),
    performance: { now: () => clock.now - PAGE_START },
    Date: class extends Date { constructor(...a) { if (a.length) super(...a); else super(clock.now); } static now() { return clock.now; } },
    scrollTo() { p.scrolled++; },
  });
  win.window = win.self = win.globalThis = win;

  const seconds = () => (clock.now - PAGE_START) / 1000;
  const ofManager = (what, works) => {
    const own = o.manager && o.manager(what, apps, seconds());
    return JSON.stringify(own === undefined ? works() : own);
  };
  const info = (names) => names.map((n) => {
    const a = apps.find((x) => x.pkg === n && (!x.gone || x.work));
    return a ? { packageName: n, versionName: "1.0", versionCode: 1, appLabel: a.label, isSystem: !!a.system, uid: 10100 } : { packageName: n, error: "Package not found or inaccessible" };
  });
  win.ksu = {
    // the command runs at once, its answer comes a moment later
    exec(cmd, opt, cb) {
      p.sent.push({ cmd, at: clock.now });
      const own = p.answers.find((a) => a.what.test(cmd));
      const r = own ? own.give(cmd) : phone.run(cmd);
      const cut = (x) => x.replace(/\n$/, "");
      const answer = () => clock.set(() => typeof win[cb] === "function" && win[cb](r.errno, cut(r.stdout), cut(r.stderr)), 40);
      const hold = p.holds.find((h) => h.what.test(cmd));
      if (hold) hold.waiting.push(answer);
      else answer();
    },
  };
  if (o.bridge === false) delete win.ksu;
  else if (o.api !== false) {
    const names = (system) => apps.filter((a) => (!a.gone || a.work) && !!a.system === system).map((a) => a.pkg).sort();
    win.ksu.listPackages = (type) => ofManager(type, () => (type === "system" ? names(true) : type === "user" ? names(false) : [...names(false), ...names(true)].sort()));
    win.ksu.getPackagesInfo = (json) => ofManager("info", () => info(JSON.parse(json)));
  }

  const $ = (id) => doc.getElementById(id);
  // a row of the list: the label around a switch that names the package
  const rows = () => $("list").querySelectorAll("input").map((i) => i.closest("label") || i.parentNode);
  const nameOf = (r) => (r.querySelector(".pkg") || r).textContent.trim();
  Object.assign(p, {
    $, rows,
    row: (pkg) => rows().find((r) => nameOf(r) === pkg) || null,
    names: () => rows().map((r) => nameOf(r).replace(/^com\.(example|android)\./, "")).join(" "),
    // "on" or "off", "no row"
    sw: (pkg) => { const r = p.row(pkg); return r ? (r.querySelector("input").checked ? "on" : "off") : "no row"; },
    locked: (pkg) => { const r = p.row(pkg), i = r.querySelector("input"); return i.disabled || i.getAttribute("aria-disabled") === "true" || r.closest("[inert]") !== null; },
    ghost: (pkg) => { const r = p.row(pkg); return !!r && r.textContent.includes("Not installed"); },
    flip: (pkg) => p.row(pkg).click(),
    tap: (id) => $(id).click(),
    tab: (name) => doc.querySelectorAll(".tab").find((b) => b.dataset.tab === name).click(),
    search(text) { $("search").value = text; $("search").dispatchEvent(new PageEvent("input", { bubbles: true })); },
    language(l) { $("lang-btn").click(); doc.querySelectorAll("[data-lang]").find((b) => b.dataset.lang === l).click(); },
    wait: (ms) => clock.move(ms),
    count: (id) => Number($(id).textContent),
    toast: () => ($("toast").classList.contains("show") ? $("toast").textContent : ""),
    note: () => ($("ghost-note").hidden ? "" : $("ghost-text").textContent),
    // the commands sent since the mark, without the module's path
    mark: () => p.sent.length,
    since: (n) => p.sent.slice(n).map((s) => s.cmd.split("/data/adb/modules/play-detach/play-detach").join("play-detach")),
    // the answers of these commands come only after open()
    hold(what) {
      const h = { what, waiting: [], open() { p.holds = p.holds.filter((x) => x !== h); h.waiting.splice(0).forEach((f) => f()); } };
      p.holds.push(h);
      return h;
    },
    answer(what, give) { const a = { what, give }; p.answers.push(a); return () => (p.answers = p.answers.filter((x) => x !== a)); },
    show(on) { doc.hidden = !on; doc.dispatchEvent(new PageEvent("visibilitychange", { bubbles: true })); if (on) win.dispatchEvent(new PageEvent("focus")); },
    // the apps on the phone change; the background check sees it
    setApps(next) { apps = next; phone.setApps(next); phone.cli("scan"); },
    press: async (pkg) => {
      const r = p.row(pkg);
      r.dispatchEvent(new PageEvent("pointerdown", { bubbles: true }));
      await clock.move(700);
      r.dispatchEvent(new PageEvent("pointerup", { bubbles: true }));
      r.click();
    },
  });
  if (o.each) clock.after = () => o.each(p);
  const names = Object.keys(win).filter((k) => !/^(handlers|parentNode|ksu)$/.test(k));
  const load = (file) => new Function(...names, `"use strict";\n{\n${fs.readFileSync(path.join(root, "module/webroot", file), "utf8")}\n}`).apply(undefined, names.map((k) => win[k]));
  load("i18n.js");
  load("app.js");
  await clock.move(o.first || 1500);
  if (!o.late && !rows().length) throw new Error("the page shows no apps");
  return p;
}

// One row of the results: good when f gives true; what went wrong otherwise is
// said on a line of its own
async function pageRow(name, f) {
  let good = false;
  try {
    const r = await f();
    good = r === true;
    if (!good) console.log(`#   ${name}: ${r}`);
  } catch (e) {
    console.log(`#   ${name}: ${e.stack}`);
  }
  check(name, good);
}
// true, or what is not as wanted: [what, seen, wanted], ...
const alike = (...list) => {
  const bad = list.filter(([, seen, want]) => String(seen) !== String(want));
  return bad.length === 0 || bad.map(([what, seen, want]) => `${what}: ${seen}, wanted ${want}`).join("; ");
};

async function pageRows() {
  process.on("unhandledRejection", (e) => console.log(`# ${e && e.stack}`));
  const plus = (p) => ({ pkg: p, label: p.replace("com.example.", "New "), by: "com.google.android.packageinstaller" });
  const without = (...names) => PAGE_APPS.filter((a) => !names.includes(a.pkg));
  const listed = (...names) => names.sort().join(" ");
  const installed = new Set(PAGE_APPS.map((a) => a.pkg));
  const answerOf = (errno, stdout, stderr) => () => ({ errno, stdout, stderr });
  const reads = (sent) => sent.filter((c) => /play-detach list\b/.test(c)).length;
  // the same rows as before, not new ones that look like them
  const kept = (before, now) => before.length === now.length && before.every((r, i) => r === now[i]);

  // --- the manager's app list is empty ---------------------------------------
  // A manager that was started a moment ago answers with an empty list until it
  // has read the apps; some never fill it
  const nothing = (kinds, until) => (what, apps, sec) => (sec < until && kinds.includes(what) ? [] : undefined);
  for (const [who, kinds] of [["the manager names no apps", ["user", "system", "info"]], ["the manager names no system apps", ["system"]]]) {
    for (const [long, until] of [["for the first seconds", 3], ["all the time", Infinity]]) {
      const o = () => ({ list: [ALPHA, VIDEO, GONE], manager: nothing(kinds, until) });
      await pageRow(`page: ${who} ${long}: no installed app is shown as Not installed`, async () => {
        const wrong = new Set();
        const p = await openPage({ ...o(), late: true, each: (q) => {
          for (const n of installed) if (q.ghost(n)) wrong.add(n);
          if (q.note() && !/^1 app /.test(q.note())) wrong.add(q.note());
        } });
        p.tab("detached");
        await p.wait(30000);
        return alike(["shown as not installed", [...wrong].join(", ") || "none", "none"], ["Detached", p.names().split(" ").sort().join(" "), "alpha gone video"]);
      });
      await pageRow(`page: ${who} ${long}: a detached system app is among the system apps, switched on`, async () => {
        const p = await openPage({ ...o(), late: true });
        await p.wait(30000);
        const among = p.sw(VIDEO);
        p.tab("system");
        return alike(["in User apps", among, "no row"], ["in System apps", p.sw(VIDEO), "on"], ["Not installed", p.ghost(VIDEO), false]);
      });
      await pageRow(`page: ${who} ${long}: Remove takes only the app that is not installed off the list`, async () => {
        const p = await openPage({ ...o(), late: true });
        p.tab("detached");
        for (let i = 0; i < 120 && !p.note(); i++) await p.wait(250);
        if (!p.note()) return "Remove was never offered for the app that is not installed";
        p.tap("ghost-remove");
        p.tap("confirm-yes");
        await p.wait(7000);
        return alike(["on the list", phone.listed(), listed(ALPHA, VIDEO)], ["the note", p.note(), ""]);
      });
    }
  }
  await pageRow("page: the manager names no apps for the first seconds, an app is installed meanwhile: it and the system apps are shown as installed", async () => {
    const p = await openPage({ list: [VIDEO], manager: nothing(["user", "system", "info"], 6), late: true });
    p.setApps([...PAGE_APPS, plus("com.example.fresh")]);
    await p.wait(30000);
    const fresh = [p.sw("com.example.fresh"), p.ghost("com.example.fresh")].join();
    p.tab("system");
    return alike(["the new app", fresh, "off,false"], ["the system app", [p.sw(VIDEO), p.ghost(VIDEO)].join(), "on,false"]);
  });

  // --- what stays: the app list ----------------------------------------------
  await pageRow("page: the apps in their tabs: order, names, marks, switches and numbers", async () => {
    const p = await openPage({ list: [BETA, VIDEO, GONE] });
    const seen = () => p.rows().map((r) => `${r.querySelector(".name").textContent}${r.querySelector("input").checked ? "+" : ""}`).join("|");
    const user = seen();
    p.tab("system");
    const system = seen();
    p.tab("detached");
    return alike(["User apps", user, "com.example.goneNot installed+|Beta+|Alpha|Delta|GammaSideloaded"], ["System apps", system, "Video+|Settings"], ["Detached", p.names(), "gone beta video"],
      ["numbers", ["n-user", "n-system", "n-detached", "n-side"].map(p.count).join(), "4,2,3,1"], ["the note", p.note(), "1 app on the list is not installed."]);
  });
  await pageRow("page: a manager with a full list: one call of pm, no command more than needed before the first drawing", async () => {
    let first = 0;
    const p = await openPage({ list: [ALPHA, VIDEO], each: (q) => { if (!first && q.rows().length) first = q.sent.length; } });
    await p.wait(20000);
    const pm = p.sent.filter((s) => /\bpm (list|path)|package list/.test(s.cmd)).length;
    // echo, language, version, status, list and pm; a second echo when the first is slow; what follows the drawing at once
    return alike(["calls of pm", pm, 1], ["commands before the first drawing", first <= 8 || first, true]);
  });
  await pageRow("page: the manager's list is older than the last installs: no app is shown as Not installed for a moment", async () => {
    const wrong = new Set();
    const fresh = plus("com.example.fresh");
    const old = { user: [ALPHA, BETA, DELTA, GAMMA] };
    const p = await openPage({ apps: [...PAGE_APPS, fresh], list: [fresh.pkg, VIDEO], manager: (what) => old[what],
      each: (q) => [fresh.pkg, ...installed].forEach((n) => q.ghost(n) && wrong.add(n)) });
    await p.wait(7000);
    return alike(["shown as not installed", [...wrong].join() || "none", "none"], ["the new app", p.sw(fresh.pkg), "on"], ["its name", p.row(fresh.pkg).textContent.includes("New fresh"), true]);
  });
  await pageRow("page: removed apps, also a system app removed for the user: marked, taken off the list with Remove, installed ones stay", async () => {
    const p = await openPage({ apps: PAGE_APPS.map((a) => (a.pkg === VIDEO || a.pkg === DELTA ? { ...a, gone: true } : a)), list: [ALPHA, DELTA, VIDEO] });
    p.tab("detached");
    const marked = [ALPHA, DELTA, VIDEO].map(p.ghost).join();
    p.tap("ghost-remove");
    p.tap("confirm-yes");
    await p.wait(1000);
    return alike(["marked", marked, "false,true,true"], ["on the list", phone.listed(), ALPHA], ["Detached", p.names(), "alpha"], ["the message", p.toast(), "2 apps removed from the list"]);
  });
  await pageRow("page: the manager names no system apps, one is removed for the user: it is marked and taken off the list with Remove", async () => {
    const p = await openPage({ apps: PAGE_APPS.map((a) => (a.pkg === VIDEO ? { ...a, gone: true } : a)), list: [ALPHA, VIDEO], manager: nothing(["system"], Infinity), late: true });
    await p.wait(30000);
    p.tab("detached");
    const marked = [ALPHA, VIDEO].map(p.ghost).join();
    p.tap("ghost-remove");
    p.tap("confirm-yes");
    await p.wait(1000);
    return alike(["marked", marked, "false,true"], ["on the list", phone.listed(), ALPHA], ["Detached", p.names(), "alpha"]);
  });
  await pageRow("page: the manager names no user apps: they are taken from pm, none is shown as Not installed", async () => {
    const p = await openPage({ list: [ALPHA, VIDEO], manager: nothing(["user"], Infinity), late: true });
    await p.wait(30000);
    return alike(["User apps", p.names().split(" ").sort().join(" "), "alpha beta delta gamma"], ["marked", p.ghost(ALPHA), false], ["switch", p.sw(ALPHA), "on"]);
  });
  await pageRow("page: the manager gives no details of the apps: the package names are shown, none as Not installed", async () => {
    const p = await openPage({ list: [ALPHA, VIDEO], manager: nothing(["info"], Infinity) });
    const user = p.names();
    p.tab("system");
    return alike(["User apps", user, "alpha beta delta gamma"], ["System apps", p.names(), "video settings"], ["marked", [ALPHA, VIDEO].some(p.ghost), false]);
  });
  await pageRow("page: the manager names only a part of the apps: those and the user apps of pm are shown as installed", async () => {
    const some = { user: [ALPHA], system: ["com.android.settings"] };
    const p = await openPage({ list: [ALPHA, BETA], manager: (what) => some[what] });
    const user = p.names(), marked = [ALPHA, BETA, GAMMA, DELTA].some(p.ghost);
    p.tab("system");
    return alike(["User apps", user, "alpha beta delta gamma"], ["marked", marked, false], ["a system app it names", p.sw("com.android.settings"), "off"]);
  });
  await pageRow("page: the manager names no apps all the time: once the apps are shown each look reads only the status, no row is drawn again", async () => {
    const p = await openPage({ list: [ALPHA, VIDEO], manager: nothing(["user", "system", "info"], Infinity), late: true });
    await p.wait(30000);
    const m = p.mark(), before = p.rows();
    await p.wait(15000);
    return alike(["other than the status", p.since(m).filter((c) => !c.startsWith("play-detach status")).join() || "none", "none"], ["the rows stay", before.length > 0 && kept(before, p.rows()), true]);
  });
  await pageRow("page: names that are no package names are left out, an app named as user app and as system app is a user app", async () => {
    const own = { user: [ALPHA, BETA, GAMMA, DELTA, "not a name", "com.example.b;d", ""], system: [ALPHA, VIDEO, "com..example"], info: [] };
    const p = await openPage({ list: [ALPHA], manager: (what) => own[what] });
    const user = p.names();
    p.tab("system");
    return alike(["User apps", user, "alpha beta delta gamma"], ["System apps", p.names(), "video"]);
  });
  await pageRow("page: a manager without the package calls: both kinds of apps from pm, a removed app is marked", async () => {
    const p = await openPage({ api: false, list: [BETA, VIDEO, GONE] });
    const user = p.names(), marked = [GONE, BETA].map(p.ghost).join();
    p.tab("system");
    return alike(["User apps", user, "gone beta alpha delta gamma"], ["marked", marked, "true,false"], ["System apps", p.names(), "video settings"], ["switch", p.sw(VIDEO), "on"]);
  });
  for (const [how, file] of [["fails", "pm-fails"], ["answers nothing", "pm-empty"]]) {
    await pageRow(`page: pm ${how}: the manager's apps stay as they are, none is shown as Not installed`, async () => {
      const p = await openPage({ list: [ALPHA, VIDEO], files: { [file]: "" } });
      await p.wait(7000);
      const user = p.names(), marked = [ALPHA, VIDEO].some(p.ghost);
      p.tab("system");
      return alike(["User apps", user, "alpha beta delta gamma"], ["System apps", p.names(), "video settings"], ["marked", marked || p.ghost(VIDEO), false], ["the Sideloaded button", p.$("side").hidden, true]);
    });
    await pageRow(`page: a manager without the package calls and pm ${how}: the detached apps are shown switched on, the list stays`, async () => {
      const p = await openPage({ api: false, list: [ALPHA, VIDEO], files: { [file]: "" } });
      p.tab("detached");
      await p.wait(7000);
      return alike(["Detached", p.names(), "alpha video"], ["switches", [p.sw(ALPHA), p.sw(VIDEO)].join(), "on,on"], ["on the list", phone.listed(), listed(ALPHA, VIDEO)]);
    });
  }
  await pageRow("page: apps installed and removed while it is open: shown, marked or gone at the next look, the selection keeps the others", async () => {
    const p = await openPage({ list: [BETA] });
    p.tap("select");
    p.flip(ALPHA);
    p.flip(DELTA);
    p.setApps([...without(BETA, DELTA), plus("com.example.fresh")]);
    await p.wait(4000);
    return alike(["User apps", p.names(), "beta alpha gamma fresh"], ["the detached one", [p.ghost(BETA), p.sw(BETA)].join(), "true,on"],
      ["the new one", p.row("com.example.fresh").textContent.includes("New freshSideloaded"), true], ["selected", p.$("sel-count").textContent, "1 selected"]);
  });

  // --- the list is drawn again while a switch is saved -------------------------
  const redraws = [
    ["another tab and back", (p) => { p.tab("system"); p.tab("user"); }],
    ["the Sideloaded filter", (p) => p.tap("side")],
    ["a search", async (p) => { p.search("gam"); await p.wait(200); }],
    ["the X of the search", (p) => p.tap("clear"), async (p) => { p.search("gam"); await p.wait(200); }],
    ["another language", (p) => p.language("ru")],
    ["Select and its X", (p) => { p.tap("select"); p.tap("sel-close"); }],
  ];
  // the switch of Gamma, tapped; the answer of its command is held meanwhile
  const saving = async (p, pkg = GAMMA) => {
    const h = p.hold(/ (add|remove) /);
    p.flip(pkg);
    await p.wait(100);
    return h;
  };
  const during = (p, pkg, want) => (p.row(pkg) === null ? "no row" : p.sw(pkg) === want || p.locked(pkg) ? "good" : `shows ${p.sw(pkg)} and can be tapped`);
  for (const [what, draw, before] of redraws) {
    for (const on of [true, false]) {
      const want = on ? "on" : "off";
      await pageRow(`page: a switch turned ${want}, ${what} while it is saved: it shows what is on the list`, async () => {
        const p = await openPage({ list: on ? [BETA] : [BETA, GAMMA] });
        if (before) await before(p);
        const h = await saving(p);
        await draw(p);
        await p.wait(200);
        const meanwhile = during(p, GAMMA, want);
        h.open();
        await p.wait(1000);
        const after = p.sw(GAMMA);
        await p.wait(7000);
        return alike(["while it is saved", meanwhile, "good"], ["then", after, want], ["later", p.sw(GAMMA), want], ["locked", p.locked(GAMMA), false],
          ["on the list", phone.listed(), on ? listed(BETA, GAMMA) : BETA], ["Detached", p.count("n-detached"), on ? 2 : 1]);
      });
    }
  }
  for (const on of [true, false]) {
    const want = on ? "on" : "off", back = on ? "off" : "on";
    await pageRow(`page: a switch turned ${want}, another tab and back while it is saved, the change fails: it goes back`, async () => {
      const p = await openPage({ list: on ? [BETA] : [BETA, GAMMA], files: { "disk-full": "" } });
      const h = await saving(p);
      p.tab("system");
      p.tab("user");
      await p.wait(200);
      const meanwhile = during(p, GAMMA, want);
      h.open();
      await p.wait(1000);
      return alike(["while it is saved", meanwhile, "good"], ["then", p.sw(GAMMA), back], ["locked", p.locked(GAMMA), false],
        ["the message", p.toast().includes("Error: cannot update /data/adb/play-detach/detach.list"), true], ["Detached", p.count("n-detached"), on ? 1 : 2]);
    });
  }
  for (const [who, pkg] of [["an app", GAMMA], ["an app that is not installed", GONE]]) {
    await pageRow(`page: ${who} switched off in the Detached tab, another tab and back while it is saved, the change fails: it is there, switched on`, async () => {
      const p = await openPage({ list: [BETA, pkg], files: { "disk-full": "" } });
      p.tab("detached");
      const h = await saving(p, pkg);
      p.tab("user");
      p.tab("detached");
      await p.wait(200);
      h.open();
      await p.wait(1000);
      return alike(["its switch", p.sw(pkg), "on"], ["locked", p.row(pkg) !== null && p.locked(pkg), false], ["Detached", p.count("n-detached"), 2], ["on the list", phone.listed(), listed(BETA, pkg)]);
    });
  }
  await pageRow("page: a switch turned on, the Detached tab opened while it is saved: the app is there, switched on", async () => {
    const p = await openPage({ list: [BETA] });
    const h = await saving(p);
    p.tab("detached");
    await p.wait(200);
    h.open();
    await p.wait(1000);
    return alike(["Gamma", p.sw(GAMMA), "on"], ["locked", p.row(GAMMA) !== null && p.locked(GAMMA), false], ["Detached", p.count("n-detached"), 2]);
  });
  await pageRow("page: an app that is not installed switched off, another tab and back while it is saved: its row goes away", async () => {
    const p = await openPage({ list: [ALPHA, GONE] });
    p.tab("detached");
    const h = await saving(p, GONE);
    p.tab("user");
    p.tab("detached");
    await p.wait(200);
    h.open();
    await p.wait(1000);
    return alike(["its row", p.sw(GONE), "no row"], ["on the list", phone.listed(), ALPHA], ["the note", p.note(), ""], ["Detached", p.count("n-detached"), 1]);
  });
  await pageRow("page: two switches one after the other, another tab and back while they are saved: both show what is on the list", async () => {
    const p = await openPage({ list: [BETA] });
    const h = p.hold(/ (add|remove) /);
    p.flip(ALPHA);
    p.flip(BETA);
    await p.wait(100);
    p.tab("system");
    p.tab("user");
    await p.wait(200);
    const meanwhile = [during(p, ALPHA, "on"), during(p, BETA, "off")].join();
    h.open();
    await p.wait(1500);
    return alike(["while they are saved", meanwhile, "good,good"], ["then", [p.sw(ALPHA), p.sw(BETA)].join(), "on,off"], ["on the list", phone.listed(), ALPHA]);
  });
  await pageRow("page: a switch turned on, drawn again, tapped a second time while it is saved: no tap that can be made is lost", async () => {
    const p = await openPage({ list: [BETA] });
    const h = await saving(p);
    p.tab("system");
    p.tab("user");
    await p.wait(200);
    const meanwhile = during(p, GAMMA, "on"), can = !p.locked(GAMMA);
    p.flip(GAMMA);
    await p.wait(100);
    h.open();
    await p.wait(2000);
    const want = can ? "off" : "on";
    return alike(["while it is saved", meanwhile, "good"], ["then", p.sw(GAMMA), want], ["on the list", phone.listed(), can ? BETA : listed(BETA, GAMMA)]);
  });
  for (const on of [true, false]) {
    const want = on ? "on" : "off";
    await pageRow(`page: a switch turned ${want} while the list is read again after a change from outside: it shows what is on the list`, async () => {
      const p = await openPage({ list: on ? [BETA] : [BETA, GAMMA] });
      const list = p.hold(/play-detach list/);
      phone.cli(`add ${ALPHA}`);
      await p.wait(4000);
      if (!list.waiting.length) return "the list was not read again";
      const h = await saving(p);
      list.open();
      await p.wait(200);
      const meanwhile = during(p, GAMMA, want);
      h.open();
      await p.wait(1000);
      const after = p.sw(GAMMA);
      await p.wait(7000);
      return alike(["while it is saved", meanwhile, "good"], ["then", after, want], ["later", p.sw(GAMMA), want], ["the change from outside", p.sw(ALPHA), "on"],
        ["on the list", phone.listed(), on ? listed(ALPHA, BETA, GAMMA) : listed(ALPHA, BETA)]);
    });
  }
  await pageRow("page: a switch turned on while a new app is looked up: it shows what is on the list, the new app is there", async () => {
    const p = await openPage({ list: [BETA] });
    const list = p.hold(/play-detach list/);
    p.setApps([...PAGE_APPS, plus("com.example.fresh")]);
    await p.wait(4000);
    if (!list.waiting.length) return "the list was not read again";
    const h = await saving(p);
    list.open();
    await p.wait(200);
    const meanwhile = during(p, GAMMA, "on");
    h.open();
    await p.wait(1000);
    return alike(["while it is saved", meanwhile, "good"], ["then", p.sw(GAMMA), "on"], ["the new app", p.sw("com.example.fresh"), "off"], ["on the list", phone.listed(), listed(BETA, GAMMA)]);
  });

  // --- what stays: the switches ------------------------------------------------
  for (const on of [true, false]) {
    const want = on ? "on" : "off";
    await pageRow(`page: a switch turned ${want}: the new state at once, the message, the numbers, no row drawn again`, async () => {
      const p = await openPage({ list: on ? [BETA] : [BETA, GAMMA] });
      const before = p.rows();
      p.$("search").focus();
      const h = await saving(p);
      const meanwhile = p.sw(GAMMA);
      h.open();
      await p.wait(500);
      const said = p.toast(), n = on ? 2 : 1;
      const line = p.$("status-text").textContent;
      await p.wait(10000);
      return alike(["while it is saved", meanwhile, want], ["then", p.sw(GAMMA), want], ["the message", said, on ? "Gamma detached" : "Gamma re-attached"], ["Detached", p.count("n-detached"), n],
        ["the status line", line, `${n} ${n === 1 ? "app" : "apps"} detached - applies when the Play Store opens`],
        ["the rows stay", kept(before, p.rows()), true], ["the place in the page stays", p.scrolled, 0], ["the search keeps the focus", p.doc.activeElement === p.$("search"), true]);
    });
    await pageRow(`page: a switch turned ${want}, the change fails: the new state first, then back with the error, no row drawn again`, async () => {
      const p = await openPage({ list: on ? [BETA] : [BETA, GAMMA], files: { "disk-full": "" } });
      const before = p.rows();
      const h = await saving(p);
      const meanwhile = p.sw(GAMMA);
      h.open();
      await p.wait(500);
      return alike(["while it is saved", meanwhile, want], ["then", p.sw(GAMMA), on ? "off" : "on"], ["locked", p.locked(GAMMA), false],
        ["the message", p.toast().includes("Error: cannot update /data/adb/play-detach/detach.list"), true], ["Detached", p.count("n-detached"), on ? 1 : 2], ["the rows stay", kept(before, p.rows()), true]);
    });
  }
  await pageRow("page: an app that is not installed switched off: its row goes away, the others stay", async () => {
    const p = await openPage({ list: [ALPHA, GONE] });
    p.tab("detached");
    const other = p.row(ALPHA);
    p.flip(GONE);
    await p.wait(500);
    return alike(["Detached", p.names(), "alpha"], ["the other row stays", p.row(ALPHA) === other, true], ["the note", p.note(), ""], ["on the list", phone.listed(), ALPHA]);
  });
  await pageRow("page: an app switched off in the Detached tab stays visible until the next drawing", async () => {
    const p = await openPage({ list: [ALPHA, BETA] });
    p.tab("detached");
    p.flip(ALPHA);
    await p.wait(10000);
    const still = p.names();
    p.tab("user");
    p.tab("detached");
    return alike(["after it", still, "alpha beta"], ["drawn again", p.names(), "beta"]);
  });
  await pageRow("page: two switches quickly one after the other, then the first one again: all taps count, in their order", async () => {
    const p = await openPage({ list: [BETA] });
    p.flip(ALPHA);
    p.flip(BETA);
    await p.wait(1000);
    const first = [p.sw(ALPHA), p.sw(BETA), phone.listed()].join();
    p.flip(ALPHA);
    await p.wait(1000);
    const again = p.since(0).filter((c) => / (add|remove) /.test(c)).map((c) => c.match(/ (add|remove) com\.example\.\w+/)[0]).join();
    return alike(["both", first, `on,off,${ALPHA}`], ["the first one again", [p.sw(ALPHA), phone.listed()].join(), "off,"], ["the commands", again, ` add ${ALPHA}, remove ${BETA}, remove ${ALPHA}`]);
  });
  await pageRow("page: no look at the status while a switch is saved, the next one after it", async () => {
    const p = await openPage({ list: [BETA] });
    const h = await saving(p);
    const m = p.mark();
    await p.wait(10000);
    const meanwhile = p.since(m).length;
    h.open();
    await p.wait(4000);
    return alike(["commands while it is saved", meanwhile, 0], ["after it", p.since(m).some((c) => c.includes("play-detach status")), true], ["the switch", p.sw(GAMMA), "on"]);
  });
  await pageRow("page: a switch turned on while the status is read: it stays on, no row is drawn again", async () => {
    const p = await openPage({ list: [BETA] });
    const st = p.hold(/play-detach status/);
    await p.wait(3000);
    if (!st.waiting.length) return "the status was not read";
    const before = p.rows();
    const h = await saving(p);
    st.open();
    await p.wait(200);
    const meanwhile = p.sw(GAMMA);
    h.open();
    await p.wait(7000);
    return alike(["while it is saved", meanwhile, "on"], ["then", p.sw(GAMMA), "on"], ["the rows stay", kept(before, p.rows()), true]);
  });
  await pageRow("page: selecting several apps and the long press: a tap selects, no switch changes, one command for all", async () => {
    const p = await openPage({ list: [BETA] });
    await p.press(ALPHA);
    const menu = [p.$("appsheet").hidden, p.$("app-title").textContent, p.sw(ALPHA)].join();
    p.tap("app-select");
    p.flip(DELTA);
    const chosen = [p.$("sel-count").textContent, p.sw(ALPHA), p.sw(DELTA)].join();
    const m = p.mark();
    p.tap("sel-detach");
    await p.wait(1000);
    return alike(["the menu", menu, "false,Alpha,off"], ["selected", chosen, "2 selected,off,off"], ["commands", p.since(m).filter((c) => c.includes(" add ")).join(), `play-detach add ${ALPHA} ${DELTA}`],
      ["switches", [ALPHA, BETA, GAMMA, DELTA].map(p.sw).join(), "on,on,off,on"], ["selecting", p.$("selbar").hidden, true]);
  });

  // --- the list is changed outside the page, the number stays the same -----------
  const swap = (off, on) => {
    phone.cli(`remove ${off}`);
    phone.cli(`add ${on}`);
  };
  const states = (p) => [ALPHA, BETA, GAMMA].map(p.sw).join();
  await pageRow("page: one app re-attached and another one detached from the command line: both switches are right", async () => {
    const p = await openPage({ list: [ALPHA] });
    swap(ALPHA, BETA);
    await p.wait(7000);
    return alike(["switches", states(p), "off,on,off"], ["Detached", p.count("n-detached"), 1]);
  });
  await pageRow("page: one app re-attached and another one detached from the command line: Detach all leaves none out", async () => {
    const p = await openPage({ list: [ALPHA] });
    swap(ALPHA, BETA);
    await p.wait(7000);
    p.tap("detach-shown");
    p.tap("confirm-yes");
    await p.wait(1000);
    return alike(["on the list", phone.listed(), listed(ALPHA, BETA, DELTA, GAMMA)], ["switches", states(p), "on,on,on"]);
  });
  await pageRow("page: one app re-attached and another one detached from the command line: the Detached tab shows the new one", async () => {
    const p = await openPage({ list: [ALPHA, VIDEO] });
    p.tab("detached");
    swap(ALPHA, BETA);
    await p.wait(7000);
    return alike(["Detached", p.names(), "beta video"]);
  });
  await pageRow("page: an app that is not installed taken off the list and another one detached from the command line: its row and the note go away", async () => {
    const p = await openPage({ list: [GONE] });
    swap(GONE, BETA);
    await p.wait(7000);
    p.tab("detached");
    return alike(["Detached", p.names(), "beta"], ["the note", p.note(), ""]);
  });
  await pageRow("page: two such changes one after the other from the command line: the switches are right after each", async () => {
    const p = await openPage({ list: [ALPHA] });
    swap(ALPHA, BETA);
    await p.wait(7000);
    const first = states(p);
    swap(BETA, GAMMA);
    await p.wait(7000);
    return alike(["after the first", first, "off,on,off"], ["after the second", states(p), "off,off,on"]);
  });
  await pageRow("page: such a change while it is hidden: the switches are right at once when it is shown again", async () => {
    const p = await openPage({ list: [ALPHA] });
    p.show(false);
    await p.wait(5000);
    swap(ALPHA, BETA);
    await p.wait(20000);
    p.show(true);
    await p.wait(1000);
    return alike(["switches", states(p), "off,on,off"]);
  });
  for (const [what, act] of [["Status and settings opened", (p) => p.tap("status")], ["another language chosen", (p) => p.language("ru")]]) {
    await pageRow(`page: such a change, ${what} before the next look: the switches are right`, async () => {
      const p = await openPage({ list: [ALPHA] });
      await p.wait(4000);
      // right after a look, so that the next one comes seconds after the change
      const m = p.mark();
      for (let i = 0; i < 100 && p.mark() === m; i++) await p.wait(50);
      await p.wait(100);
      swap(ALPHA, BETA);
      await p.wait(300);
      act(p);
      await p.wait(10000);
      return alike(["switches", states(p), "off,on,off"], ["Detached", p.count("n-detached"), 1]);
    });
  }
  await pageRow("page: such a change by a list file with an older time (the clock was corrected): the switches are right", async () => {
    const p = await openPage({ list: [ALPHA] });
    const time = phone.files["data/detach.list"].time - 500;
    phone.files = { ...phone.files, "data/detach.list": { text: `${BETA}\n`, time } };
    await p.wait(7000);
    return alike(["switches", states(p), "off,on,off"]);
  });
  await pageRow("page: such a change some seconds after a switch of the page: all switches are right", async () => {
    const p = await openPage({ list: [ALPHA] });
    p.flip(GAMMA);
    await p.wait(5000);
    swap(ALPHA, BETA);
    await p.wait(7000);
    return alike(["switches", states(p), "off,on,on"]);
  });
  await pageRow("page: such a change, then a switch of the page before it looked again: all switches are right", async () => {
    const p = await openPage({ list: [ALPHA] });
    swap(ALPHA, BETA);
    await p.wait(1100);
    p.flip(GAMMA);
    await p.wait(7000);
    return alike(["switches", states(p), "off,on,on"], ["on the list", phone.listed(), listed(BETA, GAMMA)]);
  });
  await pageRow("page: opened in the second the list was changed, such a change still in that second: the switches are right", async () => {
    const p = await openPage({ list: [ALPHA], fresh: true, first: 700 });
    swap(ALPHA, BETA);
    await p.wait(7000);
    return alike(["switches", states(p), "off,on,off"], ["Detached", p.count("n-detached"), 1]);
  });
  await pageRow("page: a switch of the page and such a change in the same second: all switches are right", async () => {
    const p = await openPage({ list: [ALPHA] });
    p.flip(GAMMA);
    await p.wait(300);
    swap(ALPHA, BETA);
    await p.wait(7000);
    return alike(["switches", states(p), "off,on,on"], ["on the list", phone.listed(), listed(BETA, GAMMA)]);
  });
  await pageRow("page: such a change, the list cannot be read at first: the switches are right once it can", async () => {
    const p = await openPage({ list: [ALPHA] });
    const works = p.answer(/play-detach list/, answerOf(1, "", "Error: cannot read /data/adb/play-detach/detach.list\n"));
    swap(ALPHA, BETA);
    await p.wait(4000);
    works();
    await p.wait(7000);
    return alike(["switches", states(p), "off,on,off"]);
  });

  await pageRow("page: restore of a backup with the apps of the list, the list cannot be read right after it: the switches are right once it can", async () => {
    const p = await openPage({ list: [ALPHA] });
    phone.cli("backup");
    await p.wait(7000);
    p.tap("restore");
    await p.wait(1000);
    p.$("picker-list").children.find((b) => b.textContent.includes("play-detach-backup.txt")).click();
    const works = p.answer(/play-detach list/, answerOf(1, "", "Error: cannot read /data/adb/play-detach/detach.list\n"));
    const m = p.mark();
    p.tap("confirm-yes");
    await p.wait(1000);
    works();
    await p.wait(7000);
    return alike(["restored", p.since(m).filter((c) => c.startsWith("play-detach restore ")).length, 1], ["switches", states(p), "on,off,off"], ["Detached", p.count("n-detached"), 1], ["on the list", phone.listed(), ALPHA]);
  });

  // --- what stays: the look at the status every few seconds -----------------------
  await pageRow("page: nothing changes: each look reads only the status, no row is drawn again", async () => {
    const p = await openPage({ list: [ALPHA, GONE] });
    await p.wait(4000);
    const m = p.mark(), before = p.rows();
    await p.wait(30000);
    const sent = p.since(m);
    return alike(["commands", sent.length, 10], ["other than the status", sent.filter((c) => !c.startsWith("play-detach status")).join() || "none", "none"],
      ["the rows stay", kept(before, p.rows()), true], ["the place in the page stays", p.scrolled, 0]);
  });
  await pageRow("page: a list edited by hand (comments, empty lines, spaces, no line end): nothing is read or drawn again and again", async () => {
    const p = await openPage({ files: { "detach.list": `# my apps\r\n\r\n  ${GAMMA}  \n\n${ALPHA}` } });
    await p.wait(4000);
    const m = p.mark(), before = p.rows();
    await p.wait(15000);
    return alike(["switches", states(p), "on,off,on"], ["readings of the list", reads(p.since(m)), 0], ["the rows stay", kept(before, p.rows()), true]);
  });
  await pageRow("page: after a switch of the page the list is not read again and again, no row is drawn again", async () => {
    const p = await openPage({ list: [ALPHA] });
    const m = p.mark(), before = p.rows();
    p.flip(BETA);
    await p.wait(20000);
    const all = reads(p.since(m)), later = p.mark();
    p.flip(BETA);
    await p.wait(20000);
    return alike(["readings of the list", all <= 2 || all, true], ["after the next one", reads(p.since(later)) <= 2 || reads(p.since(later)), true],
      ["calls of pm", p.since(m).filter((c) => c.startsWith("pm ")).length, 0], ["the rows stay", kept(before, p.rows()), true]);
  });
  for (const [what, ahead] of [["", 0], [" and lies ahead (the clock was corrected)", 3600]]) {
    await pageRow(`page: only the time of the list file changes${what}: it is not read again and again, the switches stay`, async () => {
      const p = await openPage({ list: [ALPHA] });
      await p.wait(1000);
      const m = p.mark(), time = Math.floor(p.clock.now / 1000) + ahead;
      phone.files = { ...phone.files, "data/detach.list": { text: `${ALPHA}\n`, time } };
      await p.wait(30000);
      return alike(["readings of the list", reads(p.since(m)) <= 3 || reads(p.since(m)), true], ["switches", states(p), "on,off,off"]);
    });
  }
  await pageRow("page: an app that is on the list detached again from the command line: nothing is read or drawn again", async () => {
    const p = await openPage({ list: [ALPHA] });
    await p.wait(4000);
    const m = p.mark(), before = p.rows();
    phone.cli(`add ${ALPHA}`);
    await p.wait(10000);
    return alike(["readings of the list", reads(p.since(m)), 0], ["the rows stay", kept(before, p.rows()), true]);
  });
  await pageRow("page: an app detached from the command line, and one re-attached: shown at the next look", async () => {
    const p = await openPage({ list: [ALPHA] });
    phone.cli(`add ${BETA}`);
    await p.wait(4000);
    const more = states(p);
    phone.cli(`remove ${ALPHA}`);
    await p.wait(4000);
    return alike(["one more", more, "on,on,off"], ["one less", states(p), "off,on,off"], ["Detached", p.count("n-detached"), 1]);
  });
  await pageRow("page: a switch of the page and an app detached from the command line in the same second: all are right", async () => {
    const p = await openPage({ list: [ALPHA] });
    p.flip(GAMMA);
    phone.cli(`add ${BETA}`);
    await p.wait(7000);
    return alike(["switches", states(p), "on,on,on"], ["on the list", phone.listed(), listed(ALPHA, BETA, GAMMA)]);
  });
  await pageRow("page: the first list file made from the command line, then the file is lost: the switches follow", async () => {
    const p = await openPage({ list: null });
    const none = states(p);
    phone.cli(`add ${BETA}`);
    await p.wait(4000);
    const one = states(p);
    phone.drop("detach.list");
    await p.wait(4000);
    return alike(["no file", none, "off,off,off"], ["the first app", one, "off,on,off"], ["the file is lost", states(p), "off,off,off"]);
  });
  await pageRow("page: a new app detached automatically and another one re-attached: both are right", async () => {
    const p = await openPage({ list: [ALPHA], files: { "auto-detach": "" } });
    phone.cli(`remove ${ALPHA}`);
    p.setApps([...PAGE_APPS, plus("com.example.fresh")]);
    await p.wait(7000);
    return alike(["switches", states(p), "off,off,off"], ["the new app", [p.sw("com.example.fresh"), p.ghost("com.example.fresh")].join(), "on,false"]);
  });
  await pageRow("page: the status cannot be read for a while: the list is not read again, the switches stay", async () => {
    const p = await openPage({ list: [ALPHA, VIDEO] });
    await p.wait(4000);
    const m = p.mark(), before = p.rows();
    let works = p.answer(/play-detach status/, answerOf(1, "", ""));
    await p.wait(7000);
    works();
    works = p.answer(/play-detach status/, answerOf(1, "loaded=0\nloaded_packages=0\nlist_changed=0\ndetached=0\nhook=unknown\nnot_loaded=0\nlist_loaded=0\n", "Error: cannot read /data/adb/play-detach/detach.list\n"));
    await p.wait(7000);
    const line = p.$("status").dataset.state;
    works();
    await p.wait(4000);
    return alike(["the status line", line, "error"], ["readings of the list", reads(p.since(m)), 0], ["the rows stay", kept(before, p.rows()), true], ["switches", states(p), "on,off,off"], ["later", p.$("status").dataset.state, "ok"]);
  });
  await pageRow("page: one more app from outside, the list cannot be read at first: the switches stay, then they are right", async () => {
    const p = await openPage({ list: [ALPHA] });
    const works = p.answer(/play-detach list/, answerOf(1, "", "Error: cannot read /data/adb/play-detach/detach.list\n"));
    phone.cli(`add ${BETA}`);
    await p.wait(4000);
    const meanwhile = states(p);
    works();
    await p.wait(4000);
    return alike(["meanwhile", meanwhile, "on,off,off"], ["then", states(p), "on,on,off"]);
  });
  await pageRow("page: hidden it sends nothing, shown again it looks at once", async () => {
    const p = await openPage({ list: [ALPHA] });
    p.show(false);
    await p.wait(1000);
    const m = p.mark();
    phone.cli(`add ${BETA}`);
    await p.wait(20000);
    const hidden = p.since(m).length;
    p.show(true);
    await p.wait(1000);
    return alike(["commands while hidden", hidden, 0], ["switches", states(p), "on,on,off"]);
  });
  await pageRow("page: a change from outside while apps are selected and searched: the selection, the search and the place in the page stay", async () => {
    const p = await openPage({ list: [] });
    p.search("example");
    await p.wait(200);
    p.tap("select");
    p.flip(ALPHA);
    p.flip(BETA);
    phone.cli(`add ${GAMMA}`);
    await p.wait(4000);
    const seen = [states(p), p.$("sel-count").textContent, p.$("search").value, p.names(), p.scrolled].join("; ");
    p.tap("sel-detach");
    await p.wait(1000);
    return alike(["seen", seen, "off,off,on; 2 selected; example; gamma alpha beta delta; 0"], ["on the list", phone.listed(), listed(ALPHA, BETA, GAMMA)]);
  });

  // --- names on the list that the page does not show, and a list saved on a PC -----
  for (const [what, name] of [["with a dot at its end", `${ALPHA}.`], ["with two dots", "com..example"], ["with a space", "com example"]]) {
    await pageRow(`page: a name ${what} is on the list: the list is not read again and again, no row is drawn again`, async () => {
      const p = await openPage({ list: [name, BETA] });
      await p.wait(4000);
      const m = p.mark(), before = p.rows();
      await p.wait(30000);
      return alike(["switches", states(p), "off,on,off"], ["readings of the list", reads(p.since(m)), 0], ["the rows stay", kept(before, p.rows()), true]);
    });
  }
  await pageRow("page: a name with a dot at its end comes onto the list while it is open: the list is not read again and again", async () => {
    const p = await openPage({ list: [BETA] });
    await p.wait(1000);
    const m = p.mark();
    phone.files = { ...phone.files, "data/detach.list": { text: `${ALPHA}.\n${BETA}\n`, time: Math.floor(p.clock.now / 1000) } };
    await p.wait(30000);
    return alike(["readings of the list", reads(p.since(m)) <= 3 || reads(p.since(m)), true], ["switches", states(p), "off,on,off"]);
  });
  await pageRow("page: a name with a dot at its end is on the list, a switch turned on: it stays on, the list is not read again and again", async () => {
    const p = await openPage({ list: [`${ALPHA}.`, BETA] });
    const m = p.mark();
    p.flip(GAMMA);
    await p.wait(30000);
    return alike(["readings of the list", reads(p.since(m)) <= 2 || reads(p.since(m)), true], ["switches", states(p), "off,on,on"]);
  });
  await pageRow("page: every kind of name the command line takes is shown when it is on the list", async () => {
    const names = ["android", "a", "A", "1", "_", "com.Example_1.App2", "com.example.1", `com.example.${"0".repeat(243)}`];
    const p = await openPage({ list: [] });
    phone.cli(`set ${names.join(" ")}`);
    await p.wait(7000);
    return alike(["not shown", names.filter((n) => p.sw(n) !== "on").join() || "none", "none"], ["Detached", p.count("n-detached"), names.length]);
  });
  await pageRow("page: a list saved on a PC with a byte order mark: its first app switched off is off the list", async () => {
    const p = await openPage({ files: { "detach.list": `\uFEFF${ALPHA}\n${BETA}\n` } });
    const before = states(p);
    p.flip(ALPHA);
    await p.wait(7000);
    return alike(["before", before, "on,on,off"], ["then", states(p), "off,on,off"], ["on the list", phone.listed(), BETA]);
  });

  // --- the save window warns before a file is replaced -----------------------------
  // Shared storage ignores upper and lower case: phone.txt is written over
  // Phone.txt. The files are real ones in the storage folder of the phone; the
  // commands the page sends read the folder and write the backup.
  const stored = (name) => path.join(phone.dir, "storage", name.includes("/") ? name : `Play-Detach/${name}`);
  const putFile = (name) => fs.writeFileSync(stored(name), `${GAMMA}\n`);
  const inFile = (name) => fs.readFileSync(stored(name), "utf8").split("\n").filter((l) => /^com\./.test(l)).join(" ");
  // the page with Alpha and Beta detached and these files in Play-Detach
  const withFiles = async (files, o = {}) => {
    const p = await openPage({ list: [ALPHA, BETA], ...o });
    fs.rmSync(path.join(phone.dir, "storage"), { recursive: true, force: true });
    for (const d of ["Play-Detach/Old", "Download"]) fs.mkdirSync(path.join(phone.dir, "storage", d), { recursive: true });
    files.forEach(putFile);
    // a known answer does not know these files: every command is run
    p.answer(/^/, (cmd) => {
      const known = phone.known;
      phone.known = new Map();
      try { return phone.run(cmd); } finally { phone.known = known; }
    });
    Object.assign(p, {
      type: async (name) => {
        p.$("picker-name").value = name;
        p.$("picker-name").dispatchEvent(new PageEvent("input", { bubbles: true }));
        await p.wait(300);
      },
      // what the open save window says about the name in its field
      warning: () => (p.$("picker").hidden || p.$("picker-save").hidden ? "no save window" : p.$("picker-warn").hidden ? "none" : "replaced"),
      entries: () => p.$("picker-list").querySelectorAll("button"),
      go: async (label) => { p.entries().find((b) => b.textContent === label).click(); await p.wait(1000); },
    });
    p.tab("detached");
    return p;
  };
  const saveWindow = async (files, o) => {
    const p = await withFiles(files, o);
    p.tap("backup");
    await p.wait(1000);
    return p;
  };
  // [the typed name, the wanted warning], ... in one window
  const typedNames = async (files, names, o) => {
    const p = await saveWindow(files, o);
    const seen = [];
    for (const [name, want] of names) {
      await p.type(name);
      seen.push([`"${name}"`, p.warning(), want]);
    }
    return alike(...seen);
  };
  const warnAll = (...names) => names.map((n) => [n, "replaced"]);
  const warnNone = (...names) => names.map((n) => [n, "none"]);

  await pageRow("page: Save backup, a name that differs from a file there in upper and lower case only: the warning is shown", () =>
    typedNames(["Phone.txt", "my list.txt", "play-detach-auto.txt"], warnAll("phone.txt", "PHONE.txt", "pHoNe.txt", "My List.txt", "Play-Detach-Auto.txt")));
  await pageRow("page: Save backup, the ending typed as .TXT over a file that ends in .txt, and the other way round: the warning is shown", () =>
    typedNames(["Phone.txt", "Work.TXT"], warnAll("Phone.TXT", "phone.Txt", "Work.txt", "work.txt")));
  await pageRow("page: Save backup, a name in another case typed without its ending or with spaces around it: the warning is shown", () =>
    typedNames(["Phone.txt"], warnAll("phone", "PHONE", "  phone.txt ")));
  await pageRow("page: Save backup, Russian and accented names that differ in upper and lower case only: the warning is shown", () =>
    typedNames(["Телефон.txt", "Café.txt", "手机 Backup.txt"], warnAll("телефон.txt", "ТЕЛЕФОН.txt", "café.txt", "CAFÉ.txt", "手机 backup.txt")));
  await pageRow("page: Save backup, the name offered at first is there in another case: the warning is shown without typing", async () => {
    const p = await saveWindow([]);
    const offered = p.$("picker-name").value;
    p.tap("picker-cancel");
    putFile(offered.toUpperCase());
    p.tap("backup");
    await p.wait(1000);
    return alike(["a name is offered", /^play-detach-.+\.txt$/.test(offered), true], ["the warning", p.warning(), "replaced"]);
  });
  await pageRow("page: Save backup, a name in another case and a change of the folder: the warning is about the folder that is shown", async () => {
    const p = await saveWindow(["Phone.txt"]);
    await p.type("phone.txt");
    const seen = [p.warning()];
    await p.go("Old");
    seen.push(p.warning());
    await p.go("Up one folder");
    seen.push(p.warning());
    return alike(["Play-Detach, Old, Play-Detach", seen.join(), "replaced,none,replaced"]);
  });
  await pageRow("page: Save backup, a name in another case typed before the folder is read: the warning comes with the folder", async () => {
    const p = await withFiles(["Phone.txt"]);
    const h = p.hold(/\/data\/media\/0/);
    p.tap("backup");
    await p.wait(200);
    await p.type("phone.txt");
    h.open();
    await p.wait(1000);
    return alike(["the warning", p.warning(), "replaced"]);
  });

  // --- what stays: the save window and the restore window --------------------------
  for (const [who, api] of [["", true], [", a manager without the package calls", false]]) {
    await pageRow(`page: Save backup, the name of a file that is there${who}: the warning is shown, for another name it is not`, () =>
      typedNames(["Phone.txt", "Work.TXT", "play-detach-backup.txt"],
        [...warnAll("Phone.txt", "Phone", " Phone.txt ", "Work.TXT", "play-detach-backup.txt"), ...warnNone("Tablet.txt", "Tablet"), ...warnAll("Phone.txt")], { api }));
  }
  await pageRow("page: Save backup, a name one character shorter, longer or other than a file there: no warning", () =>
    typedNames(["Phone.txt", "My-List.txt"], warnNone("Phon", "hone", "Phones", "Phone1", "Phone.txt.txt", "Phome", "My List", "My_List", "MyList", "")));
  await pageRow("page: Save backup, a name that differs from a file there in an accent or a letter: no warning", () =>
    typedNames(["Résumé.txt", "Pina.txt", "мой.txt", "все.txt", "手机.txt"], warnNone("Resume", "Résume", "Piña", "мои", "всё", "手表", "手机1")));
  await pageRow("page: Save backup, Russian, Chinese and accented names as they are there, with spaces, quotes and signs: the warning is shown", () =>
    typedNames(["Телефон.txt", "手机.txt", "Café.txt", "My list, it's $HOME.txt", "a+b (1) [x].txt"],
      warnAll("Телефон", "手机", "Café", "My list, it's $HOME", "a+b (1) [x].txt")));
  await pageRow("page: Save backup, two files whose names differ in upper and lower case only: the warning is shown for each", () =>
    typedNames(["Phone.txt", "phone.txt"], [...warnAll("Phone.txt", "phone.txt"), ...warnNone("phone2.txt")]));
  await pageRow("page: Save backup, a folder has the name or a file with it lies in another folder: no warning", async () => {
    const p = await withFiles(["Download/Phone.txt", "Play-Detach/Old/Phone.txt"]);
    fs.mkdirSync(stored("Folder.txt"));
    p.tap("backup");
    await p.wait(1000);
    await p.type("Phone.txt");
    const other = p.warning();
    await p.type("Folder.txt");
    return alike(["in another folder", other, "none"], ["the name of a folder", p.warning(), "none"]);
  });
  await pageRow("page: Save backup, the name offered at first: no warning while it is free, a warning once a backup was saved under it", async () => {
    const p = await saveWindow([]);
    const free = p.warning();
    p.tap("picker-ok");
    await p.wait(1000);
    p.tap("backup");
    await p.wait(1000);
    return alike(["free", free, "none"], ["saved before", p.warning(), "replaced"]);
  });
  await pageRow("page: Save backup, the name of a file there and a change of the folder: the warning is about the folder that is shown", async () => {
    const p = await saveWindow(["Phone.txt"]);
    await p.type("Phone.txt");
    const seen = [p.warning()];
    await p.go("Old");
    seen.push(p.warning());
    await p.go("Up one folder");
    seen.push(p.warning());
    return alike(["Play-Detach, Old, Play-Detach", seen.join(), "replaced,none,replaced"]);
  });
  await pageRow("page: Save backup, a folder that is gone when it is opened: the error is shown, the folder and its warning stay", async () => {
    const p = await saveWindow(["Phone.txt"]);
    await p.type("Phone.txt");
    fs.rmdirSync(stored("Old"));
    await p.go("Old");
    const told = [p.toast(), p.warning()].join();
    await p.type("Tablet.txt");
    return alike(["the message and the warning", told, "Could not open this folder,replaced"], ["another name", p.warning(), "none"]);
  });
  await pageRow("page: Save backup, the name of a file there typed before the folder is read: the warning comes with the folder", async () => {
    const p = await withFiles(["Phone.txt"]);
    const h = p.hold(/\/data\/media\/0/);
    p.tap("backup");
    await p.wait(200);
    await p.type("Phone.txt");
    h.open();
    await p.wait(1000);
    return alike(["the warning", p.warning(), "replaced"]);
  });
  await pageRow("page: Save backup, names are typed: no command reads the storage again, the folder is not drawn again", async () => {
    const p = await saveWindow(["Phone.txt"]);
    const before = p.entries();
    const m = p.mark();
    for (const name of ["P", "Ph", "Phone", "phone", "Phone.txt", "", "Tablet"]) await p.type(name);
    return alike(["commands", p.sent.slice(m).filter((s) => s.cmd.includes("/data/media/0")).length, 0],
      ["entries", before.length > 0 && kept(before, p.entries()), true]);
  });
  await pageRow("page: Save backup, no name or only slashes: Save here is off, with a name it is on, also when a file is replaced", async () => {
    const p = await saveWindow(["Phone.txt"]);
    const seen = [];
    for (const name of ["", "  ", "/", "Phone.txt", "phone.txt", "Tablet"]) {
      await p.type(name);
      seen.push(p.$("picker-ok").disabled ? "off" : "on");
    }
    return alike(["Save here", seen.join(), "off,off,off,on,on,on"]);
  });
  await pageRow("page: Save backup, Save here tapped right after the name of a file there is typed: the file holds the list of now, no other file is made", async () => {
    const p = await saveWindow(["Phone.txt"]);
    p.type("Phone.txt");
    p.tap("picker-ok");
    await p.wait(1000);
    return alike(["the message", p.toast(), "Saved 2 apps to Internal storage/Play-Detach/Phone.txt"], ["in the file", inFile("Phone.txt"), listed(ALPHA, BETA)],
      ["files", fs.readdirSync(stored("")).sort().join(), "Old,Phone.txt"]);
  });
  await pageRow("page: Save backup, a name in another case than a file there can be saved: a file with that name holds the list of now", async () => {
    const p = await saveWindow(["Phone.txt"]);
    await p.type("phone.txt");
    p.tap("picker-ok");
    await p.wait(1000);
    const files = fs.readdirSync(stored("")).filter((f) => f.toLowerCase() === "phone.txt");
    return alike(["the window is closed", p.$("picker").hidden, true], ["the message", /^Saved 2 apps/.test(p.toast()), true],
      ["a file holds the list", files.some((f) => inFile(f) === listed(ALPHA, BETA)), true]);
  });
  await pageRow("page: Save backup, a free name is saved as it was typed, also with .TXT, Russian and Chinese letters and accents", async () => {
    const p = await withFiles([]);
    for (const name of ["List.TXT", "Мой Телефон", "手机 A", "CAFÉ"]) {
      p.tap("backup");
      await p.wait(1000);
      await p.type(name);
      p.tap("picker-ok");
      await p.wait(1000);
    }
    return alike(["files", fs.readdirSync(stored("")).sort().join(), ["Old", "List.TXT", "Мой Телефон.txt", "手机 A.txt", "CAFÉ.txt"].sort().join()]);
  });
  await pageRow("page: Restore shows the names of the files as they are, the automatic backup first, no warning, and restores the tapped one", async () => {
    const names = ["Phone.txt", "phone.txt", "Work.TXT", "Мой Телефон.txt", "手机.txt", "CAFÉ.txt"];
    const p = await withFiles([...names, "play-detach-auto.txt", "picture.png"]);
    fs.writeFileSync(stored("phone.txt"), `${DELTA}\n`);
    p.tap("restore");
    await p.wait(1000);
    const shown = p.entries().map((b) => b.textContent).filter((x) => x !== "Up one folder" && x !== "Old");
    const warned = !p.$("picker-save").hidden;
    await p.go("phone.txt");
    p.tap("confirm-yes");
    await p.wait(1000);
    return alike(["first", /^Automatic backup/.test(shown[0]), true], ["names", shown.slice(1).sort().join(), names.sort().join()],
      ["the part to save", warned, false], ["on the list", phone.listed(), DELTA]);
  });

  // --- the names in the folder window ------------------------------------------------
  // An app can make folders with a backslash or a line feed in the name. echo of mksh
  // reads \0057, \0012, \n and \c (http://man.midnightbsd.org/cgi-bin/man.cgi/man1/mksh.1);
  // each row runs the commands for the storage in every shell of a phone.
  const nameShells = phoneShells("page: the folder window", path.join(work, "phone-folder"));
  const UP = "Up one folder", NOTHING = "No folders or .txt files here.";
  // the page, its commands for the storage run by this shell; dirs, files: what is in Play-Detach
  const folderPage = async (shell, dirs, files = []) => {
    const p = await withFiles(files);
    fs.rmdirSync(stored("Old"));
    for (const d of dirs) fs.mkdirSync(stored(d));
    const storage = path.join(phone.dir, "storage");
    p.answers.unshift({ what: /^(?!.*\/play-detach\/play-detach ).*\/data\/media\/0/s, give(cmd) {
      const r = shell.run(cmd.split("/data/media/0").join(storage));
      const back = (x) => x.split(storage).join("/data/media/0");
      return { errno: r.errno, stdout: back(r.stdout), stderr: back(r.stderr) };
    } });
    return Object.assign(p, {
      open: async (id) => { p.tap(id); await p.wait(1000); },
      // the names in the window without the way up, or what it says instead
      shown: () => JSON.stringify(p.entries().map((b) => b.textContent).filter((x) => x !== UP).sort().concat(p.$("picker-list").querySelectorAll(".picker-empty").map((e) => `(${e.textContent})`))),
    });
  };
  const namesOf = (...names) => JSON.stringify(names.sort());
  // each of these folders is shown with its name, and opens: the file in it is seen
  const opens = async (shell, dirs, files = []) => {
    const p = await folderPage(shell, dirs, files);
    dirs.forEach((d, i) => putFile(`Play-Detach/${d}/inside ${i}.txt`));
    await p.open("restore");
    const seen = [["the names", p.shown(), namesOf(...dirs, ...files)]];
    for (const [i, d] of dirs.entries()) {
      if (!p.entries().some((b) => b.textContent === d)) {
        seen.push([`${JSON.stringify(d)} opened`, "not there", "opened"]);
        continue;
      }
      await p.go(d);
      seen.push([`${JSON.stringify(d)} opened`, p.shown(), namesOf(`inside ${i}.txt`)]);
      if (p.entries().some((b) => b.textContent === UP) && p.shown() !== seen[0][1]) await p.go(UP);
    }
    return alike(...seen);
  };
  for (const shell of nameShells) {
    const row = (name, f) => pageRow(`page: the folder window, ${name} (${shell.name})`, f);
    await row("folders with \\0057, \\0012, \\n or \\c in the name: shown with that name, they open, no other entry is made or hidden", () =>
      opens(shell, ["a\\0012d x\\0057..\\0057..\\0057outside", "b\\c", "play-detach-0.txt\\c", "AC\\new", "two\\\\"], ["play-detach-1.txt"]));
    await row("names with a line feed: left out, no entry is made of their parts", async () => {
      const p = await folderPage(shell, ["b\nf play-detach-9.txt", "c\nd made up", "e\n", "\nd g", "plain"], ["play-detach-1.txt", "h\nf play-detach-8.txt", "i.txt\n"]);
      await p.open("restore");
      return alike(["the names", p.shown(), namesOf("plain", "play-detach-1.txt")]);
    });
    await row("Save backup, a folder with \\c in its name stands before the file: the warning is shown", async () => {
      const p = await folderPage(shell, ["A\\c"], ["Phone.txt"]);
      await p.open("backup");
      await p.type("Phone.txt");
      return alike(["the warning", p.warning(), "replaced"]);
    });
    await row("a folder AC\\DC: shown with that name, it opens", () => opens(shell, ["AC\\DC"], ["play-detach-1.txt"]));
    await row("names with blanks, quotes, $, backquotes, a leading - and other alphabets: shown as they are, they open", () =>
      opens(shell, [" two  blanks ", "it's", 'say "hi"', "$HOME", "$(id)", "`id`", "-n", "-e x", "--", "Телефон", "手机", "Café", "*", "[a]"],
        ["my list.txt", "it's $HOME.txt", "-n.txt", "Телефон.txt", "手机.txt", "*.txt"]));
    await row("an empty folder says so, one that is gone gives the error and the window stays", async () => {
      const p = await folderPage(shell, ["empty", "gone"]);
      await p.open("restore");
      fs.rmdirSync(stored("gone"));
      await p.go("gone");
      const told = [p.toast(), p.shown()].join();
      await p.go("empty");
      return alike(["gone", told, `Could not open this folder,${namesOf("empty", "gone")}`], ["empty", p.shown(), JSON.stringify([`(${NOTHING})`])]);
    });
    await row("5000 entries: all are read, no program is started for each", async () => {
      const big = path.join(work, "phone-folder/big");
      // (long names: the whole list is more than the 128 KB one argument of a program can hold)
      const names = (kind) => Array.from({ length: 2500 }, (_, i) => `${kind} ${"of a camera ".repeat(4)}${String(i).padStart(4, "0")}`);
      if (!fs.existsSync(big)) {
        fs.mkdirSync(big);
        for (const n of names("folder")) fs.mkdirSync(path.join(big, n));
        for (const n of names("file")) fs.writeFileSync(path.join(big, n), "");
      }
      const list = taken(["exec"], constLine("sq"), fn("listDir"), "return listDir;")(async (cmd) => shell.run(cmd));
      shell.started();
      const r = await list(big), n = shell.started().length;
      return alike(["folders", r && r.dirs.join() === names("folder").join(), true], ["files", r && r.files.join() === names("file").join(), true], ["programs started", n <= 50 || n, true]);
    });
  }

  // --- the status after an update of the Play Store ---------------------------------
  // The Play Store can update itself and start again before the scan notices the new
  // version: the page shows what that start reported. The status comes from the real
  // play-detach: it scans what dumpsys says (the times are those of the phone's zone)
  // and reads the last report. Only Android's commands are stand-ins.
  const up = path.join(work, "store-update");
  for (const d of ["bin", "data", "storage", "noproc"]) fs.mkdirSync(path.join(up, d), { recursive: true });
  for (const [c, text] of Object.entries({
    id: "echo 0", pidof: "exit 1", logcat: "exit 0", magisk: "exit 1", am: "exit 0", cmd: "exit 0", su: "exit 0",
    dumpsys: `[ "$*" != "package com.android.vending" ] || cat "${up}/dump"`,
    pm: `echo "package:${ALPHA}  installer=com.android.vending"`,
  })) fs.writeFileSync(path.join(up, "bin", c), `#!/bin/sh\n${text}\n`, { mode: 0o755 });
  const upFile = (n) => path.join(up, "data", n);
  const upRun = (cmd) => {
    const r = cp.spawnSync(process.env.SH || "sh", [path.join(root, "module/play-detach"), cmd], { cwd: work, encoding: "utf8",
      env: { ...process.env, PATH: `${up}/bin:${process.env.PATH}`, PD_BB: "1", PD_DATA_DIR: `${up}/data`, PD_STORAGE: `${up}/storage`, PD_PROC: `${up}/noproc`, PD_FS_ROOT: up } });
    if (r.status !== 0) throw new Error(`play-detach ${cmd}: ${r.stderr}`);
    return r.stdout;
  };
  const two = (n) => String(n).padStart(2, "0");
  const dumpTime = (sec) => {
    const d = new Date(sec * 1000);
    return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())} ${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`;
  };
  const upNow = Math.floor(Date.now() / 1000);
  const upDump = (code, at) => fs.writeFileSync(path.join(up, "dump"), `Packages:
  Package [com.android.vending] (6f1d2ab):
    appId=10123
    codePath=/data/app/~~Zm9vYmFyYmF6cXV4MDAwMA==/com.android.vending-cXV4Zm9vYmFyYmF6MDAwMA==
    versionCode=${code} minSdk=31 targetSdk=35
    versionName=${code}.0-21 [0] [PR] 700000000
    timeStamp=${dumpTime(at - 5)}
    lastUpdateTime=${dumpTime(at)}
    User 0: ceDataInode=4242 installed=true hidden=false suspended=false stopped=false notLaunched=false enabled=0
      firstInstallTime=2009-01-01 00:00:00
`);
  const upReport = (at) => {
    fs.writeFileSync(upFile("status"), `loaded=${at} packages=1\n`);
    fs.writeFileSync(upFile("hook"), `hook=ok api=36 at=${at}\n`);
  };
  // version 1 is known for two hours, the list is three hours old
  const upPhone = () => {
    for (const f of fs.readdirSync(path.join(up, "data"))) fs.rmSync(upFile(f), { recursive: true });
    fs.writeFileSync(upFile("detach.list"), `${ALPHA}\n`);
    fs.utimesSync(upFile("detach.list"), upNow - 10800, upNow - 10800);
    upReport(upNow - 7000);
    upDump(84100, upNow - 90000);
    upRun("scan");
    fs.utimesSync(upFile("store"), upNow - 7200, upNow - 7200);
  };
  // what the page shows for the status of now: the line, its colour, and the
  // lines of Status and settings
  const upPage = async (list = [ALPHA]) => {
    const p = await openPage({ list });
    p.answer(/play-detach status/, answerOf(0, upRun("status"), ""));
    await p.wait(7000);
    p.tap("status");
    await p.wait(1000);
    return { line: p.$("status-text").textContent, state: p.$("status").dataset.state, lines: p.$("check-lines").children.map((li) => li.textContent) };
  };
  const [UP_ACTIVE, UP_WAITS] = ["Active in Play Store - 1 app detached", "Play Store updated - 1 app detached, checked when it opens"];
  const waitLine = (x) => x.lines.some((l) => l.startsWith("The Play Store was updated after its last start."));
  // the time of the update that is shown, by the minute: from the update to the scan
  const upTimes = (from) => {
    const all = [];
    for (let s = from; s <= Math.floor(Date.now() / 1000) + 59; s += 20) {
      all.push(new Date(s * 1000).toLocaleString("en-GB", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" }).replace(/\D+/g, " ").trim());
    }
    return all;
  };
  const upTime = (x, from) => {
    const l = x.lines.find((y) => y.startsWith("Play Store updated: "));
    return !!l && upTimes(from).includes(l.replace(/\D+/g, " ").trim());
  };
  await pageRow("page: the Play Store updated itself and started before the scan: active, nothing waits for the Play Store", async () => {
    upPhone();
    upDump(84200, upNow - 600);
    upReport(upNow - 590);
    upRun("scan");
    const x = await upPage();
    return alike(["the status line", x.line, UP_ACTIVE], ["its state", x.state, "ok"], ["the line about a check that is due", waitLine(x), false]);
  });
  await pageRow("page: the Play Store updated itself and started before the scan: its version and the time of the update are shown", async () => {
    upPhone();
    upDump(84200, upNow - 600);
    upReport(upNow - 590);
    upRun("scan");
    const x = await upPage();
    return alike(["the version", x.lines.includes("Play Store version: 84200.0-21"), true], ["the time", upTime(x, upNow - 600), true]);
  });
  await pageRow("page: the Play Store was updated and did not start since: updated, with the time, then active once it started", async () => {
    upPhone();
    upDump(84200, upNow - 600);
    upReport(upNow - 601);
    upRun("scan");
    const x = await upPage();
    upReport(Math.floor(Date.now() / 1000));
    const y = await upPage();
    return alike(["the status line", x.line, UP_WAITS], ["its state", x.state, "warn"], ["the line about a check that is due", waitLine(x), true],
      ["the time", upTime(x, upNow - 600), true], ["after a start", [y.line, y.state].join(), [UP_ACTIVE, "ok"].join()], ["the time then", upTime(y, upNow - 600), true]);
  });
  for (const [n, by, line] of [["a second before", -1, UP_ACTIVE], ["in the second of", 0, UP_ACTIVE], ["a second after", 1, UP_WAITS]]) {
    await pageRow(`page: a store file of an older version, updated ${n} the last report: read as before`, async () => {
      upPhone();
      fs.writeFileSync(upFile("store"), `code=84100 name=84100.0-21 changed=${upNow - 100 + by}\n`);
      upReport(upNow - 100);
      return alike(["the status line", (await upPage()).line, line]);
    });
  }
  await pageRow("page: the list was emptied: no apps detached yet, nothing waits for the Play Store", async () => {
    upPhone();
    fs.writeFileSync(upFile("detach.list"), "");
    const x = await upPage([]);
    return alike(["the status line", x.line, "No apps detached yet"], ["its state", x.state, "idle"], ["the lines", x.lines.join("|"),
      "With an empty list the module stays out of the Play Store.|Play Store version: 84100.0-21"]);
  });

  // --- the switches in Status and settings stay where they were put -----------------
  // The status and the list of excluded installers are read again while the page is
  // open. Each of them can be read before a change and arrive after it.
  const STORE = "com.aurora.store", OTHER = "org.fdroid.fdroid", APK = "com.google.android.packageinstaller";
  const STORES = [...PAGE_APPS, { pkg: "com.example.one", label: "One", by: STORE }, { pkg: "com.example.two", label: "Two", by: OTHER }];
  const LOOK = /play-detach status/, SKIPS = /play-detach autoskip( list)?$/;
  const AUTO = { "auto-detach": "" };
  const isOn = (p, id) => (p.$(id).checked ? "on" : "off");
  const auto = (p) => isOn(p, "ad-switch");
  const sign = (p) => (p.$("status-auto").hidden ? "no sign" : "sign");
  const signOf = (want) => (want === "on" ? "sign" : "no sign");
  const savedAuto = () => ("data/auto-detach" in phone.files ? "on" : "off");
  const savedSkip = () => phone.cli("autoskip").split("\n").filter(Boolean).join(" ");
  // the row of an installer, its switch
  const instRow = (p, who) => p.$("skip-list").querySelectorAll("label").find((l) => l.textContent.includes(who)) || null;
  const inst = (p, who) => { const r = p.$("skip").hidden ? null : instRow(p, who); return r ? (r.querySelector("input").checked ? "on" : "off") : "not there"; };
  const instLocked = (p, who) => { const i = instRow(p, who).querySelector("input"); return i.disabled || i.getAttribute("aria-disabled") === "true"; };
  const tapInst = (p, who) => instRow(p, who).click();
  const openSheet = async (p) => { p.tap("status"); await p.wait(1000); };
  const sheet = async (o = {}) => { const p = await openPage({ list: [ALPHA], ...o }); await openSheet(p); return p; };
  const stores = (o = {}) => sheet({ apps: STORES, ...o, files: { ...AUTO, ...(o.files || {}) } });
  // the next look at the status is on its way, its answer comes after open()
  const lookOnTheWay = async (p) => {
    const h = p.hold(LOOK);
    for (let i = 0; i < 100 && !h.waiting.length; i++) await p.wait(50);
    if (!h.waiting.length) throw new Error("the status was not read");
    return h;
  };
  // everything f shows from now on, at every step of the clock
  const follow = (p, f) => {
    const seen = [];
    const look = () => { const x = f(); if (x !== seen[seen.length - 1]) seen.push(x); };
    look();
    p.clock.after = look;
    return () => { look(); return seen.join(", then "); };
  };

  for (const want of ["on", "off"]) {
    const files = want === "on" ? {} : AUTO;
    await pageRow(`page: automatic detach switched ${want} while the status is read, the status arrives before the change is saved: the switch stays ${want}`, async () => {
      const p = await sheet({ files });
      const old = await lookOnTheWay(p), h = p.hold(/ autodetach /);
      p.tap("ad-switch");
      const shown = follow(p, () => auto(p));
      await p.wait(100);
      old.open();
      await p.wait(500);
      h.open();
      await p.wait(200);
      const then = sign(p);
      await p.wait(7000);
      return alike(["the switch", shown(), want], ["the sign", then, signOf(want)], ["the sign later", sign(p), signOf(want)], ["locked", p.$("ad-switch").disabled, false], ["saved", savedAuto(), want]);
    });
    await pageRow(`page: automatic detach switched ${want} while the status is read, the status arrives after the change is saved: the switch and the sign stay ${want}`, async () => {
      const p = await sheet({ files });
      const old = await lookOnTheWay(p);
      p.tap("ad-switch");
      const shown = follow(p, () => auto(p));
      await p.wait(200);
      const signs = follow(p, () => { shown(); return sign(p); });
      old.open();
      await p.wait(7000);
      return alike(["the switch", shown(), want], ["the sign", signs(), signOf(want)], ["saved", savedAuto(), want]);
    });
    await pageRow(`page: automatic detach switched ${want} and the window closed while the status is read: the sign in the status line stays ${want}`, async () => {
      const p = await sheet({ files });
      const old = await lookOnTheWay(p);
      p.tap("ad-switch");
      await p.wait(200);
      p.tap("settings-close");
      const signs = follow(p, () => sign(p));
      old.open();
      await p.wait(500);
      p.tap("status");
      const again = auto(p);
      await p.wait(7000);
      return alike(["the sign", signs(), signOf(want)], ["the switch when opened again", again, want], ["the switch later", auto(p), want]);
    });
  }
  await pageRow("page: automatic detach switched on right after the window opened, everything it reads arrives later: the switch stays on", async () => {
    const p = await openPage({ list: [ALPHA] });
    const old = p.hold(/play-detach (status|autoskip|autolog|history|autobackup)/);
    await openSheet(p);
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(200);
    old.open();
    await p.wait(7000);
    return alike(["the switch", shown(), "on"], ["the sign", sign(p), "sign"]);
  });
  await pageRow("page: automatic detach switched on while two looks at the status are on their way: the switch and the sign stay on", async () => {
    const p = await openPage({ list: [ALPHA] });
    const old = await lookOnTheWay(p);
    await openSheet(p);
    if (old.waiting.length < 2) return "the opened window did not read the status";
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(200);
    const signs = follow(p, () => { shown(); return sign(p); });
    old.open();
    await p.wait(7000);
    return alike(["the switch", shown(), "on"], ["the sign", signs(), "sign"]);
  });
  await pageRow("page: automatic detach switched on while the history is read after a look at the status: the switch stays on", async () => {
    const p = await sheet();
    const old = p.hold(/play-detach history/);
    phone.cli(`add ${BETA}`);
    for (let i = 0; i < 100 && !old.waiting.length; i++) await p.wait(50);
    if (!old.waiting.length) return "the history was not read";
    const h = p.hold(/ autodetach /);
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(100);
    old.open();
    await p.wait(500);
    h.open();
    await p.wait(7000);
    return alike(["the switch", shown(), "on"], ["the sign", sign(p), "sign"]);
  });
  await pageRow("page: automatic detach switched on and off again, the status read before each of them arrives after both: the switch stays off", async () => {
    const p = await sheet();
    const old = await lookOnTheWay(p);
    p.tap("ad-switch");
    await p.wait(200);
    p.tap("settings-close");
    await openSheet(p);
    if (old.waiting.length < 2) return "the opened window did not read the status";
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(200);
    const signs = follow(p, () => { shown(); return sign(p); });
    old.open();
    await p.wait(7000);
    return alike(["the switch", shown(), "off"], ["the sign", signs(), "no sign"], ["saved", savedAuto(), "off"]);
  });
  await pageRow("page: automatic detach switched on while the status cannot be read for a while: the switch and the sign stay on", async () => {
    const p = await sheet();
    const works = p.answer(LOOK, (cmd) => ({ ...phone.run(cmd), errno: 1, stderr: "Error: cannot read /data/adb/play-detach/detach.list\n" }));
    await p.wait(4000);
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(200);
    const signs = follow(p, () => { shown(); return sign(p); });
    await p.wait(7000);
    works();
    await p.wait(4000);
    return alike(["the switch", shown(), "on"], ["the sign", signs(), "sign"]);
  });
  await pageRow("page: automatic detach switched on while the status is read, the change fails: on until then, off with the error after it", async () => {
    const p = await sheet();
    const old = await lookOnTheWay(p), h = p.hold(/ autodetach /);
    phone.put("pm-fails", "");
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(100);
    phone.drop("pm-fails");
    old.open();
    await p.wait(500);
    const until = shown();
    h.open();
    await p.wait(200);
    const said = p.toast();
    await p.wait(7000);
    return alike(["while it is saved", until, "on"], ["the switch", shown(), "on, then off"], ["the message", said, "Error: cannot remember the installed apps, try again"], ["the sign", sign(p), "no sign"], ["locked", p.$("ad-switch").disabled, false]);
  });
  await pageRow("page: automatic detach switched on while the switch of an app is still saved, the window closed and opened meanwhile: it stays on", async () => {
    const p = await openPage({ list: [ALPHA] });
    const h = p.hold(/ add /);
    p.flip(GAMMA);
    await openSheet(p);
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(200);
    p.tap("settings-close");
    await openSheet(p);
    h.open();
    await p.wait(7000);
    return alike(["the switch", shown(), "on"], ["the sign", sign(p), "sign"], ["saved", savedAuto(), "on"], ["the app", [p.sw(GAMMA), phone.listed()].join(), `on,${listed(ALPHA, GAMMA)}`]);
  });

  for (const want of ["on", "off"]) {
    const files = want === "on" ? {} : { "auto-skip": `${STORE}\n` };
    await pageRow(`page: the switch of an installer turned ${want}, a look at the status while it is saved: it stays ${want}`, async () => {
      const p = await stores({ files });
      const h = p.hold(/ autoskip (add|remove) /);
      tapInst(p, STORE);
      const shown = follow(p, () => inst(p, STORE));
      await p.wait(4000);
      h.open();
      await p.wait(7000);
      return alike(["its switch", shown(), want], ["locked", instLocked(p, STORE), false], ["the other installer", inst(p, OTHER), "off"], ["saved", savedSkip(), want === "on" ? STORE : ""]);
    });
    for (const [when, first] of [["before the change is saved", true], ["after the change is saved", false]]) {
      await pageRow(`page: the switch of an installer turned ${want}, the list of installers read before it arrives ${when}: it stays ${want}`, async () => {
        const p = await stores({ files });
        p.tap("settings-close");
        const old = p.hold(SKIPS);
        await openSheet(p);
        if (!old.waiting.length) return "the opened window did not read the list of installers";
        const h = p.hold(/ autoskip (add|remove) /);
        tapInst(p, STORE);
        const shown = follow(p, () => inst(p, STORE));
        await p.wait(100);
        for (const x of first ? [old, h] : [h, old]) {
          x.open();
          await p.wait(500);
        }
        await p.wait(7000);
        return alike(["its switch", shown(), want], ["saved", savedSkip(), want === "on" ? STORE : ""]);
      });
    }
  }
  await pageRow("page: the switches of two installers turned on one after the other, a look at the status before the second is saved: both stay on", async () => {
    const p = await stores();
    const second = p.hold(/ autoskip add 'org/);
    tapInst(p, STORE);
    tapInst(p, OTHER);
    const shown = follow(p, () => [inst(p, STORE), inst(p, OTHER)].join());
    await p.wait(4000);
    second.open();
    await p.wait(7000);
    return alike(["the switches", shown(), "on,on"], ["saved", savedSkip(), `${STORE} ${OTHER}`]);
  });
  await pageRow("page: the switches of two installers turned on one after the other, the answer of the first arrives last: both stay on", async () => {
    const p = await stores();
    const first = p.hold(/ autoskip add 'com/), second = p.hold(/ autoskip add 'org/);
    tapInst(p, STORE);
    tapInst(p, OTHER);
    const shown = follow(p, () => [inst(p, STORE), inst(p, OTHER)].join());
    await p.wait(100);
    second.open();
    await p.wait(200);
    first.open();
    await p.wait(7000);
    return alike(["the switches", shown(), "on,on"], ["saved", savedSkip(), `${STORE} ${OTHER}`]);
  });
  await pageRow("page: the switch of an installer turned on, a look at the status while it is saved, the change fails: on until then, off with the error after it", async () => {
    const p = await stores({ files: { "disk-full": "" } });
    const h = p.hold(/ autoskip add /);
    tapInst(p, STORE);
    const shown = follow(p, () => inst(p, STORE));
    await p.wait(4000);
    const until = shown();
    h.open();
    await p.wait(200);
    const said = p.toast();
    await p.wait(7000);
    return alike(["while it is saved", until, "on"], ["its switch", shown(), "on, then off"], ["the message", said.includes("Error: cannot write /data/adb/play-detach/auto-skip") || said, true], ["locked", instLocked(p, STORE), false], ["saved", savedSkip(), ""]);
  });
  await pageRow("page: the switch of an installer turned on, a look at the status, tapped a second time while it is saved: no tap that can be made is lost", async () => {
    const p = await stores();
    const h = p.hold(/ autoskip (add|remove) /);
    tapInst(p, STORE);
    await p.wait(4000);
    const meanwhile = inst(p, STORE), can = !instLocked(p, STORE), want = can ? "off" : "on";
    tapInst(p, STORE);
    await p.wait(100);
    h.open();
    await p.wait(7000);
    return alike(["while it is saved", meanwhile, "on"], ["then", inst(p, STORE), want], ["saved", savedSkip(), can ? "" : STORE]);
  });

  // --- what stays: the switches in Status and settings -------------------------------
  for (const [who, api] of [["", true], [", a manager without the package calls", false]]) {
    for (const want of ["on", "off"]) {
      await pageRow(`page: automatic detach switched ${want}${who}: at once, one command, the message, the sign and the installers go with it, no app is drawn again`, async () => {
        const p = await sheet({ api, files: want === "on" ? {} : AUTO });
        phone.cli("scan"); // the seen apps are as this version saves them
        await p.wait(7000);
        const before = p.rows(), m = p.mark();
        p.tap("ad-switch");
        const shown = follow(p, () => auto(p));
        await p.wait(200);
        const said = p.toast(), along = [sign(p), p.$("skip").classList.contains("off") ? "greyed out" : "in use"].join();
        await p.wait(20000);
        const sent = p.since(m).filter((c) => !c.startsWith("play-detach status"));
        return alike(["the switch", shown(), want], ["the message", said, want === "on" ? "New sideloaded apps will be detached automatically" : "Automatic detach off"],
          ["the sign and the installers", along, want === "on" ? "sign,in use" : "no sign,greyed out"], ["commands other than the status", sent.join(), `play-detach autodetach ${want}`],
          ["looks at the status", p.since(m).length - sent.length <= 8, true], ["the rows stay", kept(before, p.rows()), true], ["saved", savedAuto(), want]);
      });
    }
    await pageRow(`page: an installer switched on, another one and the first one off again${who}: at once, one command each, the message, the others stay`, async () => {
      const p = await stores({ api });
      await p.wait(4000);
      const before = p.rows(), m = p.mark(), said = [], seen = [];
      for (const x of [STORE, OTHER, STORE]) {
        tapInst(p, x);
        const at = inst(p, x);
        await p.wait(200);
        said.push(p.toast());
        seen.push([at, inst(p, STORE), inst(p, OTHER), inst(p, APK)].join());
        await p.wait(4000);
      }
      const sent = p.since(m).filter((c) => !c.startsWith("play-detach status"));
      return alike(["the switches", seen.join(" "), "on,on,off,off on,on,on,off off,off,on,off"],
        ["the messages", said.join(), "Apps from Aurora Store are not detached automatically,Apps from F-Droid are not detached automatically,Apps from Aurora Store are detached automatically again"],
        ["the changes", sent.filter((c) => / (add|remove) /.test(c)).join(), `play-detach autoskip add '${STORE}',play-detach autoskip add '${OTHER}',play-detach autoskip remove '${STORE}'`],
        ["other commands", (sent.length <= 6 && sent.every((c) => c.startsWith("play-detach autoskip"))) || sent.join(), true], ["the rows stay", kept(before, p.rows()), true], ["saved", savedSkip(), OTHER]);
    });
  }
  await pageRow("page: Status and settings is open and nothing changes: each look reads only the status", async () => {
    const p = await stores({ files: { "auto-skip": `${STORE}\n` } });
    await p.wait(4000);
    const m = p.mark(), before = p.rows();
    const shown = follow(p, () => [auto(p), sign(p), inst(p, STORE), inst(p, OTHER)].join());
    await p.wait(30000);
    const sent = p.since(m);
    return alike(["commands", sent.length, 10], ["other than the status", sent.filter((c) => !c.startsWith("play-detach status")).join(), ""], ["shown", shown(), "on,sign,on,off"], ["the rows stay", kept(before, p.rows()), true]);
  });
  await pageRow("page: opened with automatic detach and an excluded installer from before: the sign is there, both switches are on", async () => {
    const p = await openPage({ list: [ALPHA], apps: STORES, files: { ...AUTO, "auto-skip": `${STORE}\n` } });
    const first = sign(p);
    p.tap("status");
    const at = auto(p);
    await p.wait(1000);
    return alike(["the sign", first, "sign"], ["at once", at, "on"], ["the installers", [STORE, OTHER].map((x) => inst(p, x)).join(), "on,off"]);
  });
  for (const [what, act] of [["on", (p) => p.tap("ad-switch")], ["on, a status read before it arrives after it", async (p) => {
    const old = await lookOnTheWay(p);
    p.tap("ad-switch");
    await p.wait(200);
    old.open();
  }]]) {
    await pageRow(`page: automatic detach switched ${what}, then off from the command line: off at the next look`, async () => {
      const p = await sheet();
      await act(p);
      await p.wait(300);
      phone.cli("autodetach off");
      await p.wait(4000);
      return alike(["the switch", auto(p), "off"], ["the sign", sign(p), "no sign"]);
    });
  }
  await pageRow("page: automatic detach switched on, off from the command line before the page has its answer: off at the next look", async () => {
    const p = await sheet();
    const h = p.hold(/ autodetach /);
    p.tap("ad-switch");
    await p.wait(100);
    phone.cli("autodetach off");
    h.open();
    await p.wait(7000);
    return alike(["the switch", auto(p), "off"], ["the sign", sign(p), "no sign"]);
  });
  for (const open of [true, false]) {
    await pageRow(`page: automatic detach switched on and off from the command line, Status and settings ${open ? "open" : "closed"}: shown at the next look`, async () => {
      const p = await openPage({ list: [ALPHA] });
      if (open) await openSheet(p);
      const seen = [];
      for (const to of ["on", "off", "on"]) {
        phone.cli(`autodetach ${to}`);
        await p.wait(4000);
        seen.push(open ? `${auto(p)} ${sign(p)}` : sign(p));
      }
      p.tap("status");
      return alike(["shown", seen.join(), open ? "on sign,off no sign,on sign" : "sign,no sign,sign"], ["the switch", auto(p), "on"]);
    });
  }
  await pageRow("page: automatic detach switched on, the page hidden at once, off from the command line meanwhile: off when it is shown again", async () => {
    const p = await sheet();
    p.tap("ad-switch");
    p.show(false);
    await p.wait(10000);
    phone.cli("autodetach off");
    p.show(true);
    await p.wait(500);
    return alike(["the switch", auto(p), "off"], ["the sign", sign(p), "no sign"]);
  });
  await pageRow("page: automatic detach cannot be switched on: back with the error, then on from the command line: on at the next look", async () => {
    const p = await sheet();
    phone.put("pm-fails", "");
    p.tap("ad-switch");
    const at = auto(p);
    await p.wait(200);
    phone.drop("pm-fails");
    const then = [auto(p), sign(p), p.$("ad-switch").disabled, p.toast()].join();
    await p.wait(7000);
    const later = [auto(p), sign(p)].join();
    phone.cli("autodetach on");
    await p.wait(4000);
    return alike(["at once", at, "on"], ["then", then, "off,no sign,false,Error: cannot remember the installed apps, try again"], ["later", later, "off,no sign"], ["at last", [auto(p), sign(p)].join(), "on,sign"]);
  });
  await pageRow("page: automatic detach cannot be switched off: back with the error, the sign stays", async () => {
    const p = await sheet({ files: AUTO });
    const works = p.answer(/ autodetach off/, answerOf(1, "", "rm: can't remove '/data/adb/play-detach/auto-detach': Read-only file system\nError: autodetach off: cannot remove /data/adb/play-detach/auto-detach\n"));
    p.tap("ad-switch");
    const at = auto(p);
    await p.wait(200);
    works();
    const then = [auto(p), sign(p), p.$("ad-switch").disabled].join(), said = p.toast();
    await p.wait(7000);
    return alike(["at once", at, "off"], ["then", then, "on,sign,false"], ["the message", said.includes("Error: autodetach off: cannot remove"), true], ["later", [auto(p), sign(p)].join(), "on,sign"]);
  });
  await pageRow("page: automatic detach switched on, the answer never comes: the message says so, the next look shows what is saved, the switch works again", async () => {
    const p = await sheet();
    const h = p.hold(/ autodetach /);
    p.tap("ad-switch");
    await p.wait(60100);
    const said = p.toast();
    p.holds.splice(p.holds.indexOf(h), 1);
    await p.wait(4000);
    const next = [auto(p), sign(p), p.$("ad-switch").disabled].join();
    p.tap("ad-switch");
    await p.wait(4000);
    return alike(["the message", said, "no answer from the root shell"], ["the next look", next, "on,sign,false"], ["switched off", [auto(p), sign(p), savedAuto()].join(), "off,no sign,off"]);
  });
  await pageRow("page: the answer of a look at the status never comes, automatic detach switched on meanwhile: it stays on, later looks work", async () => {
    const p = await sheet();
    const h = await lookOnTheWay(p);
    p.holds.splice(p.holds.indexOf(h), 1);
    p.tap("ad-switch");
    const shown = follow(p, () => auto(p));
    await p.wait(70000);
    const long = [shown(), sign(p)].join();
    phone.cli("autodetach off");
    await p.wait(4000);
    return alike(["meanwhile", long, "on,sign"], ["later", [auto(p), sign(p)].join(), "off,no sign"]);
  });
  await pageRow("page: the status cannot be read for a while: automatic detach, its sign and the installers stay as they were", async () => {
    const p = await stores({ files: { "auto-skip": `${STORE}\n` } });
    const shown = follow(p, () => [auto(p), sign(p), inst(p, STORE), inst(p, OTHER)].join());
    const works = p.answer(LOOK, answerOf(1, "", ""));
    await p.wait(7000);
    works();
    await p.wait(4000);
    return alike(["shown", shown(), "on,sign,on,off"]);
  });
  await pageRow("page: an installer cannot be excluded: its switch goes back with the error, the others stay", async () => {
    const p = await stores({ files: { "auto-skip": `${OTHER}\n`, "disk-full": "" } });
    tapInst(p, STORE);
    const at = inst(p, STORE);
    await p.wait(200);
    const then = [inst(p, STORE), instLocked(p, STORE), inst(p, OTHER)].join(), said = p.toast();
    phone.drop("disk-full");
    tapInst(p, STORE);
    await p.wait(7000);
    return alike(["at once", at, "on"], ["then", then, "off,false,on"], ["the message", said.includes("Error: cannot write /data/adb/play-detach/auto-skip"), true],
      ["tried again", [inst(p, STORE), inst(p, OTHER), savedSkip()].join(), `on,on,${STORE} ${OTHER}`]);
  });
  await pageRow("page: an installer switched on, the answer never comes: the message says so, the window opened again shows what is saved", async () => {
    const p = await stores();
    const h = p.hold(/ autoskip add /);
    tapInst(p, STORE);
    await p.wait(60100);
    const said = p.toast();
    p.holds.splice(p.holds.indexOf(h), 1);
    p.tap("settings-close");
    await openSheet(p);
    return alike(["the message", said, "no answer from the root shell"], ["its switch", [inst(p, STORE), instLocked(p, STORE)].join(), "on,false"]);
  });
  await pageRow("page: an installer switched on, then installers excluded and included from the command line: shown when Status and settings is opened again", async () => {
    const p = await stores();
    tapInst(p, STORE);
    await p.wait(200);
    p.tap("settings-close");
    phone.cli(`autoskip remove ${STORE}`);
    phone.cli(`autoskip add ${OTHER}`);
    await openSheet(p);
    return alike(["the switches", [STORE, OTHER].map((x) => inst(p, x)).join(), "off,on"]);
  });
  await pageRow("page: an installer excluded from the command line, then another one with its switch: both are on at the next look", async () => {
    const p = await stores();
    phone.cli(`autoskip add ${OTHER}`);
    tapInst(p, STORE);
    await p.wait(4000);
    return alike(["the switches", [STORE, OTHER].map((x) => inst(p, x)).join(), "on,on"], ["saved", savedSkip(), `${STORE} ${OTHER}`]);
  });
  await pageRow("page: the list of excluded installers cannot be read: their switches are hidden, automatic detach can be switched, they are back when it can be read", async () => {
    const p = await openPage({ list: [ALPHA], apps: STORES, files: { "auto-skip": `${STORE}\n` } });
    const works = p.answer(SKIPS, answerOf(1, "", "Error: cannot read /data/adb/play-detach/auto-skip\n"));
    await openSheet(p);
    const none = p.$("skip").hidden;
    p.tap("ad-switch");
    await p.wait(4000);
    const then = [auto(p), p.$("skip").hidden].join();
    works();
    p.tap("settings-close");
    await openSheet(p);
    return alike(["hidden", none, true], ["automatic detach on, still hidden", then, "on,true"], ["back", [STORE, OTHER].map((x) => inst(p, x)).join(), "on,off"]);
  });
  await pageRow("page: files of automatic detach edited by hand (text in the flag, Windows line ends, empty lines, no line end): the switches are right, one more installer is added to them", async () => {
    const p = await openPage({ list: [ALPHA], apps: STORES, files: { "auto-detach": "1\r\n", "auto-skip": `${OTHER}\r\n\r\ncom.example.unknown` } });
    await openSheet(p);
    const first = [auto(p), sign(p), ...[STORE, OTHER, "com.example.unknown"].map((x) => inst(p, x))].join();
    tapInst(p, STORE);
    await p.wait(4000);
    return alike(["at first", first, "on,sign,off,on,on"], ["one more", [STORE, OTHER, "com.example.unknown"].map((x) => inst(p, x)).join(), "on,on,on"], ["saved", savedSkip(), `${STORE} com.example.unknown ${OTHER}`]);
  });
  await pageRow("page: the installers shown are those of the apps and of the list, not the Play Store and not backup apps, a new one comes at the next look", async () => {
    const p = await stores({ apps: [...STORES, { pkg: "com.example.back", label: "Back", by: "org.swiftapps.swiftbackup" }], files: { "auto-skip": "com.example.unknown\n" } });
    const names = () => p.$("skip-list").querySelectorAll("small").map((x) => x.textContent).sort().join();
    const first = names();
    p.setApps([...STORES, { pkg: "com.example.fresh", label: "Fresh", by: "dev.imranr.obtainium" }]);
    await p.wait(4000);
    return alike(["at first", first, [STORE, "com.example.unknown", APK, OTHER].sort().join()], ["then", names(), [STORE, "com.example.unknown", APK, "dev.imranr.obtainium", OTHER].sort().join()]);
  });
  await pageRow("page: another language: the installers and the switches in Status and settings are shown in it, the switches stay", async () => {
    const p = await stores({ files: { "auto-skip": `${APK}\n` } });
    const first = instRow(p, APK).textContent.includes("Package installer (APK file)");
    p.tap("settings-close");
    p.language("ru");
    await p.wait(500);
    await openSheet(p);
    return alike(["at first", first, true], ["then", instRow(p, APK).textContent.includes("Установщик пакетов (APK-файл)"), true], ["the sign", [sign(p), p.$("status-auto").textContent].join(), "sign,Авто"],
      ["the switches", [auto(p), inst(p, APK), inst(p, STORE)].join(), "on,on,off"]);
  });
  await pageRow("page: the automatic backup switched off and on in Status and settings while the status is read: at once, in both windows, automatic detach stays", async () => {
    const p = await sheet({ files: AUTO });
    const both = () => [isOn(p, "set-backup"), isOn(p, "auto-switch"), "data/no-auto-backup" in phone.files ? "off" : "on"].join();
    const first = both(), seen = [];
    for (let i = 0; i < 2; i++) {
      const old = await lookOnTheWay(p);
      p.tap("set-backup");
      const at = isOn(p, "set-backup");
      await p.wait(200);
      old.open();
      await p.wait(200);
      seen.push([at, p.toast(), both()].join());
    }
    return alike(["at first", first, "off,off,off"], ["then", seen.join(" "), "on,Automatic backup on,on,on,on off,Automatic backup off,off,off,off"], ["automatic detach", [auto(p), sign(p)].join(), "on,sign"]);
  });
  await pageRow("page: the automatic backup cannot be switched on: its switch goes back with the error, in both windows", async () => {
    const p = await sheet();
    const text = "rm: can't remove '/data/adb/play-detach/no-auto-backup': Read-only file system\nError: autobackup on: cannot remove /data/adb/play-detach/no-auto-backup\n";
    p.answer(/ autobackup on/, answerOf(1, "", text));
    const seen = [];
    for (const id of ["set-backup", "auto-switch"]) {
      if (id === "auto-switch") {
        p.tap("settings-close");
        p.tab("detached");
        p.tap("backup");
        await p.wait(1000);
      }
      p.tap(id);
      const at = isOn(p, id);
      await p.wait(200);
      seen.push([at, isOn(p, "set-backup"), isOn(p, "auto-switch"), p.$(id).disabled, p.toast().includes("Error: autobackup on: cannot remove")].join());
    }
    return alike(["the switches", seen.join(" "), "on,off,off,false,true on,off,off,false,true"]);
  });

  // --- "Detached on" in the app menu ---------------------------------------------
  const HIST = /play-detach history/;
  const DAYS_AGO = PAGE_START / 1000 - 2 * 86400;
  const FRESH = "com.example.fresh";
  const histLines = () => (phone.files["data/history.log"] || { text: "" }).text.split("\n").filter(Boolean);
  // the text the menu has to show for a time, for the newest entry of an app
  const dateText = (sec, by = "by you") =>
    `Detached ${new Date(sec * 1000).toLocaleString("en-GB", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" })}, ${by}`;
  const newest = (pkg, by) => { const l = histLines().filter((x) => x.endsWith(` ${pkg}`)).pop(); return l && l.includes(" detach ") ? dateText(Number(l.split(" ")[0]), by) : "no entry"; };
  const dateShown = (p) => (p.$("appsheet").hidden ? "no menu" : p.$("app-hist").hidden ? "no date" : p.$("app-hist").textContent);
  const menuDate = async (p, pkg) => {
    await p.press(pkg);
    await p.wait(1000);
    const seen = dateShown(p);
    p.tap("app-close");
    await p.wait(100);
    return seen;
  };
  // the first command of this kind from now on: fails, or its answer never comes
  const once = {
    fails: (p, what, give) => { let n = 0; p.answer(what, (cmd) => (n++ ? phone.run(cmd) : give())); },
    lost: async (p, what) => {
      const h = p.hold(what);
      for (let i = 0; i < 200 && !h.waiting.length; i++) await p.wait(50);
      p.holds.splice(p.holds.indexOf(h), 1);
      await p.wait(62000);
    },
  };
  const noHistory = answerOf(1, "", "tail: can't open '/data/adb/play-detach/history.log': Input/output error\n");
  const newSecond = (p) => p.wait(1000 - (p.clock.now % 1000) + 20);
  const oneSecond = (n) => { const l = histLines().slice(-n).map((x) => x.split(" ")[0]); return l.length === n && new Set(l).size === 1; };

  for (const [how, trouble] of [["fails", (p) => once.fails(p, HIST, noHistory)], ["never gets an answer", (p) => once.lost(p, HIST)]]) {
    await pageRow(`page: an app detached from the command line, the first reading of the history after it ${how}: the app menu shows when it was detached`, async () => {
      const p = await openPage({ list: [ALPHA] });
      phone.cli(`add ${BETA}`);
      await trouble(p);
      await p.wait(10000);
      return alike(["the menu", await menuDate(p, BETA), newest(BETA)]);
    });
  }
  await pageRow("page: an app re-attached and detached again, the first reading of the history after it fails: the app menu shows the new date", async () => {
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n` } });
    const before = await menuDate(p, ALPHA);
    phone.cli(`remove ${ALPHA}`);
    phone.cli(`add ${ALPHA}`);
    once.fails(p, HIST, noHistory);
    await p.wait(10000);
    return alike(["before", before, dateText(DAYS_AGO)], ["the menu", await menuDate(p, ALPHA), newest(ALPHA)]);
  });
  await pageRow("page: a switch turned on, the first reading of the history after it fails: the app menu shows when it was detached", async () => {
    const p = await openPage({ list: [ALPHA] });
    once.fails(p, HIST, noHistory);
    p.flip(BETA);
    await p.wait(10000);
    return alike(["the menu", await menuDate(p, BETA), newest(BETA)]);
  });
  await pageRow("page: opened, the first reading of the history fails: the app menu shows when an app was detached", async () => {
    let n = 0;
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach auto ${ALPHA}\n` },
      each: (q) => { if (!n++) once.fails(q, HIST, noHistory); } });
    await p.wait(10000);
    return alike(["the menu", await menuDate(p, ALPHA), dateText(DAYS_AGO, "automatically")]);
  });
  await pageRow("page: two apps detached in the same second, the history read between them: the app menu shows the date of both", async () => {
    const p = await openPage({ list: [ALPHA] });
    await newSecond(p);
    p.flip(BETA);
    await p.wait(300);
    phone.cli(`add ${GAMMA}`);
    if (!oneSecond(2)) return "the two changes are not in one second";
    await p.wait(10000);
    return alike(["the first", await menuDate(p, BETA), newest(BETA)], ["the second", await menuDate(p, GAMMA), newest(GAMMA)]);
  });
  await pageRow("page: an app detached, another one re-attached and detached again in the same second, the history read between them: the app menu shows the new date", async () => {
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n` } });
    await newSecond(p);
    p.flip(BETA);
    await p.wait(300);
    phone.cli(`remove ${ALPHA}`);
    phone.cli(`add ${ALPHA}`);
    if (!oneSecond(3)) return "the changes are not in one second";
    await p.wait(10000);
    return alike(["the menu", await menuDate(p, ALPHA), newest(ALPHA)]);
  });
  await pageRow("page: the history cleared and an app detached in the same second: the app menu shows when it was detached", async () => {
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n` } });
    p.tap("status");
    await p.wait(1000);
    p.tap("hist-clear");
    await newSecond(p);
    p.tap("confirm-yes");
    const at = Math.floor(p.clock.now / 1000);
    await p.wait(300);
    phone.cli(`add ${GAMMA}`);
    if (Math.floor(p.clock.now / 1000) !== at || histLines().length !== 1) return "the history was not cleared in this second";
    p.tap("settings-close");
    await p.wait(10000);
    return alike(["the new one", await menuDate(p, GAMMA), newest(GAMMA)], ["the cleared one", await menuDate(p, ALPHA), "no date"]);
  });

  // --- what stays: the history -----------------------------------------------------
  const histReads = (p, m) => p.sent.slice(m).filter((s) => HIST.test(s.cmd));
  const looks = (p, m) => p.sent.slice(m).filter((s) => LOOK.test(s.cmd));
  const gaps = (sent) => sent.slice(1).map((s, i) => s.at - sent[i].at);
  await pageRow("page: two apps detached in two seconds, the history read between them: the app menu shows the date of both", async () => {
    const p = await openPage({ list: [ALPHA] });
    await newSecond(p);
    p.flip(BETA);
    await newSecond(p);
    phone.cli(`add ${GAMMA}`);
    await p.wait(10000);
    return alike(["in one second", oneSecond(2), false], ["the first", await menuDate(p, BETA), newest(BETA)], ["the second", await menuDate(p, GAMMA), newest(GAMMA)]);
  });
  await pageRow("page: the date in the app menu is there at once when the menu opens", async () => {
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n` } });
    await p.press(ALPHA);
    return alike(["the menu", dateShown(p), dateText(DAYS_AGO)]);
  });
  await pageRow("page: there is a history and nothing changes: each look reads only the status", async () => {
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n` } });
    await p.wait(4000);
    const m = p.mark(), before = p.rows();
    await p.wait(30000);
    return alike(["commands", p.since(m).length, 10], ["other than the status", p.since(m).filter((c) => !c.startsWith("play-detach status")).join(), ""], ["the rows stay", kept(before, p.rows()), true]);
  });
  await pageRow("page: after a change the history is not read again and again", async () => {
    const p = await openPage({ list: [ALPHA] });
    const m = p.mark();
    phone.cli(`add ${BETA}`);
    await p.wait(7000);
    const first = histReads(p, m).length, later = p.mark();
    await p.wait(30000);
    return alike(["readings", (first >= 1 && first <= 3) || first, true], ["later", histReads(p, later).length, 0]);
  });
  await pageRow("page: the time of the history lies ahead (the clock was corrected): it is not read again and again, the date is shown", async () => {
    const p = await openPage({ list: [ALPHA] });
    const m = p.mark();
    phone.files = { ...phone.files, "data/history.log": { text: `${DAYS_AGO} detach user ${ALPHA}\n`, time: Math.floor(p.clock.now / 1000) + 3600 } };
    await p.wait(30000);
    return alike(["readings", histReads(p, m).length <= 3 || histReads(p, m).length, true], ["the menu", await menuDate(p, ALPHA), dateText(DAYS_AGO)]);
  });
  await pageRow("page: the history can never be read: at most one try at each look, no message, the status and the switches go on", async () => {
    const said = new Set();
    let n = 0;
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n` }, each: (q) => {
      if (!n++) q.answer(HIST, noHistory);
      if (q.toast()) said.add(q.toast());
    } });
    phone.cli(`add ${BETA}`);
    await p.wait(4000);
    const m = p.mark(), before = p.rows();
    await p.wait(30000);
    const quick = gaps(histReads(p, m)).filter((g) => g < 2500).length;
    const seen = [looks(p, m).length, kept(before, p.rows()), states(p), p.$("status").dataset.state].join();
    phone.cli(`add ${GAMMA}`);
    await p.wait(4000);
    return alike(["readings one right after the other", quick, 0], ["looks, rows, switches, status", seen, "10,true,on,on,off,warn"], ["the next change", states(p), "on,on,on"],
      ["the menu", await menuDate(p, ALPHA), "no date"], ["messages", [...said].join(), ""]);
  });
  await pageRow("page: an app detached before there was a history, and one whose last entry says re-attached: no date in the app menu", async () => {
    const seen = [];
    for (const files of [{}, { "history.log": "" }, { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n${DAYS_AGO + 60} reattach user ${ALPHA}\n${DAYS_AGO} detach user ${DELTA}\n` }]) {
      const p = await openPage({ list: [ALPHA, BETA], files });
      await p.wait(4000);
      seen.push(await menuDate(p, ALPHA), await menuDate(p, BETA), await menuDate(p, DELTA));
    }
    return alike(["the menus", [...new Set(seen)].join(), "no date"]);
  });
  await pageRow("page: a history edited by hand or of another version (empty and unknown lines, Windows line ends, an unknown source, no line end): the entries that can be read are shown", async () => {
    const text = `\n${DAYS_AGO} detach user ${ALPHA}\r\nnot an entry\n${DAYS_AGO + 3600} detach elsewhere ${BETA}\n${DAYS_AGO} removed user ${GAMMA}\n${DAYS_AGO} detach user com..example\n${DAYS_AGO + 7200} detach import ${DELTA}`;
    const p = await openPage({ list: [ALPHA, BETA, GAMMA, DELTA], files: { "history.log": text } });
    const seen = [];
    for (const n of [ALPHA, BETA, GAMMA, DELTA]) seen.push(await menuDate(p, n));
    return alike(["the menus", seen.join("; "), [dateText(DAYS_AGO), dateText(DAYS_AGO + 3600), "no date", dateText(DAYS_AGO + 7200, "imported")].join("; ")]);
  });
  await pageRow("page: a long history: the menu knows its last two hundred entries, not the one before them", async () => {
    const more = Array.from({ length: 198 }, (_, i) => `${DAYS_AGO + 7200 + i} detach user com.example.other${i}\n`).join("");
    const p = await openPage({ list: [ALPHA, BETA, GAMMA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n${DAYS_AGO + 60} detach user ${BETA}\n${DAYS_AGO + 120} detach user ${GAMMA}\n${more}` } });
    return alike(["one more", await menuDate(p, ALPHA), "no date"], ["the first of them", await menuDate(p, BETA), dateText(DAYS_AGO + 60)], ["the second", await menuDate(p, GAMMA), dateText(DAYS_AGO + 120)]);
  });
  await pageRow("page: the history in Status and settings: the newest change first, eight at most, a new change at the next look", async () => {
    const p = await openPage({ list: [ALPHA], files: { "history.log": Array.from({ length: 9 }, (_, i) => `${DAYS_AGO + i} ${i % 2 ? "reattach" : "detach"} user com.example.n${i}\n`).join("") } });
    p.tap("status");
    await p.wait(1000);
    const names = () => p.$("hist-list").children.map((li) => li.querySelector("span").textContent.replace("com.example.", ""));
    const first = names().join();
    phone.cli(`add ${BETA}`);
    await p.wait(4000);
    return alike(["at first", first, "Detached: n8,Re-attached: n7,Detached: n6,Re-attached: n5,Detached: n4,Re-attached: n3,Detached: n2,Re-attached: n1"], ["then", names().slice(0, 2).join(), "Detached: Beta,Detached: n8"], ["entries", names().length, 8]);
  });
  await pageRow("page: the history cleared: nothing of it is shown, the list stays, a later change is shown", async () => {
    const p = await openPage({ list: [ALPHA], files: { "history.log": `${DAYS_AGO} detach user ${ALPHA}\n` } });
    p.tap("status");
    await p.wait(1000);
    const before = p.$("hist").hidden;
    p.tap("hist-clear");
    p.tap("confirm-yes");
    await p.wait(500);
    const then = [p.$("hist").hidden, p.toast()].join();
    p.tap("settings-close");
    await p.wait(7000);
    const menu = await menuDate(p, ALPHA);
    phone.cli(`add ${BETA}`);
    await p.wait(7000);
    return alike(["hidden before", before, false], ["then", then, "true,Cleared"], ["the menu", menu, "no date"], ["on the list", phone.listed(), listed(ALPHA, BETA)], ["the later change", await menuDate(p, BETA), newest(BETA)]);
  });

  // --- opened without a root manager, the language is changed ------------------------
  const NO_MANAGER = { en: "Open this page from your root manager", ru: "Откройте эту страницу через root-менеджер", zh: "请从 root 管理器中打开此页面" };
  const line = (p) => `${p.$("status-text").textContent} (${p.$("status").dataset.state})`;
  for (const [from, to] of [["en", "ru"], ["en", "zh"], ["ru", "en"]]) {
    await pageRow(`page: opened without a root manager in one language, another one chosen (${from}, ${to}): the message about it is shown in the new language`, async () => {
      const p = await openPage({ bridge: false, late: true, lang: from });
      p.language(to);
      await p.wait(1000);
      const soon = line(p);
      await p.wait(10000);
      return alike(["soon", soon, `${NO_MANAGER[to]} (error)`], ["later", line(p), `${NO_MANAGER[to]} (error)`]);
    });
  }
  await pageRow("page: opened without a root manager, the language changed several times and back: the message is in the last one", async () => {
    const p = await openPage({ bridge: false, late: true });
    for (const l of ["ru", "zh", "en"]) p.language(l);
    await p.wait(1000);
    return alike(["the line", line(p), `${NO_MANAGER.en} (error)`]);
  });

  // --- what stays: the language -------------------------------------------------------
  await pageRow("page: opened without a root manager: the message in the language the page remembers, no app, no window opens", async () => {
    const seen = [];
    for (const lang of ["en", "ru", "zh"]) {
      const p = await openPage({ bridge: false, late: true, lang });
      p.tap("status");
      await p.wait(4000);
      seen.push([line(p) === `${NO_MANAGER[lang]} (error)` || line(p), p.rows().length, p.$("settings").hidden].join());
    }
    return alike(["the pages", seen.join(" "), "true,0,true true,0,true true,0,true"]);
  });
  await pageRow("page: opened without a root manager, another language chosen: the other texts change, the choice is remembered", async () => {
    const p = await openPage({ bridge: false, late: true });
    p.language("ru");
    await p.wait(1000);
    return alike(["remembered", p.win.localStorage.getItem("pd-lang"), "ru"], ["the search", p.$("search").getAttribute("placeholder") !== "Search apps" && /[а-я]/i.test(p.$("search").getAttribute("placeholder")), true],
      ["the page", p.doc.documentElement.getAttribute("lang"), "ru"], ["apps", p.rows().length, 0]);
  });
  const RU_ACTIVE = "Работает в Play Маркете - откреплено 1";
  await pageRow("page: another language chosen while the apps are loaded: loading is said in it, then the status and the apps, the choice is saved", async () => {
    let h = null;
    const p = await openPage({ list: [ALPHA], late: true, each: (q) => { h = h || q.hold(/play-detach list/); } });
    const first = p.$("status-text").textContent;
    p.language("ru");
    await p.wait(500);
    const loading = p.$("status-text").textContent;
    h.open();
    await p.wait(1500);
    return alike(["at first", first, "Loading..."], ["then", loading, "Загрузка..."], ["loaded", p.$("status-text").textContent, RU_ACTIVE], ["the apps", p.names(), "alpha beta delta gamma"],
      ["saved", [phone.files["data/lang"].text.trim(), p.win.localStorage.getItem("pd-lang"), /описание|скрыва|Play/i.test(phone.files["mod/module.prop"].text)].join(), "ru,ru,true"]);
  });
  await pageRow("page: another language chosen after the apps are loaded: the status, the apps and the message about removed ones in it, it stays", async () => {
    const p = await openPage({ list: [GONE] });
    p.language("ru");
    await p.wait(1000);
    const soon = [p.$("status-text").textContent, p.row(GONE).textContent.includes("Не установлено")].join();
    await p.wait(10000);
    return alike(["soon", soon, `${RU_ACTIVE},true`], ["later", p.$("status-text").textContent, RU_ACTIVE], ["saved", phone.files["data/lang"].text.trim(), "ru"]);
  });
  await pageRow("page: no language remembered: the one of the language file is used once it is read, the status is shown in it", async () => {
    const p = await openPage({ list: [ALPHA], lang: null, files: { lang: "ru\n" } });
    await p.wait(1000);
    return alike(["the status", p.$("status-text").textContent, RU_ACTIVE], ["the file", phone.files["data/lang"].text.trim(), "ru"]);
  });
  await pageRow("page: the status cannot be read, another language chosen: the error is shown in it, not Loading", async () => {
    let n = 0;
    const p = await openPage({ list: [ALPHA], each: (q) => { if (!n++) q.answer(LOOK, answerOf(1, "", "Error: cannot read the status\n")); } });
    const first = line(p);
    p.language("ru");
    await p.wait(1000);
    return alike(["at first", first, "Problem: Error: cannot read the status (error)"], ["then", line(p), "Проблема: Error: cannot read the status (error)"]);
  });

  // --- pm fails once when an app was installed or removed ----------------------------
  const PM = /\bpm (list|path) |\bcmd (package|user) /;
  const pmCalls = (p, m = 0) => p.sent.slice(m).filter((s) => PM.test(s.cmd));
  const badge = (p, pkg) => { const r = p.row(pkg); return r ? r.querySelector(".name").textContent : "no row"; };
  // the first call of pm from now on
  const pmOnce = (file) => async (p) => {
    const m = p.mark();
    phone.put(file, "");
    for (let i = 0; i < 100 && !pmCalls(p, m).length; i++) await p.wait(50);
    phone.drop(file);
  };
  for (const [how, trouble] of [["fails", pmOnce("pm-fails")], ["gives nothing", pmOnce("pm-empty")], ["never gets an answer", (p) => once.lost(p, PM)]]) {
    await pageRow(`page: a new app detached automatically, the first call of pm after it ${how}: it is shown as installed at one of the next looks`, async () => {
      const p = await openPage({ list: [ALPHA], files: AUTO });
      p.setApps([...PAGE_APPS, plus(FRESH)]);
      await trouble(p);
      await p.wait(13000);
      return alike(["the new app", [badge(p, FRESH), p.sw(FRESH)].join(), "New freshSideloaded,on"], ["the note", p.note(), ""], ["User apps", p.count("n-user"), 5]);
    });
    await pageRow(`page: a detached app and another one removed, the first call of pm after it ${how}: one is marked, the other one goes away at one of the next looks`, async () => {
      const p = await openPage({ list: [BETA] });
      p.setApps(without(BETA, DELTA));
      await trouble(p);
      await p.wait(13000);
      return alike(["the detached one", [p.ghost(BETA), p.sw(BETA)].join(), "true,on"], ["User apps", p.names(), "beta alpha gamma"], ["their number", p.count("n-user"), 2]);
    });
  }
  await pageRow("page: a manager without the package calls, a new app, the first call of pm after it fails: it is shown at one of the next looks", async () => {
    const p = await openPage({ api: false, list: [ALPHA] });
    p.setApps([...PAGE_APPS, plus(FRESH)]);
    await pmOnce("pm-fails")(p);
    await p.wait(13000);
    return alike(["the new app", [badge(p, FRESH), p.sw(FRESH)].join(), `${FRESH}Sideloaded,off`]);
  });
  await pageRow("page: apps installed and removed while pm fails for some looks: all are right once it works", async () => {
    const p = await openPage({ list: [BETA] });
    const [one, two] = [plus(FRESH), plus("com.example.later")];
    p.setApps([...PAGE_APPS, one]);
    phone.put("pm-fails", "");
    await p.wait(7000);
    phone.drop("pm-fails");
    p.setApps([...without(BETA, DELTA), one, two]);
    phone.put("pm-fails", "");
    await p.wait(7000);
    phone.drop("pm-fails");
    await p.wait(13000);
    return alike(["User apps", p.names(), "beta alpha gamma fresh later"], ["the detached one", p.ghost(BETA), true], ["the new ones", [p.ghost(FRESH), p.ghost(two.pkg)].join(), "false,false"]);
  });

  // --- what stays: apps installed and removed while the page is open ------------------
  for (const [how, file] of [["fails", "pm-fails"], ["gives nothing", "pm-empty"]]) {
    for (const [who, api] of [["", true], [", a manager without the package calls", false]]) {
      await pageRow(`page: an app was installed and pm ${how} from then on${who}: at most one try at each look, the status and the list go on, no row is drawn again, no message`, async () => {
        const said = new Set();
        const p = await openPage({ api, list: [ALPHA], each: (q) => { if (q.toast()) said.add(q.toast()); } });
        p.setApps([...PAGE_APPS, plus(FRESH)]);
        phone.put(file, "");
        const m = p.mark();
        await p.wait(4000);
        const before = p.rows();
        await p.wait(20000);
        const same = kept(before, p.rows());
        phone.cli(`add ${BETA}`);
        await p.wait(4000);
        return alike(["tries one right after the other", gaps(pmCalls(p, m)).filter((g) => g < 2500).length, 0], ["the longest time without a look", Math.max(...gaps(looks(p, m))) <= 3500 || Math.max(...gaps(looks(p, m))), true],
          ["the rows stay", same, true], ["the change of the list", states(p), "on,on,off"], ["marked", [ALPHA, BETA, GAMMA, DELTA].some(p.ghost), false], ["messages", [...said].join(), ""]);
      });
    }
  }
  for (const [who, api] of [["", true], [", a manager without the package calls", false]]) {
    await pageRow(`page: an app was installed and pm works${who}: it is asked once, then each look reads only the status and no row is drawn again`, async () => {
      const p = await openPage({ api, list: [ALPHA] });
      const m = p.mark();
      p.setApps([...PAGE_APPS, plus(FRESH)]);
      await p.wait(7000);
      const there = badge(p, FRESH), later = p.mark(), before = p.rows();
      await p.wait(20000);
      return alike(["the new app", there, `${api ? "New fresh" : FRESH}Sideloaded`], ["calls of pm", pmCalls(p, m).length, 1],
        ["later, other than the status", p.since(later).filter((c) => !c.startsWith("play-detach status")).join(), ""], ["the rows stay", kept(before, p.rows()), true]);
    });
  }
  await pageRow("page: an app installed and removed again while pm fails: nothing of it is shown, the others stay", async () => {
    const p = await openPage({ list: [ALPHA] });
    p.setApps([...PAGE_APPS, plus(FRESH)]);
    phone.put("pm-fails", "");
    await p.wait(4000);
    phone.drop("pm-fails");
    p.setApps(PAGE_APPS);
    await p.wait(13000);
    return alike(["User apps", p.names(), "alpha beta delta gamma"], ["marked", [ALPHA, BETA, GAMMA, DELTA].some(p.ghost), false], ["the note", p.note(), ""]);
  });
  await pageRow("page: an app installed while the status cannot be read: it is shown once the status can be read", async () => {
    const p = await openPage({ list: [ALPHA] });
    const works = p.answer(LOOK, answerOf(1, "", ""));
    p.setApps([...PAGE_APPS, plus(FRESH)]);
    await p.wait(7000);
    works();
    await p.wait(7000);
    return alike(["the new app", [badge(p, FRESH), p.sw(FRESH)].join(), "New freshSideloaded,off"]);
  });
  await pageRow("page: the file with the known apps is lost and made anew: the apps and the marks stay, pm is not asked again and again", async () => {
    const p = await openPage({ list: [ALPHA, GONE] });
    const m = p.mark();
    phone.drop("seen.list");
    await p.wait(10000);
    phone.cli("scan");
    await p.wait(20000);
    return alike(["User apps", p.names(), "gone alpha beta delta gamma"], ["marked", [GONE, ALPHA, BETA].map(p.ghost).join(), "true,false,false"], ["calls of pm", pmCalls(p, m).length <= 2 || pmCalls(p, m).length, true]);
  });

  // --- apps that are installed only in the work profile -------------------------------
  // Android 10 to 12: pm lists the main user's apps when no user is named
  const CHAT = { pkg: "com.example.chat", label: "Chat", by: "com.android.vending", gone: true, work: true };
  const MAIL = { pkg: "com.example.mail", label: "Mail", by: "com.google.android.packageinstaller", gone: true, work: true };
  const RADIO = { pkg: "com.example.radio", label: "Radio", system: true, by: "null", gone: true, work: true };
  const WITH_WORK = [...PAGE_APPS, CHAT, MAIL];
  const OLD = { android: 12, profile: "running" };
  for (const [what, o] of [["Android 12", OLD], ["Android 11", { ...OLD, android: 11 }], ["Android 10", { ...OLD, android: 10 }], ["Android 12, the work profile is switched off", { ...OLD, profile: "off" }]]) {
    await pageRow(`page: ${what}: apps that are only in the work profile are shown as installed, with their marks, an app that is nowhere is not`, async () => {
      const p = await openPage({ ...o, apps: WITH_WORK, list: [ALPHA, CHAT.pkg, GONE] });
      const seen = () => [badge(p, CHAT.pkg), p.sw(CHAT.pkg), badge(p, MAIL.pkg), p.sw(MAIL.pkg), p.ghost(GONE)].join();
      const first = seen();
      await p.wait(10000);
      p.tab("detached");
      return alike(["at first", first, "Chat,on,MailSideloaded,off,true"], ["User apps", p.count("n-user"), 6], ["Sideloaded", p.count("n-side"), 2],
        ["Detached", p.names(), "gone alpha chat"], ["the note", p.note(), "1 app on the list is not installed."]);
    });
  }
  await pageRow("page: Android 12: no app of the work profile is shown as Not installed for a moment", async () => {
    const wrong = new Set();
    const p = await openPage({ ...OLD, apps: WITH_WORK, list: [CHAT.pkg, MAIL.pkg], each: (q) => [CHAT, MAIL].forEach((a) => q.ghost(a.pkg) && wrong.add(a.pkg)) });
    await p.wait(10000);
    return alike(["shown as not installed", [...wrong].join() || "none", "none"], ["switches", [CHAT, MAIL].map((a) => p.sw(a.pkg)).join(), "on,on"]);
  });
  await pageRow("page: Android 12: an app of the work profile is detached and re-attached like the others, its menu shows who installed it", async () => {
    const p = await openPage({ ...OLD, apps: WITH_WORK, list: [ALPHA] });
    await p.press(MAIL.pkg);
    const menu = p.$("app-src").hidden ? "nothing" : p.$("app-src").textContent;
    p.tap("app-close");
    p.flip(MAIL.pkg);
    await p.wait(7000);
    const on = [p.sw(MAIL.pkg), p.ghost(MAIL.pkg), phone.listed()].join();
    p.flip(MAIL.pkg);
    await p.wait(7000);
    return alike(["the menu", menu.includes("Package installer (APK file)") || menu, true], ["detached", on, `on,false,${listed(ALPHA, MAIL.pkg)}`], ["re-attached", [p.sw(MAIL.pkg), phone.listed()].join(), `off,${ALPHA}`]);
  });
  await pageRow("page: Android 12: Remove takes only the app that is nowhere off the list, not the one in the work profile", async () => {
    const p = await openPage({ ...OLD, apps: WITH_WORK, list: [CHAT.pkg, GONE] });
    p.tab("detached");
    p.tap("ghost-remove");
    p.tap("confirm-yes");
    await p.wait(1000);
    return alike(["on the list", phone.listed(), CHAT.pkg], ["Detached", p.names(), "chat"]);
  });
  await pageRow("page: Android 12, a manager without the package calls: apps that are only in the work profile are shown as installed", async () => {
    const p = await openPage({ ...OLD, api: false, apps: WITH_WORK, list: [CHAT.pkg, GONE] });
    await p.wait(4000);
    return alike(["the work apps", [badge(p, CHAT.pkg), p.sw(CHAT.pkg), badge(p, MAIL.pkg), p.sw(MAIL.pkg)].join(), `${CHAT.pkg},on,${MAIL.pkg}Sideloaded,off`], ["the one that is nowhere", p.ghost(GONE), true]);
  });
  await pageRow("page: Android 12, a manager without the package calls: a system app that is only in the work profile is shown as installed", async () => {
    const p = await openPage({ ...OLD, api: false, apps: [...PAGE_APPS, RADIO], list: [RADIO.pkg] });
    await p.wait(4000);
    p.tab("system");
    return alike(["System apps", p.names(), "radio settings video"], ["marked", p.ghost(RADIO.pkg), false], ["switch", p.sw(RADIO.pkg), "on"]);
  });
  await pageRow("page: Android 12: an app in both profiles removed from the main one while the page is open: it is still installed, removed from both it is not", async () => {
    const both = (o) => [...without(BETA), { pkg: BETA, label: "Beta", by: "com.android.vending", work: true, ...o }];
    const p = await openPage({ ...OLD, apps: both({}), list: [BETA] });
    const first = badge(p, BETA);
    p.setApps(both({ gone: true }));
    await p.wait(7000);
    const main = badge(p, BETA);
    p.setApps([...without(BETA), plus(FRESH)]);
    await p.wait(7000);
    return alike(["in both", first, "Beta"], ["in the work profile", main, "Beta"], ["in none", p.ghost(BETA), true]);
  });
  await pageRow("page: Android 12: an app installed for the main user, the list of the work profile fails once: all are right at one of the next looks", async () => {
    const p = await openPage({ ...OLD, apps: WITH_WORK, list: [CHAT.pkg] });
    p.setApps([...WITH_WORK, plus(FRESH)]);
    await pmOnce("pm-fails-work")(p);
    await p.wait(13000);
    return alike(["the apps", [CHAT.pkg, MAIL.pkg, FRESH].map((n) => badge(p, n)).join(), "Chat,MailSideloaded,New freshSideloaded"], ["switches", [CHAT.pkg, MAIL.pkg, FRESH].map(p.sw).join(), "on,off,off"]);
  });

  // --- what stays: phones without a work profile, and apps in several profiles ---------
  for (const android of [10, 11, 12, 13]) {
    for (const [who, api, calls] of [["", true, 1], [", a manager without the package calls", false, 3]]) {
      await pageRow(`page: Android ${android} without a work profile${who}: the same apps and marks, no call of pm more than needed`, async () => {
        let first = 0;
        const p = await openPage({ android, api, list: [ALPHA, VIDEO, GONE], each: (q) => { if (!first && q.rows().length) first = q.sent.length; } });
        await p.wait(20000);
        const user = p.names(), marks = [GONE, ALPHA, GAMMA].map((n) => badge(p, n)).join();
        const n = ["n-user", "n-system", "n-detached", "n-side"].map(p.count).join();
        p.tab("system");
        return alike(["User apps", user, "gone alpha beta delta gamma"], ["marks", marks, api ? `${GONE}Not installed,Alpha,GammaSideloaded` : `${GONE}Not installed,${ALPHA},${GAMMA}Sideloaded`], ["numbers", n, "4,2,3,1"],
          ["System apps", p.names(), "video settings"], ["calls of pm", pmCalls(p).length, calls], ["commands before the first drawing", first <= (api ? 8 : 10) || first, true]);
      });
    }
  }
  for (const [who, api, calls] of [["", true, 1], [", a manager without the package calls", false, 3]]) {
    await pageRow(`page: Android 13 with a work profile${who}: its apps are shown as installed, each app once, no call of pm more than needed`, async () => {
      const p = await openPage({ android: 13, profile: "running", api, apps: [...PAGE_APPS.map((a) => ({ ...a, work: a.pkg === BETA })), CHAT, MAIL], list: [CHAT.pkg, GONE] });
      await p.wait(20000);
      return alike(["User apps", p.names().split(" ").sort().join(" "), "alpha beta chat delta gamma gone mail"], ["marked", [GONE, CHAT.pkg, MAIL.pkg].map(p.ghost).join(), "true,false,false"], ["calls of pm", pmCalls(p).length, calls]);
    });
  }
  for (const android of [10, 11, 12, 13]) {
    await pageRow(`page: Android ${android}: apps in both profiles have one row each, removed from both they are marked or go away`, async () => {
      const inBoth = (a) => (a.system ? a : { ...a, work: true });
      const p = await openPage({ android, profile: "running", apps: PAGE_APPS.map(inBoth), list: [BETA] });
      const first = [p.names(), p.count("n-user"), p.count("n-side")].join();
      p.setApps(without(BETA, DELTA).map(inBoth));
      await p.wait(7000);
      return alike(["at first", first, "beta alpha delta gamma,4,1"], ["then", [p.names(), p.ghost(BETA), p.count("n-user")].join(), "beta alpha gamma,true,2"]);
    });
  }
  for (const android of [10, 11, 12, 13]) {
    for (const [what, o] of [["with", { profile: "running" }], ["without", {}]]) {
      await pageRow(`page: Android ${android} ${what} a work profile: an app that was removed and has left its data is Not installed`, async () => {
        const seen = [];
        for (const api of [true, false]) {
          const p = await openPage({ ...o, android, api, apps: PAGE_APPS.map((a) => (a.pkg === BETA || a.pkg === DELTA ? { ...a, gone: true } : a)), list: [ALPHA, BETA] });
          await p.wait(4000);
          seen.push([p.names(), p.ghost(BETA), p.ghost(ALPHA)].join());
        }
        return alike(["the apps", seen.join(" / "), "beta alpha gamma,true,false / beta alpha gamma,true,false"]);
      });
    }
  }
  for (const [what, o] of [["", {}], [" and there is a work profile", { profile: "running" }]]) {
    await pageRow(`page: pm does not know the option for a user${what}: the main user's apps are shown as before, no error among them`, async () => {
      const seen = [];
      for (const api of [true, false]) {
        const p = await openPage({ ...o, android: 12, api, list: [ALPHA, GONE], files: { "pm-no-user": "" } });
        p.setApps([...PAGE_APPS, plus(FRESH)]);
        await p.wait(7000);
        seen.push([p.names().split(" ").sort().join(" "), [ALPHA, BETA, GAMMA, DELTA, FRESH].some(p.ghost), p.$("list").textContent.includes("Error"), p.toast()].join());
      }
      return alike(["the apps", seen.join(" / "), "alpha beta delta fresh gamma gone,false,false, / alpha beta delta fresh gamma gone,false,false,"]);
    });
  }
  await pageRow("page: Android 12, the list of the work profile can never be read: the main user's apps are right, a new one too, at most one try at each look, no message", async () => {
    const said = new Set();
    const p = await openPage({ ...OLD, list: [ALPHA], files: { "pm-fails-work": "" }, each: (q) => { if (q.toast()) said.add(q.toast()); } });
    p.setApps([...PAGE_APPS, plus(FRESH)]);
    const m = p.mark();
    await p.wait(20000);
    return alike(["User apps", p.names(), "alpha beta delta gamma fresh"], ["marked", [ALPHA, BETA, GAMMA, DELTA, FRESH].some(p.ghost), false], ["tries one right after the other", gaps(pmCalls(p, m)).filter((g) => g < 2500).length, 0], ["messages", [...said].join(), ""]);
  });

  // --- the status when the list has a time in the future ----------------------------
  // The list was changed while the clock was ahead, then the clock was set right. The
  // status comes from the real play-detach at each look: nothing is remembered between
  // two looks, and the time of the page goes on.
  const AHEAD = 30 * 86400;
  // the page with ALPHA detached; list, report: seconds from now
  const aheadPage = async (list, report) => {
    const p = await openPage({ list: [ALPHA] });
    const now = () => Math.floor(p.clock.now / 1000);
    p.answer(LOOK, (cmd) => {
      phone.known.clear();
      return phone.run(cmd);
    });
    p.listTime = (sec) => { phone.files = { ...phone.files, "data/detach.list": { ...phone.files["data/detach.list"], time: now() + sec } }; };
    p.report = (sec) => {
      phone.put("status", `loaded=${now() + sec} packages=1\n`);
      phone.put("hook", `hook=ok api=36 at=${now() + sec}\n`);
    };
    p.line = () => [p.$("status-text").textContent, p.$("status").dataset.state].join();
    p.listTime(list);
    p.report(report);
    await p.wait(4000);
    return p;
  };
  const [AH_OK, AH_WAITS] = ["Active in Play Store - 1 app detached,ok", "1 app detached - applies when the Play Store opens,warn"];
  await pageRow("page: the list was just changed, its time two seconds ahead: it applies when the Play Store opens, active after its start", async () => {
    const p = await aheadPage(-120, -60);
    p.listTime(2);
    p.show(true); // it looks at once
    await p.wait(500);
    const first = p.line();
    await p.wait(6000);
    const later = p.line();
    p.report(0);
    await p.wait(4000);
    return alike(["at first", first, AH_WAITS], ["later", later, AH_WAITS], ["after the start", p.line(), AH_OK]);
  });
  await pageRow("page: the list and the last report have times ahead: the later one counts", async () => {
    const p = await aheadPage(AHEAD, AHEAD + 60);
    const started = p.line();
    p.listTime(AHEAD + 120);
    await p.wait(4000);
    return alike(["the report is later", started, AH_OK], ["the list is later", p.line(), AH_WAITS]);
  });
  await pageRow("page: the list has a time ahead: it is not read again at each look, a change with the same number of apps is shown", async () => {
    const p = await aheadPage(AHEAD, 0);
    await p.wait(4000);
    const m = p.mark();
    await p.wait(12000);
    const again = reads(p.since(m));
    phone.cli(`set ${BETA}`);
    p.listTime(AHEAD + 60);
    await p.wait(4000);
    return alike(["readings of the list", again, 0], ["the switches", states(p), "off,on,off"]);
  });

  // The phone's logging is off (Developer options): the log has no line of the
  // module. A process of the Play Store runs; the page that holds the module's
  // hook has a pointer into its library, or no more once a Zygisk undid it.
  const silentPage = async (hooked) => {
    const p = await openPage({ list: [ALPHA] });
    const dir = path.join(phone.dir, "proc", "1234");
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, "cmdline"), "com.android.vending\0");
    fs.writeFileSync(path.join(dir, "maps"), `00010000-00012000 r--p 00000000 fd:02 11 /system/lib64/libbinder.so
00012000-00013000 r-xp 00002000 fd:02 11 /system/lib64/libbinder.so
00013000-00014000 r--p 00000000 00:00 0
00014000-00015000 rw-p 00004000 fd:02 11 /system/lib64/libbinder.so
00020000-00022000 r-xp 00000000 fd:30 22 /data/adb/modules/play-detach/zygisk/arm64-v8a.so
`);
    const mem = Buffer.alloc(0x25000);
    mem.writeUInt32LE(hooked ? 0x20a10 : 0x12500, 0x13760);
    fs.writeFileSync(path.join(dir, "mem"), mem);
    phone.known.clear();
    phone.drop("hook"); // nothing is saved yet for the last start, some minutes ago
    await p.wait(4000);
    return p;
  };
  const silentRow = (name, f) => pageRow(name, async () => {
    try {
      return await f();
    } finally {
      fs.rmSync(path.join(phone.dir, "proc", "1234"), { recursive: true, force: true });
      phone.known.clear();
    }
  });
  await silentRow("page: logging is off and the hook was undone: the status line says that the Zygisk undid it", async () => {
    const p = await silentPage(false);
    const first = [p.$("status").dataset.state, p.$("status-text").textContent.includes("your Zygisk undid the hook")].join();
    await p.wait(8000);
    return alike(["at first", first, "error,true"], ["later", p.$("status").dataset.state, "error"]);
  });
  await silentRow("page: logging is off and the hook is in place: active", async () => {
    const p = await silentPage(true);
    const first = [p.$("status-text").textContent, p.$("status").dataset.state].join();
    await p.wait(8000);
    return alike(["at first", first, AH_OK], ["later", p.$("status").dataset.state, "ok"]);
  });

  // --- the list becomes empty while the save window is open -------------------------
  // The page offers no backup of an empty list: Back up is off then. The same holds
  // for a window that was opened before: Save here changes no file and the page says
  // that nothing is on the list. Every command is run by the real play-detach on real
  // files. What the page says is looked for in its message and in what is new in the
  // open windows, in any words that tell it.
  const TELLS = {
    en: (x) => /\bempty\b|\bnothing\b|\bno (detached )?apps?\b/i.test(x),
    ru: (x) => /пуст|ничего|нечего|(^|[^а-яё])(нет|ни одного)([^а-яё]|$)/i.test(x),
    zh: (x) => /空|没有|尚未|暂无|无应用/.test(x),
  };
  const oldBackup = (...names) => `# Play Detach backup, 2001-02-03 04:05, ${names.length} package(s)\n${names.map((n) => `${n}\n`).join("")}`;
  const KEPT = oldBackup(DELTA, GAMMA);
  // the texts a person sees in the open windows
  const windowTexts = (p) => {
    const seen = (n) => (n.hidden ? [] : n.childNodes.flatMap((c) => (c instanceof PageElement ? seen(c) : [c.textContent.trim()])));
    return ["picker", "confirm"].flatMap((id) => seen(p.$(id))).filter(Boolean);
  };
  // the files of the storage folder with what is in them, the folders as they are
  const allFiles = () => {
    const all = {};
    const walk = (dir) => fs.readdirSync(path.join(phone.dir, "storage", dir), { withFileTypes: true }).forEach((e) => {
      const name = path.join(dir, e.name);
      if (e.isDirectory()) walk(name);
      else all[name] = fs.readFileSync(path.join(phone.dir, "storage", name), "utf8");
    });
    walk("");
    return JSON.stringify(Object.entries(all).sort());
  };
  // The save window with this name typed; files: name -> text. p.told: what the page
  // said since p.listen(), each text once
  const savePage = async (files, name, o = {}) => {
    const told = new Set();
    let before = null;
    const p = await withFiles([], { ...o, each: (q) => {
      if (!before) return;
      if (q.toast()) told.add(q.toast());
      windowTexts(q).filter((x) => !before.has(x)).forEach((x) => told.add(x));
    } });
    for (const [f, text] of Object.entries(files)) fs.writeFileSync(stored(f), text);
    // what only reads the module's folder is answered as in the other rows: once for the same files
    const works = p.answers[0].give;
    p.answers[0].give = (cmd) => (/play-detach (status|list|autolog|version)$/.test(cmd) && !p.fails ? phone.run(cmd) : works(cmd));
    Object.assign(p, {
      told: () => [...told].join(" | "),
      listen: () => { told.clear(); before = new Set([...windowTexts(p), p.toast()]); },
      // a person can tap only what is there
      save: async () => { if (!p.$("picker").hidden) p.tap("picker-ok"); await p.wait(1000); },
      openSave: async (n) => { p.tap("backup"); await p.wait(1000); if (n) await p.type(n); },
    });
    await p.openSave(name);
    p.listen();
    return p;
  };
  const tells = (p, lang = "en") => (TELLS[lang](p.told()) ? "nothing is on the list" : p.told() || "no message");
  const refusal = (p, files, lang) => [["the files", allFiles(), files], ["the page says", tells(p, lang), "nothing is on the list"]];

  for (const [lang, which] of [["en", "English"], ["ru", "Russian"], ["zh", "Chinese"]]) {
    await pageRow(`page: Save backup, the list was cleared from a terminal while the window is open: the backup stays, the page says in ${which} that nothing is on the list`, async () => {
      const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt", { lang });
      const files = allFiles();
      phone.cli("clear");
      await p.save();
      return alike(...refusal(p, files, lang));
    });
  }
  await pageRow("page: Save backup, the list was cleared from a terminal and the page has seen it: the backup stays, the page says that nothing is on the list", async () => {
    const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
    const files = allFiles();
    phone.cli("clear");
    await p.wait(4000);
    await p.save();
    return alike(["Detached", p.count("n-detached"), 0], ...refusal(p, files));
  });
  await pageRow("page: Save backup, a manager without the package calls, the list was cleared from a terminal: the backup stays, the page says that nothing is on the list", async () => {
    const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt", { api: false });
    const files = allFiles();
    phone.cli("clear");
    await p.save();
    return alike(...refusal(p, files));
  });
  for (const [what, change] of [
    ["its last app was taken off from a terminal", () => { phone.cli(`remove ${ALPHA}`); phone.cli(`remove ${BETA}`); }],
    ["only comments and empty lines are left in it", () => phone.put("detach.list", `# ${ALPHA}\n\n  \r\n#${BETA}\n`)],
    ["its file is gone", () => phone.drop("detach.list")],
  ]) {
    await pageRow(`page: Save backup, the list became empty, ${what}: the backup stays, the page says that nothing is on the list`, async () => {
      const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
      const files = allFiles();
      change();
      await p.save();
      return alike(...refusal(p, files));
    });
  }
  await pageRow("page: Save backup, the list was cleared, the answers to the page's looks come late: the backup stays, the page says that nothing is on the list", async () => {
    const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
    const files = allFiles();
    const late = p.hold(/play-detach (status|list)\b/);
    await p.wait(3500); // a look is on its way
    phone.cli("clear");
    await p.save();
    late.open();
    await p.wait(1000);
    return alike(["looks that were late", late.waiting.length, 0], ...refusal(p, files));
  });
  await pageRow("page: Save backup, the list was cleared: backups of every kind and name stay, with an app on the list again each can be replaced", async () => {
    const kinds = { "My list, it's $HOME.txt": KEPT, "Телефон.txt": `${GAMMA}\r\n${DELTA}\r\n`, "play-detach-auto.txt": oldBackup(ALPHA), "one.TXT": GAMMA };
    const p = await savePage(kinds, "one.TXT");
    const bad = [];
    for (const name of Object.keys(kinds)) {
      await p.type(name);
      p.listen();
      const files = allFiles();
      phone.cli("clear");
      await p.save();
      const r = alike(...refusal(p, files));
      if (r !== true) bad.push(`${name}: ${r}`);
      if (!p.$("picker").hidden) p.tap("picker-cancel");
      phone.cli(`set ${ALPHA}`);
      await p.wait(4000);
      await p.openSave(name);
      p.listen();
      await p.save();
      const again = alike(["with one app", inFile(name), ALPHA], ["the message", p.toast(), `Saved 1 app to Internal storage/Play-Detach/${name}`]);
      if (again !== true) bad.push(`${name}: ${again}`);
      await p.openSave();
    }
    return bad.length === 0 || bad.join("; ");
  });
  await pageRow("page: Save backup in another folder, the list was cleared: the backup there and the one of the same name in the first folder stay", async () => {
    const p = await savePage({ "Phone.txt": KEPT, "Play-Detach/Old/Phone.txt": oldBackup(ALPHA) }, "Phone.txt");
    await p.go("Old");
    p.listen();
    const files = allFiles();
    phone.cli("clear");
    await p.save();
    return alike(...refusal(p, files));
  });
  await pageRow("page: Save backup, a backup got the typed name after the folder was read, then the list was cleared: it stays, the page says that nothing is on the list", async () => {
    const p = await savePage({}, "Phone.txt");
    fs.writeFileSync(stored("Phone.txt"), KEPT);
    const files = allFiles();
    phone.cli("clear");
    await p.save();
    return alike(...refusal(p, files));
  });
  for (const [when, ms] of [["", 0], [" and the page has seen it", 4000]]) {
    await pageRow(`page: Save backup under a new name, the list was cleared from a terminal${when}: as with Back up, no backup of an empty list is made, the page says that nothing is on the list`, async () => {
      const p = await savePage({ "Phone.txt": KEPT }, "Tablet.txt");
      const files = allFiles();
      phone.cli("clear");
      await p.wait(ms);
      await p.save();
      return alike(...refusal(p, files));
    });
  }

  // --- what stays: saving with apps on the list, errors, the other parts of the window ---
  const failed = (p) => [p.$("toast").classList.contains("error") && p.toast() !== "", /Saved/.test(p.told()), TELLS.en(p.told())].join();
  await pageRow("page: Save backup, the list went down to one app from a terminal: it is saved over the backup, after the warning, and under a new name", async () => {
    const seen = [];
    for (const name of ["Phone.txt", "Tablet.txt"]) {
      const p = await savePage({ "Phone.txt": KEPT }, name);
      const warned = p.warning();
      phone.cli(`remove ${BETA}`);
      await p.wait(4000);
      await p.save();
      seen.push([warned, p.toast(), inFile(name)].join());
    }
    return alike(["over a backup", seen[0], `replaced,Saved 1 app to Internal storage/Play-Detach/Phone.txt,${ALPHA}`],
      ["a new name", seen[1], `none,Saved 1 app to Internal storage/Play-Detach/Tablet.txt,${ALPHA}`]);
  });
  await pageRow("page: Save backup, the list was cleared and filled again while the window is open: the list of now is saved", async () => {
    const seen = [];
    for (const looked of [0, 4000]) {
      const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
      phone.cli("clear");
      await p.wait(looked);
      phone.cli(`set ${ALPHA} ${BETA} ${DELTA}`);
      await p.wait(4000);
      await p.save();
      seen.push([p.toast(), inFile("Phone.txt")].join());
    }
    const want = `Saved 3 apps to Internal storage/Play-Detach/Phone.txt,${listed(ALPHA, BETA, DELTA)}`;
    return alike(["before a look", seen[0], want], ["after a look", seen[1], want]);
  });
  await pageRow("page: Save backup, the list was filled again a moment ago, the page has not seen it: its apps are saved", async () => {
    const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
    phone.cli("clear");
    phone.cli(`set ${DELTA}`);
    await p.save();
    return alike(["in the file", inFile("Phone.txt"), DELTA], ["saved", /^Saved \d+ apps? to /.test(p.toast()), true]);
  });
  await pageRow("page: Save backup, the list is cleared in the moment after Save here: the backup holds the old apps or those of the list, never none", async () => {
    const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
    const works = p.answers[0].give;
    let first = true;
    p.answers[0].give = (cmd) => {
      const r = works(cmd);
      if (first) phone.cli("clear");
      first = false;
      return r;
    };
    await p.save();
    const kept = fs.readFileSync(stored("Phone.txt"), "utf8") === KEPT;
    return alike(["a command was sent", first, false], ["in the file", kept || inFile("Phone.txt"), kept || listed(ALPHA, BETA)],
      ["the message", kept ? tells(p) : p.toast(), kept ? "nothing is on the list" : "Saved 2 apps to Internal storage/Play-Detach/Phone.txt"]);
  });
  // as for the play-detach rows of a list that cannot be read: tr fails
  for (const [when, ms] of [["", 0], [", also at the page's looks", 4000]]) {
    await pageRow(`page: Save backup, the list cannot be read${when}: the error is shown, not that nothing is on the list, no file is changed`, async () => {
      const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
      const files = allFiles(), tr = path.join(phone.dir, "bin/tr");
      fs.writeFileSync(tr, "#!/bin/sh\nexit 1\n", { mode: 0o755 });
      try {
        p.fails = true; // no answer from before
        await p.wait(ms);
        p.listen();
        await p.save();
      } finally {
        fs.rmSync(tr);
      }
      return alike(["an error, saved, nothing on the list", failed(p), "true,false,false"], ["the files", allFiles(), files]);
    });
  }
  await pageRow("page: Save backup, the file cannot be written or the command is ended: the error is shown, no file is changed, the next try saves", async () => {
    const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
    const files = allFiles(), seen = [];
    phone.put("disk-full", "");
    await p.save();
    seen.push([failed(p), allFiles() === files].join());
    phone.drop("disk-full");
    await p.openSave("Phone.txt");
    p.listen();
    const works = p.answers[0].give;
    p.answers[0].give = (cmd) => (/\bbackup\b/.test(cmd) ? { errno: 137, stdout: "", stderr: "" } : works(cmd));
    await p.save();
    p.answers[0].give = works;
    seen.push([failed(p), allFiles() === files].join());
    await p.openSave("Phone.txt");
    await p.save();
    return alike(["not written", seen[0], "true,false,false,true"], ["ended", seen[1], "true,false,false,true"], ["the next try", [p.toast(), inFile("Phone.txt")].join(), `Saved 2 apps to Internal storage/Play-Detach/Phone.txt,${listed(ALPHA, BETA)}`]);
  });
  await pageRow("page: opened with an empty list, and after Re-attach all: Back up is off and opens no window, with an app on the list it is on", async () => {
    const state = (p) => { p.tap("backup"); const r = [p.$("backup").disabled, p.$("picker").hidden].join(); p.$("picker").hidden = true; return r; };
    const p = await withFiles(["Phone.txt"], { list: [] });
    const seen = [state(p)];
    phone.cli(`set ${ALPHA}`);
    await p.wait(4000);
    seen.push(state(p));
    p.tap("reattach-all");
    p.tap("confirm-yes");
    await p.wait(1000);
    seen.push(state(p));
    return alike(["Back up is off, no window", seen.join(" "), "true,true false,false true,true"], ["the backup", inFile("Phone.txt"), GAMMA]);
  });
  await pageRow("page: the save window with a list that was cleared: the automatic backup is switched off and on, its file stays", async () => {
    const p = await savePage({ "play-detach-auto.txt": KEPT }, "Phone.txt", { files: { "no-auto-backup": "" } });
    const files = allFiles(), seen = [];
    phone.cli("clear");
    await p.wait(4000);
    for (let i = 0; i < 2; i++) {
      p.tap("auto-switch");
      await p.wait(500);
      seen.push([p.toast(), p.$("auto-switch").checked, p.$("set-backup").checked, "data/no-auto-backup" in phone.files].join());
    }
    return alike(["the switch", seen.join(" / "), "Automatic backup on,true,true,false / Automatic backup off,false,false,true"], ["the files", allFiles(), files]);
  });
  await pageRow("page: the list was cleared while the window to restore is open: Restore and Add to list bring the apps of the backup, an empty backup too can be restored", async () => {
    const seen = [];
    for (const [button, file] of [["confirm-yes", "Phone.txt"], ["confirm-alt", "Phone.txt"], ["confirm-yes", "none.txt"]]) {
      const p = await withFiles([]);
      fs.writeFileSync(stored("Phone.txt"), KEPT);
      fs.writeFileSync(stored("none.txt"), oldBackup());
      p.tap("restore");
      await p.wait(1000);
      phone.cli("clear");
      await p.wait(4000);
      await p.go(file);
      p.tap(button);
      await p.wait(1000);
      seen.push([p.toast(), phone.listed()].join());
    }
    return alike(["Restore", seen[0], `Restored 2 apps from backup,${listed(DELTA, GAMMA)}`], ["Add to list", seen[1], `Added 2 apps from backup,${listed(DELTA, GAMMA)}`], ["an empty backup", seen[2], "Restored 0 apps from backup,"]);
  });
  await pageRow("page: the save window is open: each look reads only the status, once more the list when it was cleared, no command for the storage", async () => {
    const p = await savePage({ "Phone.txt": KEPT }, "Phone.txt");
    await p.wait(4000);
    const m = p.mark();
    await p.wait(12000);
    const quiet = p.since(m);
    const n = p.mark();
    phone.cli("clear");
    await p.wait(12000);
    const cleared = p.since(n);
    const status = (sent) => sent.filter((c) => /^play-detach status\b/.test(c)).length;
    return alike(["looks", status(quiet), 4], ["other commands", quiet.length - status(quiet), 0], ["looks at the cleared list", status(cleared), 4], ["readings of the list", reads(cleared), 1],
      ["for the storage", [...quiet, ...cleared].filter((c) => /\/data\/media|play-detach backup/.test(c)).length, 0]);
  });

  // --- the status when the clock is wrong or set, and after a start without a list ---
  // The report of the library has the time since the boot, the id of the boot and the
  // list it read (inode and time of its file) after the first two values: they stay the
  // same when the clock is set. The status comes from the real play-detach at each look,
  // in the folder of the rows about an update of the Play Store. The page and the command
  // go together: no row looks at a value between the two.
  const BOOT_ID = "/proc/sys/kernel/random/boot_id";
  const [thisBoot, otherBoot] = [fs.readFileSync(BOOT_ID, "utf8").trim(), "6fd5a44b-35f4-4ad4-a9b9-6b9be13e1fe9"];
  fs.mkdirSync(path.join(up, "noproc/sys/kernel/random"), { recursive: true });
  for (const f of [BOOT_ID, "/proc/uptime"]) fs.symlinkSync(f, path.join(up, "noproc", f.replace("/proc/", "")));
  const clockNow = () => Math.floor(Date.now() / 1000);
  const setBin = (name, text) => fs.writeFileSync(path.join(up, "bin", name), `#!/bin/sh\n${text}\n`, { mode: 0o755 });
  const listSaved = (sec) => fs.utimesSync(upFile("detach.list"), clockNow() + sec, clockNow() + sec);
  // one app is detached; the Play Store is closed and was never updated
  const repPhone = () => {
    for (const f of fs.readdirSync(path.join(up, "data"))) fs.rmSync(upFile(f), { recursive: true });
    fs.writeFileSync(upFile("detach.list"), `${ALPHA}\n`);
    listSaved(-10800);
    upDump(84100, upNow - 90000);
    fs.writeFileSync(upFile("store"), `code=84100 name=84100.0-21 changed=0 uid=${process.getuid()}\n`); // the processes of the test are its own
    setBin("pidof", "exit 1");
    setBin("logcat", "exit 0");
  };
  const listId = () => { const s = fs.statSync(upFile("detach.list")); return `${s.ino}.${Math.floor(s.mtimeMs / 1000)}`; };
  // the list is changed: another file is put in its place
  const listChanged = (sec) => {
    fs.writeFileSync(upFile("new"), `${ALPHA}\n`);
    fs.renameSync(upFile("new"), upFile("detach.list"));
    listSaved(sec);
  };
  // clock: seconds from now, ago: seconds since that start
  const repReport = ({ clock = 0, ago = 0, boot = thisBoot } = {}) => {
    const at = clockNow() + clock;
    const uptime = Math.floor(Number(fs.readFileSync("/proc/uptime", "utf8").split(" ")[0])) - ago;
    fs.writeFileSync(upFile("status"), `loaded=${at} packages=1 uptime=${uptime} boot_id=${boot} list=${listId()}\n`);
    fs.writeFileSync(upFile("hook"), `hook=ok api=36 at=${at}\n`);
  };
  // a page whose looks go to that phone. look(runs, before): what it shows at its next
  // look and at a later one: the line, its colour, and that of Status and settings. runs:
  // a process that stands for the Play Store starts first
  const repPage = async () => {
    const p = await openPage({ list: [ALPHA] });
    p.answer(LOOK, () => answerOf(0, upRun("status"), "")());
    await openSheet(p);
    const shown = () => [p.$("status-text").textContent, p.$("status").dataset.state, p.$("check").dataset.state].join();
    return async (runs, before = () => {}) => {
      const store = runs ? cp.spawn("sleep", ["60"], { stdio: "ignore" }) : null;
      try {
        if (store) setBin("pidof", `echo ${store.pid}`);
        before();
        await p.wait(3000);
        const first = shown();
        await p.wait(3000);
        return first === shown() ? first : `${first}, then ${shown()}`;
      } finally {
        if (store) store.kill();
        setBin("pidof", "exit 1");
      }
    };
  };
  const REP_OK = `${UP_ACTIVE},ok,ok`;
  const REP_WAITS = "1 app detached - applies when the Play Store opens,warn,warn";
  const REP_LOST = "Not working: Zygisk did not load the module in the Play Store,error,error";
  await pageRow("page: the list was saved with the clock ahead, the Play Store started since: active, also at the next looks and in Status and settings", async () => {
    const look = await repPage();
    const seen = [];
    for (const ahead of [3600, AHEAD]) {
      repPhone();
      listSaved(ahead);
      repReport();
      seen.push(await look(false));
    }
    return alike(["an hour ahead", seen[0], REP_OK], ["30 days ahead", seen[1], REP_OK]);
  });
  await pageRow("page: the clock comes to the time the list was saved at, the Play Store started before: still active", async () => {
    const look = await repPage();
    repPhone();
    listSaved(-30);
    repReport({ clock: -60, ago: 60 });
    return alike(["the page", await look(false), REP_OK]);
  });
  await pageRow("page: a list saved with the clock ahead was in use, the Play Store runs now without the module: not working", async () => {
    const look = await repPage();
    repPhone();
    listSaved(AHEAD);
    repReport({ clock: -60, ago: 60 });
    return alike(["the page", await look(true), REP_LOST]);
  });
  await pageRow("page: the list was changed in the second it was read: it applies when the Play Store opens", async () => {
    const look = await repPage();
    repPhone();
    listSaved(-60);
    const id = listId();
    repReport({ clock: -60, ago: 60 });
    listChanged(-60);
    fs.utimesSync(upFile("detach.list"), Number(id.split(".")[1]), Number(id.split(".")[1]));
    return alike(["the page", await look(false), REP_WAITS]);
  });
  await pageRow("page: the clock is put forward after the Play Store started: active, also when the Play Store was updated at a time between the two", async () => {
    const look = await repPage();
    const seen = [];
    for (const [by, updated] of [[600, false], [1577880000, true]]) {
      repPhone();
      if (updated) fs.writeFileSync(upFile("store"), `code=84100 name=84100.0-21 changed=${clockNow() - by / 2}\n`);
      seen.push(await look(true, () => repReport({ clock: -by })));
    }
    return alike(["the page", seen.join(" | "), [REP_OK, REP_OK].join(" | ")]);
  });
  await pageRow("page: a report from before a restart of the phone, its time later than the boot: not active, not working when the Play Store runs without the module", async () => {
    const look = await repPage();
    repPhone();
    repReport({ clock: 3600, boot: otherBoot });
    return alike(["closed", await look(false), REP_WAITS], ["runs", await look(true), REP_LOST]);
  });
  await pageRow("page: the root companion was gone at the last start of the Play Store, then a scan: not working, with the reason", async () => {
    const look = await repPage();
    repPhone();
    repReport({ clock: -60, ago: 60 });
    const good = await look(false);
    setBin("logcat", `printf '%19s.467  root  1234  1234 %s\\n' ${clockNow() - 60} 'I PlayDetach: active in Play Store, 1 package(s) detached, API 36' ${clockNow()} 'E PlayDetach: could not read the detach list from the companion'`);
    upRun("scan");
    const [line, ...states] = (await look(false)).split(",");
    return alike(["before", good, REP_OK], ["after", line.replace(/^(Not working: ).+/, "$1..."), "Not working: ..."], ["its state", states.join(), "error,error"]);
  });

  // what stays
  await pageRow("page: the list was changed with the clock ahead, the Play Store did not start since, runs on with the old list, or runs since it was empty: it applies when it opens", async () => {
    const look = await repPage();
    const seen = [];
    for (const [runs, ago] of [[false, 60], [true, 0], [true, 60]]) {
      repPhone();
      seen.push(await look(runs, () => {
        repReport({ clock: -ago, ago });
        listChanged(3600);
      }));
    }
    return alike(["the page", seen.join(" | "), [REP_WAITS, REP_WAITS, REP_WAITS].join(" | ")]);
  });
  await pageRow("page: a minute after its last report the Play Store runs without the module, the clock right or put forward: not working", async () => {
    const look = await repPage();
    const seen = [];
    for (const clock of [-60, -3660]) {
      repPhone();
      repReport({ clock, ago: 60 });
      seen.push(await look(true));
    }
    return alike(["the page", seen.join(" | "), [REP_LOST, REP_LOST].join(" | ")]);
  });
  await pageRow("page: a report from before a restart of the phone, its time before the boot: it applies when the Play Store opens", async () => {
    const look = await repPage();
    repPhone();
    const upSince = Number(fs.readFileSync("/proc/uptime", "utf8").split(" ")[0]);
    repReport({ clock: -Math.ceil(upSince) - 3600, boot: otherBoot });
    fs.utimesSync(upFile("detach.list"), 1700000000, 1700000000);
    return alike(["the page", await look(false), REP_WAITS]);
  });
  await pageRow("page: the Play Store was updated after its last report, the clock right or put forward: updated, active after the next start", async () => {
    const look = await repPage();
    const seen = [];
    for (const clock of [-60, -3660]) {
      repPhone();
      repReport({ clock, ago: 60 });
      fs.writeFileSync(upFile("store"), `code=84100 name=84100.0-21 changed=${clockNow() - 20}\n`);
      seen.push(await look(false));
      repReport();
      seen.push(await look(false));
    }
    return alike(["the page", seen.join(" | "), [`${UP_WAITS},warn,warn`, REP_OK, `${UP_WAITS},warn,warn`, REP_OK].join(" | ")]);
  });

  // --- an adopted SD card goes and comes back, an app is installed again -------------
  // MOVIE is detached, NOTES is not, both are on the card
  const [MOVIE, NOTES] = ["com.example.movie", "com.example.notes"].map((pkg) => ({ ...plus(pkg), by: "com.android.vending", card: true }));
  const CARD_IN = [...PAGE_APPS, MOVIE, NOTES];
  const CARD_OUT = CARD_IN.map((a) => (a.card ? { ...a, gone: true } : a));
  const NAMES = CARD_IN.filter((a) => !a.system).map((a) => `${a.pkg}\n`).sort().join("");
  const card = (p) => {
    const user = [p.ghost(MOVIE.pkg), p.sw(MOVIE.pkg), p.sw(NOTES.pkg)].join();
    p.tab("detached");
    const all = [user, p.note() || "no note"].join();
    p.tab("user");
    return all;
  };
  for (const [who, api] of [["", true], [", a manager without the package calls", false]]) {
    await pageRow(`page: an SD card comes back while the page is open${who}: its apps are shown as installed, Remove is not offered`, async () => {
      const p = await openPage({ api, apps: CARD_OUT, list: [ALPHA, MOVIE.pkg], files: { ...AUTO, "seen.list": NAMES } });
      p.setApps(CARD_OUT);
      await p.wait(7000);
      const away = card(p);
      p.setApps(CARD_IN);
      await p.wait(7000);
      return alike(["while it is away", away, "true,on,no row,1 app on the list is not installed."], ["when it is back", card(p), "false,on,off,no note"], ["on the list", phone.listed(), listed(ALPHA, MOVIE.pkg)]);
    });
  }
  await pageRow("page: an SD card goes away while the page is open: its detached app is marked, the other one goes away", async () => {
    const p = await openPage({ apps: CARD_IN, list: [MOVIE.pkg] });
    p.setApps(CARD_IN);
    await p.wait(7000);
    const there = card(p);
    p.setApps(CARD_OUT);
    await p.wait(7000);
    return alike(["while it is there", there, "false,on,off,no note"], ["when it is away", card(p), "true,on,no row,1 app on the list is not installed."], ["on the list", phone.listed(), MOVIE.pkg]);
  });
  await pageRow("page: an app of the Play Store removed and installed again from a file between two scans: it is Sideloaded and its switch is on", async () => {
    const p = await openPage({ list: [ALPHA], files: AUTO });
    p.setApps(PAGE_APPS);
    await p.wait(7000);
    const before = [badge(p, BETA), p.sw(BETA)].join();
    p.setApps([...without(BETA), { pkg: BETA, label: "Beta", by: "com.google.android.packageinstaller", id: 10950 }]);
    await p.wait(7000);
    return alike(["before", before, "Beta,off"], ["then", [badge(p, BETA), p.sw(BETA)].join(), "BetaSideloaded,on"], ["on the list", phone.listed(), listed(ALPHA, BETA)]);
  });
  for (const [what, o] of [["", {}], [", apps in two profiles", { profile: "running", apps: PAGE_APPS.map((a) => ({ ...a, work: !a.system })) }], [", an SD card is away", { apps: CARD_OUT, files: { ...AUTO, "seen.list": NAMES } }]]) {
    await pageRow(`page: the seen apps of an older version${what}: the first scan changes nothing on the page, after a second one pm is not asked and no row is drawn again`, async () => {
      const p = await openPage({ list: [ALPHA], files: AUTO, ...o });
      const look = () => [p.names(), states(p), p.note(), phone.listed()].join();
      const first = look(), m = p.mark();
      p.setApps(o.apps || PAGE_APPS);
      await p.wait(10000);
      const then = look(), calls = pmCalls(p, m).length, rows = p.rows(), n = p.mark();
      p.setApps(o.apps || PAGE_APPS);
      await p.wait(10000);
      return alike(["after the first scan", then, first], ["calls of pm", calls <= 1 || calls, true], ["after the second", look(), first], ["calls of pm then", pmCalls(p, n).length, 0], ["the rows stay", kept(rows, p.rows()), true]);
    });
  }
}

main().then(
  () => process.exit(fails ? 1 : 0),
  (e) => {
    console.log(`FAIL webui test: ${e.message}`);
    process.exit(1);
  }
);
