// Host test of writeStatus() in src/zygisk/main.cpp, called by tests/run.sh.
// tests/run.sh copies writeAll() and writeStatus() out of the real main.cpp
// into status_functions.inc (no Android headers needed) and builds this file
// with the host compiler: native_status <scratch folder>
// The status file is "status" in that folder. Prints "ok <name>" / "FAIL <name>".

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <limits>
#include <type_traits>

namespace {
constexpr char kStatusPath[] = "status";
#include "status_functions.inc"
}  // namespace

static int fails = 0;

static void check(const char* name, bool good) {
    printf("%s %s\n", good ? "ok" : "FAIL", name);
    if (!good) fails++;
}

// No status.tmp.<tid> file left in the folder
static bool noTmp() {
    DIR* d = opendir(".");
    if (!d) return false;
    bool clean = true;
    while (struct dirent* e = readdir(d)) {
        if (strncmp(e->d_name, "status.tmp.", 11) == 0) clean = false;
    }
    closedir(d);
    return clean;
}

// "status" is one whole line: "loaded=<digits> packages=<count>", and after a
// space the fields that may follow
static bool statusIs(int count) {
    char buf[512] = {0}, want[32];
    int fd = open("status", O_RDONLY);
    if (fd < 0) return false;
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0 || strlen(buf) != static_cast<size_t>(n) || strchr(buf, '\n') != buf + n - 1) return false;
    if (strncmp(buf, "loaded=", 7) != 0) return false;
    const char* p = buf + 7;
    while (isdigit(static_cast<unsigned char>(*p))) p++;
    size_t w = static_cast<size_t>(snprintf(want, sizeof(want), " packages=%d", count));
    return p > buf + 7 && strncmp(p, want, w) == 0 && (p[w] == ' ' || p[w] == '\n');
}

// Calls writeStatus with the number of packages (its first size_t) and, for
// all it may take besides about the list, the longest values there are
template <class T>
static T longest(bool* counted, size_t count) {
    using V = std::remove_cv_t<std::remove_pointer_t<std::remove_reference_t<T>>>;
    static V v{};
    if constexpr (std::is_same_v<V, struct stat>) {
        v.st_ino = std::numeric_limits<decltype(v.st_ino)>::max();
        v.st_mtime = 253402300799;  // the year 9999
        v.st_size = 65536;
    } else if constexpr (std::is_integral_v<V>) {
        bool first = std::is_same_v<V, size_t> && !*counted;
        v = first ? static_cast<V>(count) : std::numeric_limits<V>::max();
        if (first) *counted = true;
    }
    if constexpr (std::is_same_v<T, const char*>) return "18446744073709551615.253402300799";
    else if constexpr (std::is_pointer_v<T>) return &v;
    else return static_cast<T>(v);
}
template <class R, class... A>
static void report(R (*write)(A...), size_t count) {
    bool counted = false;
    struct Call {
        Call(R (*f)(A...), A... a) { f(a...); }
    };
    Call{write, longest<A>(&counted, count)...};  // in this order
}

int main(int argc, char** argv) {
    if (argc != 2 || chdir(argv[1]) != 0) return 2;

    report(writeStatus, 3);
    check("status written", statusIs(3));
    check("status written: no temporary file left", noTmp());

    // The rename fails: "status" is a folder with a file in it
    unlink("status");
    mkdir("status", 0700);
    close(open("status/x", O_WRONLY | O_CREAT, 0600));
    report(writeStatus, 4);
    struct stat st;
    check("rename failed: no temporary file left", noTmp());
    check("rename failed: folder untouched", stat("status/x", &st) == 0);
    unlink("status/x");
    rmdir("status");

    // The write fails: a file size limit of 0 (SIGXFSZ ignored) fails every write
    report(writeStatus, 5);
    signal(SIGXFSZ, SIG_IGN);
    struct rlimit old, zero;
    getrlimit(RLIMIT_FSIZE, &old);
    zero = old;
    zero.rlim_cur = 0;
    setrlimit(RLIMIT_FSIZE, &zero);
    report(writeStatus, 6);
    setrlimit(RLIMIT_FSIZE, &old);
    check("write failed: no temporary file left", noTmp());
    check("write failed: old status kept", statusIs(5));
    unlink("status");
    return fails ? 1 : 0;
}
