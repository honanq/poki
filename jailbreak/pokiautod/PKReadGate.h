#pragma once

#include <pthread.h>
#include <stddef.h>
#include <string.h>

typedef enum { PKExclusive, PKPicture, PKSceneRead } PKCommandAccess;

// One capture and one accessibility/metadata read may overlap. Unknown commands take both locks.
typedef struct {
    pthread_mutex_t scene;
    pthread_mutex_t picture;
} PKReadGate;

static inline PKCommandAccess PKAccessFor(size_t count, const char *const *args) {
    if (count == 3 && !strcmp(args[0], "screen") && !strcmp(args[1], "shot") && !strcmp(args[2], "--base64")) {
        return PKPicture;
    }
    if (count == 4 && !strcmp(args[0], "ui") && !strcmp(args[1], "tree") &&
        !strcmp(args[2], "--max-elements") && !strcmp(args[3], "400")) {
        return PKSceneRead;
    }
    if (count == 2 && ((!strcmp(args[0], "app") && !strcmp(args[1], "frontmost")) ||
                       (!strcmp(args[0], "screen") && !strcmp(args[1], "info")))) {
        return PKSceneRead;
    }
    return PKExclusive;
}

static inline void PKEnter(PKReadGate *gate, PKCommandAccess access) {
    if (access != PKPicture) pthread_mutex_lock(&gate->scene);
    if (access != PKSceneRead) pthread_mutex_lock(&gate->picture);
}

static inline void PKLeave(PKReadGate *gate, PKCommandAccess access) {
    if (access != PKSceneRead) pthread_mutex_unlock(&gate->picture);
    if (access != PKPicture) pthread_mutex_unlock(&gate->scene);
}
