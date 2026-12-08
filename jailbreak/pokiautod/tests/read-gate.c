// cc -std=c11 -pthread tests/read-gate.c -o /tmp/read-gate && /tmp/read-gate
#define _POSIX_C_SOURCE 200809L
#include "../PKReadGate.h"
#include <assert.h>
#include <stdio.h>
#include <time.h>

static PKReadGate gate = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER};
static pthread_mutex_t state = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t joined = PTHREAD_COND_INITIALIZER;
static int inside[3], rendezvous;

struct Job { PKCommandAccess access; long ms; int meet; };

static void *work(void *arg) {
    const struct Job *job = arg;
    PKEnter(&gate, job->access);
    pthread_mutex_lock(&state);
    assert(inside[job->access] == 0 && inside[PKExclusive] == 0);
    if (job->access == PKExclusive) assert(!inside[PKPicture] && !inside[PKSceneRead]);
    inside[job->access]++;
    if (job->meet) {
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_sec += 3;
        rendezvous++;
        pthread_cond_broadcast(&joined);
        while (rendezvous != 2) assert(pthread_cond_timedwait(&joined, &state, &until) == 0);
    }
    pthread_mutex_unlock(&state);
    const struct timespec pause = {.tv_nsec = job->ms * 1000000L};
    nanosleep(&pause, NULL);
    pthread_mutex_lock(&state);
    inside[job->access]--;
    pthread_mutex_unlock(&state);
    PKLeave(&gate, job->access);
    return NULL;
}

static double elapsed(const struct timespec *start) {
    struct timespec stop;
    clock_gettime(CLOCK_MONOTONIC, &stop);
    return (stop.tv_sec - start->tv_sec) * 1000.0 + (stop.tv_nsec - start->tv_nsec) / 1e6;
}

int main(void) {
    assert(PKAccessFor(3, (const char *[]) {"screen", "shot", "--base64"}) == PKPicture);
    assert(PKAccessFor(4, (const char *[]) {"ui", "tree", "--max-elements", "400"}) == PKSceneRead);
    assert(PKAccessFor(2, (const char *[]) {"app", "frontmost"}) == PKSceneRead);
    assert(PKAccessFor(2, (const char *[]) {"screen", "info"}) == PKSceneRead);
    assert(PKAccessFor(3, (const char *[]) {"screen", "shot", "--file"}) == PKExclusive);
    assert(PKAccessFor(4, (const char *[]) {"screen", "tap", "1", "1"}) == PKExclusive);
    assert(PKAccessFor(3, (const char *[]) {"app", "launch", "fixture"}) == PKExclusive);
    assert(PKAccessFor(3, (const char *[]) {"input", "paste", "fixture"}) == PKExclusive);
    assert(PKAccessFor(0, NULL) == PKExclusive);

    struct Job shot = {PKPicture, 90, 0}, tree = {PKSceneRead, 120, 0};
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    work(&shot);
    work(&tree);
    double sequential = elapsed(&start);
    pthread_t image, source;
    shot.meet = tree.meet = 1;
    clock_gettime(CLOCK_MONOTONIC, &start);
    assert(!pthread_create(&image, NULL, work, &shot));
    assert(!pthread_create(&source, NULL, work, &tree));
    assert(!pthread_join(image, NULL));
    assert(!pthread_join(source, NULL));
    printf("simulated 90ms picture + 120ms tree: serial %.1f ms, overlapping %.1f ms\n", sequential, elapsed(&start));

    enum { count = 24 };
    struct Job jobs[count];
    pthread_t threads[count];
    for (int i = 0; i < count; i++) {
        jobs[i] = (struct Job){(PKCommandAccess)(i % 3), 2, 0};
        assert(!pthread_create(&threads[i], NULL, work, &jobs[i]));
    }
    for (int i = 0; i < count; i++) assert(!pthread_join(threads[i], NULL));
    puts("read concurrency and input exclusion passed");
}
