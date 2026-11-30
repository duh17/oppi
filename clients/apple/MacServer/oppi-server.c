// The Mac app's server agent (`dev.chaosdonkey.oppi.server`) starts this program, the
// agent plist's BundleProgram. launchd resolves only BundleProgram inside the app bundle;
// every other argument and path in that plist is literal, so the plist cannot name the
// server script. This program finds the bundle from its own path and replaces itself
// (execv, same process) with the bundled Bun running the bundled server:
//
//   Contents/Helpers/bun Contents/Resources/server/dist/src/cli.js serve [arguments...]
//
// Bun is then the process launchd watches, and the code identity macOS checks for
// privacy access (`dev.chenda.Oppi.server`). Like `oppi server install`'s LaunchAgent,
// the server runs in the home folder and, when stdout is not a terminal, appends its
// output to $OPPI_DATA_DIR/server.log (default ~/.config/oppi/server.log).
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int fail(const char *what, const char *path) {
    fprintf(stderr, "oppi-server: %s %s: %s\n", what, path, strerror(errno));
    return 1;
}

// Joins `dir` and `name` into `out`; false (ENAMETOOLONG) when the result would not fit.
static int join(char out[PATH_MAX], const char *dir, const char *name) {
    if (snprintf(out, PATH_MAX, "%s/%s", dir, name) < PATH_MAX) return 1;
    errno = ENAMETOOLONG;
    return 0;
}

// The server's data folder: OPPI_DATA_DIR, else ~/.config/oppi, created owner-only.
static int data_dir(char out[PATH_MAX], const char *home) {
    const char *custom = getenv("OPPI_DATA_DIR");
    if (custom && *custom) return snprintf(out, PATH_MAX, "%s", custom) < PATH_MAX;
    char config[PATH_MAX];
    if (!join(config, home, ".config") || !join(out, config, "oppi")) return 0;
    mkdir(config, 0700);
    return 1;
}

int main(int argc, char *argv[]) {
    char self[PATH_MAX], resolved[PATH_MAX];
    uint32_t size = sizeof(self);
    if (_NSGetExecutablePath(self, &size) != 0 || !realpath(self, resolved)) {
        return fail("cannot resolve", "its own path");
    }
    char *slash = strrchr(resolved, '/');
    if (!slash) return fail("unexpected path", resolved);
    *slash = '\0';  // resolved is now Contents/Helpers
    char bun[PATH_MAX], cli[PATH_MAX];
    if (!join(bun, resolved, "bun")) return fail("path too long under", resolved);
    slash = strrchr(resolved, '/');
    if (!slash) return fail("unexpected path", resolved);
    *slash = '\0';  // resolved is now Contents
    if (!join(cli, resolved, "Resources/server/dist/src/cli.js")) return fail("path too long under", resolved);

    const struct passwd *user = getpwuid(getuid());
    const char *home = user && user->pw_dir ? user->pw_dir : getenv("HOME");
    if (home && chdir(home) != 0) return fail("cannot enter", home);

    if (home && !isatty(STDOUT_FILENO)) {
        char dir[PATH_MAX], log[PATH_MAX];
        if (data_dir(dir, home) && join(log, dir, "server.log")) {
            mkdir(dir, 0700);
            int fd = open(log, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
            if (fd < 0) return fail("cannot open", log);
            dup2(fd, STDOUT_FILENO);
            dup2(fd, STDERR_FILENO);
            close(fd);
        }
    }

    char **args = calloc((size_t)argc + 3, sizeof(char *));
    if (!args) return fail("out of memory for", "arguments");
    args[0] = bun;
    args[1] = cli;
    args[2] = "serve";
    for (int i = 1; i < argc; i++) args[i + 2] = argv[i];
    execv(bun, args);
    return fail("cannot start", bun);
}
