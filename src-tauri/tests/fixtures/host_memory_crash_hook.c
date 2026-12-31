/* Test-only interposition for the shared-memory atomic publication. */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void stop_before_response(void) {
    const char *dir = getenv("A2S_HM04_EXCHANGE");
    char path[4096];
    snprintf(path, sizeof(path), "%s/staged", dir);
    int file = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (file >= 0) close(file);
    for (;;) pause();
}

static int memory_rename(const char *from, const char *to) {
    const char *name = strrchr(to, '/');
    const char *stage = getenv("A2S_HM04_CRASH_STAGE");
    if (!stage || !name || strcmp(name + 1, "memory-v1.json") != 0)
        return renameat(AT_FDCWD, from, AT_FDCWD, to);

    if (strcmp(stage, "before") == 0) stop_before_response();
    int result = renameat(AT_FDCWD, from, AT_FDCWD, to);
    if (result == 0 && strcmp(stage, "after") == 0) stop_before_response();
    return result;
}

__attribute__((used)) static const struct {
    const void *replacement;
    const void *replacee;
} interposition __attribute__((section("__DATA,__interpose"))) = {
    (const void *)(uintptr_t)memory_rename,
    (const void *)(uintptr_t)rename,
};
