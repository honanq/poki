// From the repository root: cc -std=c11 -O2 jailbreak/pokiautod/tests/icli-io.c -o /tmp/icli-io && /tmp/icli-io
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif
#include "../PKIcli.m"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct output {
    const char *expected;
    size_t length;
    size_t received;
};

static void checkOutput(void *context, const char *bytes, size_t length) {
    struct output *out = context;
    assert(length <= out->length - out->received);
    assert(memcmp(bytes, out->expected + out->received, length) == 0);
    out->received += length;
}

static void writeAll(int fd, const char *text, size_t length) {
    while (length) {
        ssize_t n = write(fd, text, length);
        if (n < 0 && errno == EINTR) continue;
        assert(n > 0);
        text += n;
        length -= (size_t)n;
    }
}

static double run(const char *text, size_t length, bool closeEarly, int exitCode) {
    int pipefd[2];
    assert(pipe(pipefd) == 0);
    double start = PKMonotonicSeconds();
    pid_t child = fork();
    assert(child >= 0);
    if (child == 0) {
        close(pipefd[0]);
        assert(dup2(pipefd[1], STDOUT_FILENO) >= 0);
        assert(dup2(pipefd[1], STDERR_FILENO) >= 0);
        close(pipefd[1]);
        size_t split = length / 2;
        writeAll(STDOUT_FILENO, text, split);
        writeAll(STDERR_FILENO, text + split, length - split);
        if (closeEarly) {
            close(STDOUT_FILENO);
            close(STDERR_FILENO);
            sleep(2);
        }
        _exit(exitCode);
    }
    close(pipefd[1]);
    struct output out = {text, length, 0};
    bool timedOut = false;
    int code = PKCollectIcli(child, pipefd[0], closeEarly ? 0.1 : 5.0, checkOutput, &out, &timedOut);
    close(pipefd[0]);
    double elapsed = (PKMonotonicSeconds() - start) * 1000;
    assert(out.received == length);
    assert(waitpid(child, NULL, WNOHANG) == -1 && errno == ECHILD);
    printf("%zu bytes, exit %d, timeout %d, %.2f ms\n", length, code, timedOut, elapsed);
    fflush(stdout);
    assert(timedOut == closeEarly);
    assert(code == (closeEarly ? 124 : exitCode));
    if (closeEarly) assert(elapsed < 1500);
    return elapsed;
}

#ifdef __APPLE__
// Hold an unrelated writer open across spawn, as a second concurrent request can.
static void checkSpawn(char *path) {
    int other[2];
    assert(pipe(other) == 0);
    char writer[24];
    snprintf(writer, sizeof(writer), "%d", other[1]);
    char *args[] = {path, writer, NULL};
    pid_t pid;
    int fd;
    assert(PKSpawnIcli(path, args, &pid, &fd) == 0);
    struct output out = {"{}", 2, 0};
    bool timedOut = false;
    assert(PKCollectIcli(pid, fd, 5, checkOutput, &out, &timedOut) == 0);
    assert(out.received == 2 && !timedOut);
    close(fd);
    close(other[0]);
    close(other[1]);
}
#endif

int main(int argc, char **argv) {
    alarm(15);
#ifdef __APPLE__
    if (argc == 2) {
        assert(fcntl(atoi(argv[1]), F_GETFD) < 0 && errno == EBADF);
        writeAll(STDOUT_FILENO, "{", 1);
        writeAll(STDERR_FILENO, "}", 1);
        return 0;
    }
    checkSpawn(argv[0]);
#else
    (void)argc;
    (void)argv;
#endif
    static char rendered[1024 * 1024];
    memcpy(rendered, "{\"data\":\"", 9);
    memset(rendered + 9, 'A', sizeof(rendered) - 11);
    memcpy(rendered + sizeof(rendered) - 2, "\"}", 2);
    run(rendered, sizeof(rendered), false, 0);
    run("{}", 2, false, 7);
    run("", 0, true, 0);
    return 0;
}
