// Host test of the companion in src/zygisk/main.cpp, called by tests/run.sh.
// tests/run.sh copies readAll, writeAll, countEntries, writeStatus, the uid
// check and companionHandler out of the real main.cpp into
// companion_functions.inc (no Android headers needed) and builds this file
// with the host compiler: native_companion <scratch folder>
// In that folder: "list" stands for detach.list, "status" for the status
// file, "store" for the Play Store's data folder (owned by the test's uid).
// A process sends its uid and reads the answer over a socket pair.
// Prints "ok <name>" / "FAIL <name>".

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <string>

#define LOGE(...) fprintf(stderr, __VA_ARGS__)

namespace {
constexpr char kListPath[] = "list";
constexpr char kStatusPath[] = "status";
constexpr char kStoreData[] = "store";
constexpr size_t kMaxListBytes = 64 * 1024;
#include "companion_functions.inc"
}  // namespace

static int fails = 0;

static void check(const char* name, bool good) {
    printf("%s %s\n", good ? "ok" : "FAIL", name);
    if (!good) fails++;
}

// One companion call from a process with this uid: the list it was sent
// ("" for size 0, "?" when the answer could not be read)
static std::string ask(uint32_t uid) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return "?";
    std::string got = "?";
    uint32_t size = 0;
    if (write(sv[0], &uid, sizeof(uid)) == static_cast<ssize_t>(sizeof(uid))) {
        companionHandler(sv[1]);
        close(sv[1]);
        if (read(sv[0], &size, sizeof(size)) == static_cast<ssize_t>(sizeof(size)) && size <= kMaxListBytes) {
            std::string buf(size, '\0');
            size_t have = 0;
            while (have < size) {
                ssize_t n = read(sv[0], &buf[have], size - have);
                if (n <= 0) break;
                have += static_cast<size_t>(n);
            }
            if (have == size) got = buf;
        }
    } else {
        close(sv[1]);
    }
    close(sv[0]);
    return got;
}

static bool statusThere() {
    struct stat st;
    return stat(kStatusPath, &st) == 0;
}

static bool saveList(const char* path, const std::string& text, time_t when) {
    FILE* f = fopen(path, "w");
    if (!f) return false;
    bool good = fputs(text.c_str(), f) >= 0;
    good = fclose(f) == 0 && good;
    struct timespec t[2] = {{when, 0}, {when, 0}};
    return utimensat(AT_FDCWD, path, t, 0) == 0 && good;
}

// The list is changed after the process got its size and before it takes the
// rest: more than the socket holds, so the companion is still sending then.
// True when the process got the old list and the report names that one
static bool changedWhileSent(uint32_t uid) {
    std::string old;
    while (old.size() < 60000) old += "com.example.app" + std::to_string(old.size()) + "\n";
    struct stat st;
    int sv[2], small = 4096;
    if (!saveList(kListPath, old, 1700000000) || stat(kListPath, &st) != 0) return false;
    if (!saveList("new", "com.example.b\n", 1700000100) || socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return false;
    setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &small, sizeof(small));
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
        close(sv[0]);
        companionHandler(sv[1]);
        _exit(0);
    }
    close(sv[1]);
    uint32_t size = 0;
    bool good = pid > 0 && writeAll(sv[0], &uid, sizeof(uid)) && readAll(sv[0], &size, sizeof(size)) && size == old.size();
    good = rename("new", kListPath) == 0 && good;
    std::string got(old.size(), '\0');
    good = good && readAll(sv[0], &got[0], got.size()) && got == old;
    close(sv[0]);
    if (pid > 0) waitpid(pid, nullptr, 0);

    char line[512] = {0};
    FILE* f = fopen(kStatusPath, "r");
    if (!f) return false;
    good = fgets(line, sizeof(line), f) && good;
    fclose(f);
    line[strcspn(line, "\n")] = ' ';
    const std::string want = " list=" + std::to_string(st.st_ino) + "." + std::to_string(st.st_mtime) + " ";
    return good && strstr(line, want.c_str());
}

int main(int argc, char** argv) {
    if (argc < 2 || chdir(argv[1]) != 0) return 2;
    alarm(20);  // a protocol slip fails the test instead of hanging it
    const std::string list = "com.example.a\ncom.example.b\n";
    FILE* f = fopen(kListPath, "w");
    if (!f) return 2;
    fputs(list.c_str(), f);
    fclose(f);
    mkdir(kStoreData, 0700);
    const uint32_t me = static_cast<uint32_t>(getuid());

    unlink(kStatusPath);
    std::string got = ask(me + 1);
    check("another app's process with the Play Store's name gets no list", got == "");
    check("another app's process with the Play Store's name writes no status", !statusThere());

    got = ask(me);
    check("the Play Store's process gets the list", got == list);
    check("the Play Store's process writes the status", statusThere());

    unlink(kStatusPath);
    got = ask(me + 100000);
    check("the Play Store of another user gets the list", got == list);

    unlink(kStatusPath);
    check("the list is changed while it is sent: the report names the one that was sent", changedWhileSent(me));
    saveList(kListPath, list, 1700000000);

    rmdir(kStoreData);
    unlink(kStatusPath);
    got = ask(me + 1);
    check("Play Store uid unknown: the list is sent as before", got == list);
    check("Play Store uid unknown: the status is written as before", statusThere());
    return fails ? 1 : 0;
}
