// Host test of a whole start of the library in src/zygisk/main.cpp, called by
// tests/fork.sh. The real main.cpp is built as a shared library with small
// stand-ins of the Android headers; only its fixed folders point into the
// scratch folder. This file is built twice:
//   with -DBINDER  libbinder.so, whose calls go through a slot, as through its GOT
//   without        native_hook, the side of the Zygisk: it loads the library in a
//                  new process, starts it as an app, and closes it when it asked
//                  for that
// How the hooks are placed is taken from the sources: ReZygisk
// (api_plt_hook_commit_v4, plti_add_hook) and LSPlt in Magisk and NeoZygisk
// (CommitHook) place every waiting hook of all modules and then answer for all
// of them at once, so false can come although the hook of this module is in its
// place. For a call that the library does not have, ReZygisk and the LSPlt of
// NeoZygisk answer false, the one of Magisk true; all of them leave the pointer
// to the original call as it was.
//
//   native_hook rows <libbinder.so> <library> <data folder> <log file>
//       prints "ok <name>" / "FAIL <name>"
//   native_hook start <libbinder.so> <library> <data folder> <log file> <clean|other|missing|both|refused|closed>
//       one start with the list that is there; its last line is "works",
//       "unloaded" or "broken". refused, closed: the root companion is gone.
//       PD_TEST_CLOCK: seconds the clock is ahead in it (less than 0: behind),
//       PD_TEST_SLEPT: seconds the phone slept since it was booted

#include <stddef.h>
#include <stdint.h>

struct Parcel {  // the members android::Parcel starts with
    int32_t error;
    uint8_t* data;
    size_t size;
};
struct Seen {  // what arrives at the real transact
    int calls;
    void* self;
    int32_t handle;
    uint32_t code;
    void* data;
    void* reply;
    uint32_t flags;
};
using Transact = int (*)(void*, int32_t, uint32_t, void*, void*, uint32_t);

#ifdef BINDER

extern "C" {
Seen seen;
int real_transact(void* self, int32_t handle, uint32_t code, void* data, void* reply, uint32_t flags) {
    seen = {seen.calls + 1, self, handle, code, data, reply, flags};
    return -77;
}
Transact transact_slot = real_transact;
int binder_call(void* self, int32_t handle, uint32_t code, void* data, void* reply, uint32_t flags) {
    return transact_slot(self, handle, code, data, reply, flags);
}
}

#else

#include <android/log.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <string>
#include <vector>

#include "zygisk.hpp"

using std::string;
using namespace zygisk;

static const char kTransact[] = "_ZN7android14IPCThreadState8transactEijRKNS_6ParcelEPS1_j";
static const char kFailed[] = "E PlayDetach: PLT hook on IPCThreadState::transact failed";
static constexpr uint32_t kCode = 91;  // TRANSACTION_getApplicationEnabledSetting

static string g_binder, g_library, g_data, g_log;
static bool g_closes;  // dlclose removes a library here (in musl it never does)

// How one process starts
enum Commit { REZYGISK, LSPLT, NONE };
enum Others { NO_OTHER = 0, FAILS = 1, SAME_CALL = 2 };  // waiting hooks of other modules
struct Start {
    const char* name = "com.android.vending";
    int api = 36;
    int others = NO_OTHER;
    bool hasCall = true;  // libbinder.so has the call that is hooked
    Commit commit = REZYGISK;
    bool mapped = true;                // libbinder.so is loaded
    int jni = JNI_FINE;                // jni.h
    const char* companion = "answers";  // refused | closed
    int uid = 0;                       // added to the uid of the Play Store
    bool server = false;               // the system server
};

// What came of it; written while it runs, so it is there after a crash too
struct Result {
    bool started, asked, gone, placed, ended;
    bool early;  // placed, or asked to be closed, before the process became the app
    int blanked, intact, passed, otherCalls;
};

static const char* const kListed[] = {"com.example.app", "com.example.other", "com.example.two"};
static const char* const kNotListed[] = {"com.example.free", "com.example.ap", "com.example.apps"};

// ---------------------------------------------------------------------------
// The clocks, for the library too. CLOCK_MONOTONIC stands still while a phone
// sleeps, CLOCK_BOOTTIME and /proc/uptime go on
// ---------------------------------------------------------------------------

#ifndef __THROW
#define __THROW
#endif
static long seconds(const char* name) {
    const char* s = getenv(name);
    return s ? atol(s) : 0;
}
extern "C" int clock_gettime(clockid_t id, struct timespec* t) __THROW {
    if (syscall(SYS_clock_gettime, id, t) != 0) return -1;
    if (id == CLOCK_REALTIME || id == CLOCK_REALTIME_COARSE) t->tv_sec += seconds("PD_TEST_CLOCK");
    if (id == CLOCK_MONOTONIC || id == CLOCK_MONOTONIC_RAW || id == CLOCK_MONOTONIC_COARSE) t->tv_sec -= seconds("PD_TEST_SLEPT");
    return 0;
}
extern "C" time_t time(time_t* t) __THROW {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    if (t) *t = now.tv_sec;
    return now.tv_sec;
}

// ---------------------------------------------------------------------------
// The Android log: one line as logcat -v epoch -v uid prints it
// ---------------------------------------------------------------------------

static int g_api;
extern "C" int android_get_device_api_level() { return g_api; }
extern "C" int __android_log_print(int prio, const char* tag, const char* fmt, ...) {
    char text[512], line[640];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(text, sizeof(text), fmt, ap);
    va_end(ap);
    static const char levels[] = "??VDIWEF";
    int n = snprintf(line, sizeof(line), "%lld.100  root  1234  1234 %c %s: %s\n", static_cast<long long>(time(nullptr)),
                     prio >= 0 && prio < 8 ? levels[prio] : '?', tag, text);
    int fd = open(g_log.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return -1;
    ssize_t w = write(fd, line, static_cast<size_t>(n));
    close(fd);
    return w == n ? 1 : -1;
}

// ---------------------------------------------------------------------------
// The API of the Zygisk
// ---------------------------------------------------------------------------

struct Waiting {
    string symbol;
    void* fn;
    void** backup;
    bool broken;  // its place cannot be written
};
static const Start* g_start;
static Result* g_result;
static std::vector<Waiting> g_waiting;
static internal::module_abi* g_module;
static void* g_lib;
static void** g_slot;
static void* g_hook;

static bool apiRegisterModule(internal::api_table*, internal::module_abi* m) {
    g_module = m;
    return true;
}
static void apiRegister(dev_t, ino_t inode, const char* symbol, void* fn, void** backup) {
    if (inode == 0 || !symbol || !fn) return;
    if (!strcmp(symbol, kTransact)) g_hook = fn;
    g_waiting.push_back({symbol, fn, backup, false});
}
static bool apiCommit() {
    bool good = true;
    for (const Waiting& w : g_waiting) {
        if (w.broken) {
            good = false;
        } else if (w.symbol != kTransact || !g_start->hasCall) {
            if (g_start->commit == REZYGISK) good = false;
        } else if (*g_slot != w.fn) {
            if (w.backup) *w.backup = *g_slot;
            *g_slot = w.fn;
        }
    }
    g_waiting.clear();
    return good;
}
static void apiSetOption(void*, Option o) {
    if (o == DLCLOSE_MODULE_LIBRARY) g_result->asked = true;
}
static int apiConnect(void*) {
    int sv[2];
    if (!strcmp(g_start->companion, "refused") || socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return -1;
    if (strcmp(g_start->companion, "closed") != 0 && fork() == 0) {
        close(sv[0]);
        reinterpret_cast<void (*)(int)>(dlsym(g_lib, "zygisk_companion_entry"))(sv[1]);
        _exit(0);
    }
    close(sv[1]);
    return sv[0];
}

// The hook of another module on the same call
static Transact g_otherOrig;
static int otherHook(void* self, int32_t handle, uint32_t code, void* data, void* reply, uint32_t flags) {
    g_result->otherCalls++;
    return g_otherOrig(self, handle, code, data, reply, flags);
}

// ---------------------------------------------------------------------------
// One process
// ---------------------------------------------------------------------------

// A call of the Play Store to the PackageManager. Counts it as passed when it
// arrives whole and its answer comes back; true when the name was blanked
static bool call(uint32_t code, const char* package) {
    auto binder = reinterpret_cast<Transact>(dlsym(RTLD_DEFAULT, "binder_call"));
    auto* seen = static_cast<Seen*>(dlsym(RTLD_DEFAULT, "seen"));
    std::vector<uint8_t> d;
    auto u32 = [&](uint32_t x) {
        uint8_t b[4];
        memcpy(b, &x, 4);
        d.insert(d.end(), b, b + 4);
    };
    auto str = [&](const char* s) {
        size_t n = strlen(s);
        u32(static_cast<uint32_t>(n));
        for (size_t i = 0; i <= n; i++) {
            d.push_back(static_cast<uint8_t>(s[i]));
            d.push_back(0);
        }
        while (d.size() % 4) d.push_back(0);
    };
    u32(0);
    u32(0xffffffff);
    if (g_api >= 30) u32(0x53595354);  // 'SYST'
    str("android.content.pm.IPackageManager");
    size_t at = d.size() + 4;
    str(package);
    u32(0);
    std::vector<uint8_t> before = d;
    Parcel p{0, d.data(), d.size()};
    int self = 0, reply = 0, calls = seen->calls;
    int answer = binder(&self, 5, code, &p, &reply, 16);
    bool blank = d[at] == 0 && d[at + 1] == 0;
    if (blank) memcpy(&d[at], &before[at], 2);
    if (answer == -77 && seen->calls == calls + 1 && seen->self == &self && seen->handle == 5 && seen->code == code &&
        seen->data == &p && seen->reply == &reply && seen->flags == 16 && d == before)
        g_result->passed++;
    return blank;
}

// The hook of the library is in place
static bool inPlace() {
    return g_slot && g_hook && (*g_slot == g_hook || (*g_slot == reinterpret_cast<void*>(otherHook) &&
                                                      reinterpret_cast<void*>(g_otherOrig) == g_hook));
}

static void process(const Start& s, Result* r, int gate) {
    g_start = &s;
    g_result = r;
    g_api = s.api;
    rlimit none{0, 0};
    setrlimit(RLIMIT_CORE, &none);
    alarm(20);
    signal(SIGPIPE, SIG_IGN);  // the runtime blocks it in every app
    if (s.mapped) {
        void* b = dlopen(g_binder.c_str(), RTLD_NOW | RTLD_GLOBAL);
        if (!b) _exit(3);
        g_slot = static_cast<void**>(dlsym(b, "transact_slot"));
    }
    g_lib = dlopen(g_library.c_str(), RTLD_NOW);
    if (!g_lib) {
        printf("    %s\n", dlerror());
        fflush(stdout);
        _exit(3);
    }
    if (s.others & FAILS) g_waiting.push_back({"another_call", reinterpret_cast<void*>(otherHook), nullptr, true});
    if (s.others & SAME_CALL)
        g_waiting.push_back({kTransact, reinterpret_cast<void*>(otherHook), reinterpret_cast<void**>(&g_otherOrig), false});

    internal::api_table api{};
    api.registerModule = apiRegisterModule;
    api.pltHookRegister = apiRegister;
    if (s.commit != NONE) api.pltHookCommit = apiCommit;
    api.connectCompanion = apiConnect;
    api.setOption = apiSetOption;
    JNIEnv env{};
    env.mode = s.jni;
    env.code = static_cast<jint>(kCode);
    reinterpret_cast<void (*)(internal::api_table*, JNIEnv*)>(dlsym(g_lib, "zygisk_module_entry"))(&api, &env);
    if (!g_module) _exit(3);
    if (gate >= 0) {  // wait until the other process is as far as this one
        char c;
        if (read(gate, &c, 1) < 0) _exit(3);
    }
    r->started = true;

    jint uid = static_cast<jint>(getuid()) + s.uid;
    jstring name = reinterpret_cast<jstring>(const_cast<char*>(s.name));
    void* args[17] = {};  // both kinds of arguments are references: pointers in a row
    args[0] = &uid;
    if (s.server) {
        g_module->preServerSpecialize(g_module->impl, reinterpret_cast<ServerSpecializeArgs*>(args));
        g_module->postServerSpecialize(g_module->impl, reinterpret_cast<ServerSpecializeArgs*>(args));
    } else {
        args[7] = &name;
        g_module->preAppSpecialize(g_module->impl, reinterpret_cast<AppSpecializeArgs*>(args));
        r->early = r->asked || inPlace();
        g_module->postAppSpecialize(g_module->impl, reinterpret_cast<AppSpecializeArgs*>(args));
    }
    while (wait(nullptr) > 0) {
    }
    r->placed = inPlace();
    if (r->asked) {
        dlclose(g_lib);
        r->gone = !g_closes || !dlopen(g_library.c_str(), RTLD_NOW | RTLD_NOLOAD);
    }
    if (s.mapped) {
        for (int round = 0; round < 2; round++) {
            for (const char* p : kListed) r->blanked += call(kCode, p);
            for (const char* p : kNotListed) r->intact += !call(kCode, p);
            r->intact += !call(kCode + 1, kListed[0]);  // another call with a detached app
        }
    }
    r->ended = true;
    _exit(0);
}

static constexpr int kCalls = 14;

// Runs the starts at the same moment, each in its own process
static std::vector<Result> run(const std::vector<Start>& starts) {
    size_t bytes = starts.size() * sizeof(Result);
    auto* shared =
        static_cast<Result*>(mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0));
    if (shared == MAP_FAILED) exit(2);
    int gate[2];
    if (pipe(gate) != 0) exit(2);
    fflush(stdout);
    std::vector<pid_t> pids;
    for (size_t i = 0; i < starts.size(); i++) {
        pid_t p = fork();
        if (p < 0) exit(2);
        if (p == 0) {
            close(gate[1]);
            process(starts[i], &shared[i], gate[0]);
        }
        pids.push_back(p);
    }
    close(gate[0]);
    if (starts.size() > 1) usleep(50000);  // they all wait at the gate; nothing depends on it
    close(gate[1]);
    for (pid_t p : pids) {
        int st = 0;
        waitpid(p, &st, 0);
        if (WIFSIGNALED(st)) printf("    a process ended with signal %d\n", WTERMSIG(st));
    }
    std::vector<Result> r(shared, shared + starts.size());
    munmap(shared, bytes);
    return r;
}
static Result run(const Start& s) { return run(std::vector<Start>{s})[0]; }

// The library stays, its hook is in place and does its work
static bool stays(const Result& r) { return r.started && !r.asked && r.placed; }
static bool passes(const Result& r) { return r.ended && r.passed == kCalls; }
static bool detaches(const Result& r) { return r.ended && r.blanked == 6 && r.intact == 8; }
static bool works(const Result& r) { return stays(r) && passes(r) && detaches(r); }
// The library is gone, no hook of it is left and the calls go on as they are
static bool unloaded(const Result& r) { return r.started && r.asked && r.gone && !r.placed && passes(r) && r.blanked == 0; }

// ---------------------------------------------------------------------------
// Rows
// ---------------------------------------------------------------------------

static int fails = 0;
static void check(const string& name, bool good) {
    printf("%s %s\n", good ? "ok" : "FAIL", name.c_str());
    if (!good) fails++;
}

static void writeList(const string& text) {
    FILE* f = fopen((g_data + "/detach.list").c_str(), "w");
    if (!f) exit(2);
    fwrite(text.data(), 1, text.size(), f);
    fclose(f);
}
static string readFile(const string& path) {
    string t;
    if (FILE* f = fopen(path.c_str(), "r")) {
        char b[4096];
        size_t n;
        while ((n = fread(b, 1, sizeof(b), f)) > 0) t.append(b, n);
        fclose(f);
    }
    return t;
}
// The log since the last call, each line from its level on
static std::vector<string> takeLog() {
    std::vector<string> lines;
    string t = readFile(g_log);
    unlink(g_log.c_str());
    for (size_t at = 0, end; (end = t.find('\n', at)) != string::npos; at = end + 1) {
        string l = t.substr(at, end - at);
        size_t tag = l.find(" PlayDetach: ");
        lines.push_back(tag == string::npos || tag == 0 ? l : l.substr(tag - 1));
    }
    return lines;
}
static string active(int packages, int api) {
    return "I PlayDetach: active in Play Store, " + std::to_string(packages) + " package(s) detached, API " +
           std::to_string(api);
}
// The log says that the module is active, as often as it started, and no
// failure: the command takes the last line that names a step, the WebUI the
// last line of all, so nothing may follow
static bool saysActive(const std::vector<string>& log, int packages, int api, int times = 1) {
    string last;
    int found = 0;
    for (const string& l : log) {
        if (l == kFailed) return false;
        if (l == active(packages, api)) found++;
        last = l;
    }
    return found == times && last == active(packages, api);
}
// The log says that the hook failed, and nowhere that the module is active
static bool saysFailed(const std::vector<string>& log) {
    string last;
    for (const string& l : log) {
        if (l.find("active in Play Store") != string::npos) return false;
        if (l[0] == 'E') last = l;
    }
    return last == kFailed;
}
static bool saysOnly(const std::vector<string>& log, const string& line) { return log.size() == 1 && log[0] == line; }

static int rows() {
    const string list = "com.example.app\ncom.example.other\ncom.example.two\n";
    writeList(list);
    takeLog();

    // --- the hook is in place, but the commit answers false ---

    for (Commit c : {REZYGISK, LSPLT}) {
        string n = c == REZYGISK ? "another module's waiting hook fails (ReZygisk)" : "another module's waiting hook fails (LSPlt)";
        Start s;
        s.others = FAILS;
        s.commit = c;
        Result r = run(s);
        check(n + ": the library stays loaded", stays(r));
        check(n + ": the calls of the Play Store go on", passes(r));
        check(n + ": the detached apps are hidden, others are not", stays(r) && detaches(r));
        check(n + ": the log says active, as without it", saysActive(takeLog(), 3, 36));
    }
    {
        Start s;
        s.others = FAILS | SAME_CALL;
        Result r = run(s);
        check("another module's hook fails, one more is on the same call: both that are in place work",
              works(r) && r.otherCalls == kCalls && saysActive(takeLog(), 3, 36));
    }
    {
        Start s;
        s.others = FAILS;
        s.name = "com.android.vending:background";
        check("another module's waiting hook fails in a background process of the Play Store: the module works",
              works(run(s)) && saysActive(takeLog(), 3, 36));
    }
    for (int api : {29, 30, 37}) {
        Start s;
        s.others = FAILS;
        s.api = api;
        check("another module's waiting hook fails, API " + std::to_string(api) + ": the module works",
              works(run(s)) && saysActive(takeLog(), 3, api));
    }
    {
        Start s;
        s.others = FAILS;
        Start b = s;
        b.name = "com.android.vending:background";
        auto r = run(std::vector<Start>{s, b});
        check("another module's waiting hook fails in two processes at the same moment: the module works in both",
              works(r[0]) && works(r[1]) && saysActive(takeLog(), 3, 36, 2));
    }
    {
        // the two starts end differently: each one goes its own way
        Start s, m;
        s.others = m.others = FAILS;
        m.hasCall = false;
        auto r = run(std::vector<Start>{s, m});
        takeLog();
        check("two processes at the same moment, the hook is in place in one of them: it works there, the other one unloads",
              works(r[0]) && unloaded(r[1]));
    }

    // --- what stays: a start without an error ---

    for (int api : {29, 30, 31, 36, 37}) {
        Start s;
        s.api = api;
        check("a start without an error, API " + std::to_string(api) + ": the module works, the log says active",
              works(run(s)) && saysOnly(takeLog(), active(3, api)));
    }
    {
        Start s;
        s.commit = LSPLT;
        s.others = SAME_CALL;
        Result r = run(s);
        check("another module's hook on the same call, no error: both work",
              works(r) && r.otherCalls == kCalls && saysOnly(takeLog(), active(3, 36)));
    }

    // Once the process is the app, some Zygisks cannot find the library to hook
    // and the companion cannot be reached
    {
        Result r = run(Start{});
        check("the hook is in place before the process becomes the app", works(r) && r.early);
        Start s;
        s.name = "com.google.android.gms";
        r = run(s);
        check("another process: the library asks to be unloaded before the process becomes the app", unloaded(r) && r.early);
        takeLog();
    }

    // --- what stays: the hook is not in place ---

    struct {
        const char* name;
        Commit commit;
        int others;
    } const missing[] = {
        {"the hook is not placed, the commit answers false", REZYGISK, NO_OTHER},
        {"the hook is not placed, the commit answers true", LSPLT, NO_OTHER},
        {"the hook is not placed and another module's fails too (ReZygisk)", REZYGISK, FAILS},
        {"the hook is not placed and another module's fails too (LSPlt)", LSPLT, FAILS},
        {"the Zygisk offers no commit", NONE, NO_OTHER},
    };
    for (const auto& m : missing) {
        Start s;
        s.hasCall = m.commit == NONE;
        s.commit = m.commit;
        s.others = m.others;
        Result r = run(s);
        check(string(m.name) + ": the library is unloaded, the log says that the hook failed",
              unloaded(r) && saysFailed(takeLog()));
    }

    // --- what stays: a step before the hook fails. A failed hook of another
    // module waits meanwhile: it changes nothing

    auto step = [](const char* name, Start s, const char* line) {
        s.others = FAILS;
        Result r = run(s);
        bool gone = s.mapped ? unloaded(r) : r.ended && r.asked && r.gone;
        auto log = takeLog();
        check(string(name) + ": the library is unloaded, " + (line ? "the log names the step" : "nothing in the log"),
              gone && (line ? saysOnly(log, string("E PlayDetach: ") + line) : log.empty()));
    };
    Start s;
    s.api = 28;
    step("API 28", s, "unsupported Android API level 28");
    s = {};
    s.jni = JNI_NO_CLASS;
    step("the class of the PackageManager is missing", s, "class IPackageManager$Stub not found");
    s = {};
    s.jni = JNI_NO_FIELD;
    step("the number of the call is missing", s, "field TRANSACTION_getApplicationEnabledSetting not found");
    s = {};
    s.jni = JNI_ZERO;
    step("the number of the call is zero", s, nullptr);
    s = {};
    s.mapped = false;
    step("libbinder.so is not there", s, "libbinder.so is not mapped");
    s = {};
    s.companion = "refused";
    step("no connection to the companion", s, "connectCompanion failed");
    s = {};
    s.companion = "closed";
    step("the companion ends without an answer", s, "could not read the detach list from the companion");

    // --- what stays: other processes ---

    const string status = g_data + "/status";
    unlink(status.c_str());
    for (const char* name : {"com.google.android.gms", "com.android.vending2", "com.android.vendin", ""}) {
        s = {};
        s.name = name;
        step(*name ? (string("the process ") + name).c_str() : "a process with an empty name", s, nullptr);
    }
    s = {};
    s.name = nullptr;
    step("a process without a name", s, nullptr);
    s = {};
    s.server = true;
    step("the system server", s, nullptr);
    s = {};
    s.uid = 1;
    step("another app with the name of the Play Store", s, nullptr);
    check("other processes: no start of the Play Store is reported", access(status.c_str(), F_OK) != 0);

    // --- what stays: the list ---

    unlink((g_data + "/detach.list").c_str());
    step("no list", {}, nullptr);
    writeList("");
    step("an empty list", {}, nullptr);
    writeList("# com.example.app\n\n");
    step("a list with a comment only", {}, nullptr);
    writeList("com.example.app\n");
    {
        Result r = run(Start{});
        check("a list with one app: only this one is hidden",
              stays(r) && passes(r) && r.blanked == 2 && r.intact == 8 && saysOnly(takeLog(), active(1, 36)));
    }
    const size_t most = 64 * 1024;
    string big = "#" + string(most - list.size() - 2, 'x') + "\n" + list;
    writeList(big);
    check("a list of the largest size: the module works",
          big.size() == most && works(run(Start{})) && saysOnly(takeLog(), active(3, 36)));
    writeList("#" + big);
    step("a list one byte larger", {}, "detach list too big (65537 bytes, max 65536), nothing detached");
    writeList(list);
    return fails ? 1 : 0;
}

int main(int argc, char** argv) {
    if (argc < 6) return 2;
    g_binder = argv[2];
    g_library = argv[3];
    g_data = argv[4];
    g_log = argv[5];
    if (void* b = dlopen(g_binder.c_str(), RTLD_NOW)) {
        dlclose(b);
        g_closes = !dlopen(g_binder.c_str(), RTLD_NOW | RTLD_NOLOAD);
    }
    if (!strcmp(argv[1], "rows")) return rows();
    if (argc != 7) return 2;
    string how = argv[6];
    Start s;
    if (how == "other" || how == "both") s.others = FAILS;
    if (how == "missing" || how == "both") s.hasCall = false;
    if (how == "refused" || how == "closed") s.companion = how == "refused" ? "refused" : "closed";
    Result r = run(s);
    puts(works(r) ? "works" : unloaded(r) ? "unloaded" : "broken");
    return 0;
}

#endif
