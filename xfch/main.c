#include <CoreFoundation/CoreFoundation.h>
#include <ctype.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

#define XF_BUNDLE_ID "com.comcast.cim.x2"
#define XF_APP_NAME "Xfinity"

#define XF_NOTIFY_PING "com.saihgupr.xfch.ping"
#define XF_NOTIFY_PONG "com.saihgupr.xfch.pong"
#define XF_NOTIFY_UP "com.saihgupr.xfch.chup"
#define XF_NOTIFY_DOWN "com.saihgupr.xfch.chdown"
#define XF_NOTIFY_TUNE "com.saihgupr.xfch.tune"
#define XF_NOTIFY_TUNE_NAME "com.saihgupr.xfch.tunename"
#define XF_MAX_NAME_LEN 128

static void usage(void) {
    fprintf(stderr, "Usage: xfch up [-f|--favorites|-a|--all] | down [-f|--favorites|-a|--all] | [tune] <channel-or-station>\n");
}

static bool read_favorites_setting(void) {
    CFStringRef domain = CFSTR("com.saihgupr.xfch");
    CFStringRef key = CFSTR("favoritesOnly");
    CFPreferencesAppSynchronize(domain);
    CFPropertyListRef val = CFPreferencesCopyValue(key, domain, CFSTR("mobile"), kCFPreferencesAnyHost);
    if (!val) {
        val = CFPreferencesCopyAppValue(key, domain);
    }
    bool result = false;
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            result = CFBooleanGetValue((CFBooleanRef)val);
        } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
            int n = 0;
            CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n);
            result = (n != 0);
        }
        CFRelease(val);
    }
    return result;
}

static bool app_is_running(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size < sizeof(struct kinfo_proc)) {
        return false;
    }
    struct kinfo_proc *procs = malloc(size);
    if (!procs) return false;
    size_t got = size;
    bool found = false;
    if (sysctl(mib, 4, procs, &got, NULL, 0) == 0) {
        size_t count = got / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < count; i++) {
            if (strstr(procs[i].kp_proc.p_comm, XF_APP_NAME) != NULL) {
                found = true;
                break;
            }
        }
    }
    free(procs);
    return found;
}

static bool spawn_and_wait(const char *path, char *const argv[]) {
    pid_t pid = 0;
    int spawnErr = posix_spawn(&pid, path, NULL, NULL, argv, environ);
    if (spawnErr != 0) {
        fprintf(stderr, "spawn %s failed: %s\n", path, strerror(spawnErr));
        return false;
    }
    int status = 0;
    if (waitpid(pid, &status, 0) != pid) {
        fprintf(stderr, "waitpid %s failed\n", path);
        return false;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "%s exited %d\n", path, WIFEXITED(status) ? WEXITSTATUS(status) : -1);
        return false;
    }
    return true;
}

// The rc command is a bash script whose interpreter is missing under rootless,
// so talk to rc-client, the helper that script uses.
static bool run_rc_command(const char *command) {
    const char *paths[] = { "/var/jb/usr/bin/rc-client", "/usr/bin/rc-client", NULL };
    for (int i = 0; paths[i]; i++) {
        if (access(paths[i], X_OK) != 0) continue;
        char *argv[] = { (char *)paths[i], (char *)command, NULL };
        if (spawn_and_wait(paths[i], argv)) return true;
    }
    return false;
}

static void wake_screen(void) {
    run_rc_command("unlock");
}

static bool launch_app(void) {
    if (run_rc_command("open " XF_BUNDLE_ID)) return true;

    const char *paths[] = { "/var/jb/usr/bin/uiopen", "/usr/bin/uiopen", NULL };
    for (int i = 0; paths[i]; i++) {
        if (access(paths[i], X_OK) != 0) continue;
        char *argv[] = { (char *)paths[i], (char *)XF_BUNDLE_ID, NULL };
        if (spawn_and_wait(paths[i], argv)) return true;
    }
    return false;
}

static int post_notify(const char *name) {
    uint32_t st = notify_post(name);
    if (st != NOTIFY_STATUS_OK) {
        fprintf(stderr, "notify_post %s failed: %u\n", name, st);
        return 1;
    }
    return 0;
}

static int set_notify_state(const char *name, uint64_t state) {
    int token = 0;
    uint32_t st = notify_register_check(name, &token);
    if (st != NOTIFY_STATUS_OK) return 1;
    st = notify_set_state(token, state);
    notify_cancel(token);
    return st == NOTIFY_STATUS_OK ? 0 : 1;
}

static int write_name_payload(const char *query) {
    size_t len = strlen(query);
    if (len == 0) return 1;
    if (len > XF_MAX_NAME_LEN) len = XF_MAX_NAME_LEN;
    size_t chunks = (len + 7) / 8;
    for (size_t i = 0; i < chunks; i++) {
        uint64_t word = 0;
        for (size_t b = 0; b < 8 && (i * 8 + b) < len; b++) {
            word |= ((uint64_t)(unsigned char)query[i * 8 + b]) << (b * 8);
        }
        char key[48];
        snprintf(key, sizeof(key), "com.saihgupr.xfch.q.%zu", i);
        if (set_notify_state(key, word) != 0) return 1;
    }
    return set_notify_state("com.saihgupr.xfch.qlen", (uint64_t)len);
}

// Ping until the tweak answers, then post the command. This runs in a detached
// child so the launch and the tune can take longer than RemoteCompanion's
// 10 second exec limit.
static bool deliver(const char *kind, uint64_t payload, const char *nameQuery) {
    const char *name = NULL;
    if (strcmp(kind, "up") == 0) name = XF_NOTIFY_UP;
    else if (strcmp(kind, "down") == 0) name = XF_NOTIFY_DOWN;
    else if (strcmp(kind, "tune") == 0) name = XF_NOTIFY_TUNE;
    else if (strcmp(kind, "tunename") == 0) name = XF_NOTIFY_TUNE_NAME;
    if (!name) return false;

    int pingTok = 0, pongTok = 0;
    if (notify_register_check(XF_NOTIFY_PING, &pingTok) != NOTIFY_STATUS_OK) return false;
    if (notify_register_check(XF_NOTIFY_PONG, &pongTok) != NOTIFY_STATUS_OK) {
        notify_cancel(pingTok);
        return false;
    }

    uint64_t current = 0;
    notify_get_state(pongTok, &current);
    uint64_t token = current + 1;
    if (token == 0) token = 1;
    notify_set_state(pingTok, token);

    bool ready = false;
    for (double waited = 0; waited < 60.0; waited += 0.4) {
        notify_post(XF_NOTIFY_PING);
        usleep(400000);
        uint64_t pong = 0;
        if (notify_get_state(pongTok, &pong) == NOTIFY_STATUS_OK && pong == token) {
            ready = true;
            break;
        }
    }
    notify_cancel(pingTok);
    notify_cancel(pongTok);
    if (!ready) return false;

    if (strcmp(kind, "tunename") == 0) {
        if (!nameQuery || write_name_payload(nameQuery) != 0) return false;
    } else {
        if (set_notify_state(name, payload) != 0) return false;
    }
    return post_notify(name) == 0;
}

static bool start_delivery(const char *kind, uint64_t payload, const char *nameQuery) {
    char exe[PATH_MAX];
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0) return false;

    char value[32];
    snprintf(value, sizeof(value), "%llu", payload);

    pid_t pid = fork();
    if (pid < 0) return false;
    if (pid > 0) {
        waitpid(pid, NULL, 0);
        return true;
    }

    setsid();
    pid_t second = fork();
    if (second != 0) _exit(0);

    if (nameQuery) {
        char *argv[] = { exe, (char *)"--deliver", (char *)kind, (char *)nameQuery, NULL };
        execv(exe, argv);
    } else {
        char *argv[] = { exe, (char *)"--deliver", (char *)kind, value, NULL };
        execv(exe, argv);
    }
    _exit(1);
}

static const char *strip_leading_station_word(const char *s) {
    while (*s && isspace((unsigned char)*s)) s++;
    const char *prefixes[] = { "channel ", "station ", "ch ", NULL };
    for (int i = 0; prefixes[i]; i++) {
        size_t plen = strlen(prefixes[i]);
        if (strncasecmp(s, prefixes[i], plen) == 0) {
            const char *rest = s + plen;
            while (*rest && isspace((unsigned char)*rest)) rest++;
            if (*rest) return rest;
        }
    }
    return s;
}

int main(int argc, char *argv[]) {
    if (argc >= 4 && strcmp(argv[1], "--deliver") == 0) {
        if (strcmp(argv[2], "tunename") == 0) {
            return deliver(argv[2], 0, argv[3]) ? 0 : 1;
        }
        return deliver(argv[2], strtoull(argv[3], NULL, 10), NULL) ? 0 : 1;
    }

    if (argc < 2) {
        usage();
        return 1;
    }

    int dir = 0;
    int favOverride = -1; // -1 = use RC setting, 0 = all, 1 = favorites only
    bool expectTune = false;
    bool afterDoubleDash = false;
    char queryBuf[XF_MAX_NAME_LEN + 1];
    size_t queryLen = 0;
    queryBuf[0] = '\0';

    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (arg[0] == '\0') continue; // an unset RC option arrives as an empty word
        if (!afterDoubleDash && strcmp(arg, "--") == 0) {
            afterDoubleDash = true;
            continue;
        }
        if (!afterDoubleDash && (strcmp(arg, "-h") == 0 || strcmp(arg, "--help") == 0)) {
            usage();
            return 0;
        } else if (!afterDoubleDash && (strcmp(arg, "-f") == 0 || strcmp(arg, "--favorites") == 0)) {
            favOverride = 1;
        } else if (!afterDoubleDash && (strcmp(arg, "-a") == 0 || strcmp(arg, "--all") == 0 || strcmp(arg, "--no-favorites") == 0)) {
            favOverride = 0;
        } else if (!afterDoubleDash && strcmp(arg, "up") == 0 && dir == 0 && queryLen == 0 && !expectTune) {
            dir = 1;
        } else if (!afterDoubleDash && strcmp(arg, "down") == 0 && dir == 0 && queryLen == 0 && !expectTune) {
            dir = -1;
        } else if (!afterDoubleDash && strcmp(arg, "tune") == 0 && !expectTune && queryLen == 0 && dir == 0) {
            expectTune = true;
        } else if (dir == 0) {
            size_t alen = strlen(arg);
            if (queryLen > 0 && queryLen < XF_MAX_NAME_LEN) {
                queryBuf[queryLen++] = ' ';
            }
            size_t copy = alen;
            if (queryLen + copy > XF_MAX_NAME_LEN) copy = XF_MAX_NAME_LEN - queryLen;
            if (copy > 0) {
                memcpy(queryBuf + queryLen, arg, copy);
                queryLen += copy;
                queryBuf[queryLen] = '\0';
            }
        } else {
            usage();
            return 1;
        }
    }

    const char *kind = NULL;
    uint64_t payload = 0;
    const char *nameQuery = NULL;
    long num = 0;

    if (dir != 0) {
        if (queryLen > 0 || expectTune) {
            usage();
            return 1;
        }
        bool fav = (favOverride >= 0) ? (favOverride == 1) : read_favorites_setting();
        kind = (dir > 0) ? "up" : "down";
        payload = fav ? 1ULL : 0ULL;
    } else {
        if (favOverride >= 0 || queryLen == 0) {
            usage();
            return 1;
        }
        // Trim trailing whitespace
        while (queryLen > 0 && isspace((unsigned char)queryBuf[queryLen - 1])) {
            queryBuf[--queryLen] = '\0';
        }
        const char *target = strip_leading_station_word(queryBuf);
        if (!target[0]) {
            usage();
            return 1;
        }
        char *end = NULL;
        num = strtol(target, &end, 10);
        if (end && *end == '\0' && num > 0) {
            kind = "tune";
            payload = (uint64_t)num;
        } else {
            kind = "tunename";
            nameQuery = target;
        }
    }

    if (!app_is_running()) {
        fprintf(stderr, "Xfinity Stream is not running; launching it\n");
        wake_screen();
        if (!launch_app()) {
            fprintf(stderr, "could not launch Xfinity Stream\n");
            return 1;
        }
    }

    if (!start_delivery(kind, payload, nameQuery)) {
        fprintf(stderr, "could not start the delivery helper\n");
        return 1;
    }

    if (dir != 0) {
        printf("ok: %s%s\n", dir > 0 ? "up" : "down", payload ? " (favorites)" : "");
    } else if (nameQuery) {
        printf("ok: tune %s\n", nameQuery);
    } else {
        printf("ok: tune %ld\n", num);
    }
    return 0;
}
