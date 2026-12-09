/*
 * Copyright (c) Abstract Machines
 * SPDX-License-Identifier: Apache-2.0
 */

/* Linux command supervisor. Wire format: packet-4 frames, P<pid>, D<bytes>,
 * X<status>. Each D needs one A frame before another chunk is read; C cancels.
 * Control-pipe EOF (including BEAM/owner death) always tears down descendants.
 * The command gets /dev/null stdin and a separate combined output pipe.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int64_t deadline;
static int ack;
static unsigned char control[5];
static size_t control_used;

static int64_t now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

/* Read only fixed-size acknowledgement frames; no unbounded protocol buffer. */
static int read_control(void) {
    ssize_t n = read(STDIN_FILENO, control + control_used, 5 - control_used);
    if (n == 0) return -1;
    if (n < 0) return (errno == EAGAIN || errno == EINTR) ? 0 : -1;
    control_used += (size_t)n;
    if (control_used == 5) {
        if (memcmp(control, "\0\0\0\1C", 5) == 0) return -3;
        if (memcmp(control, "\0\0\0\1A", 5) != 0 || ack) return -1;
        control_used = 0;
        ack = 1;
    }
    return 0;
}

/* Never block in write: a dead reader or expired deadline must trigger cleanup. */
static int send_frame(char type, const void *data, size_t len) {
    /* <= Linux PIPE_BUF: nonblocking writes are atomic, so a deadline cannot
     * leave half a data frame in front of the final status frame. */
    unsigned char frame[4096];
    uint32_t size = htonl((uint32_t)len + 1);
    memcpy(frame, &size, 4);
    frame[4] = (unsigned char)type;
    memcpy(frame + 5, data, len);
    size_t off = 0;
    while (off < len + 5) {
        if (deadline && now_ms() >= deadline) return -2;
        struct pollfd fds[2] = {{0, POLLIN, 0}, {1, POLLOUT, 0}};
        int r = poll(fds, 2, 10);
        if (r < 0) { if (errno == EINTR) continue; return -1; }
        if (fds[0].revents) {
            int control_result = read_control();
            if (control_result < 0) return control_result;
        }
        if (fds[1].revents & (POLLERR | POLLHUP | POLLNVAL)) return -1;
        if (fds[1].revents & POLLOUT) {
            ssize_t n = write(1, frame + off, len + 5 - off);
            if (n > 0) off += (size_t)n;
            else if (n < 0 && errno != EAGAIN && errno != EINTR) return -1;
        }
    }
    return 0;
}

/* Kill direct children before reaping them, then repeat for newly adopted
 * descendants. Subreaping covers setsid and double-forked processes too.
 * We never signal a PID after reaping it (and thus never signal a reused PID).
 */
static void cleanup(void) {
    for (;;) {
        FILE *children = fopen("/proc/thread-self/children", "r");
        if (!children) _exit(125); /* checked before launching the command */
        int pid;
        while (fscanf(children, "%d", &pid) == 1) kill((pid_t)pid, SIGKILL);
        fclose(children);
        pid_t r;
        do { r = waitpid(-1, NULL, WNOHANG); } while (r > 0);
        if (r < 0 && errno == ECHILD) return;
        struct timespec pause = {0, 1000000};
        nanosleep(&pause, NULL);
    }
}

int main(int argc, char **argv) {
    if (argc < 4) return 125;
    char *end;
    long long timeout = strtoll(argv[1], &end, 10);
    if (*end || timeout < 0) return 125;
    unsigned long long limit = strtoull(argv[2], &end, 10);
    if (*end || !limit) return 125;
    if (prctl(PR_SET_CHILD_SUBREAPER, 1L) < 0) return 125;
    if (access("/proc/thread-self/children", R_OK) < 0) return 125;
    signal(SIGPIPE, SIG_IGN);
    if (fcntl(0, F_SETFL, O_NONBLOCK) < 0 ||
        fcntl(1, F_SETFL, O_NONBLOCK) < 0) return 125;
    int output[2];
    if (pipe2(output, O_CLOEXEC) < 0) return 125;
    pid_t child = fork();
    if (child < 0) return 125;
    if (child == 0) {
        signal(SIGPIPE, SIG_DFL);
        if (setsid() < 0) _exit(125);
        int input = open("/dev/null", O_RDONLY);
        if (input < 0 || dup2(input, 0) < 0 ||
            dup2(output[1], 1) < 0 || dup2(output[1], 2) < 0) _exit(125);
        close(input);
        close(output[0]);
        close(output[1]);
        execv(argv[3], argv + 3);
        _exit(127);
    }
    close(output[1]);
    fcntl(output[0], F_SETFL, O_NONBLOCK);
    deadline = timeout ? now_ms() + timeout : 0;
    char number[32];
    int n = snprintf(number, sizeof(number), "%d", child);
    int sent = send_frame('P', number, (size_t)n);
    int reason = sent == -2 ? 124 : 125;
    int status = 0, exited = 0, eof = 0, waiting = 0;
    unsigned long long total = 0;
    while (sent == 0) {
        if (deadline && now_ms() >= deadline) { reason = 124; break; }
        struct pollfd fds[2] = {{0, POLLIN, 0},
            {waiting || eof ? -1 : output[0], POLLIN, 0}};
        int r = poll(fds, 2, 10);
        if (r < 0) { if (errno == EINTR) continue; break; }
        if (fds[0].revents && read_control() < 0) break;
        if (ack) { waiting = 0; ack = 0; }
        if (!exited) {
            pid_t w = waitpid(child, &status, WNOHANG);
            if (w == child) {
                exited = 1;
                /* A command cannot leave background services behind. */
                cleanup();
            }
        }
        if (fds[1].revents) {
            unsigned char buf[4091];
            ssize_t got = read(output[0], buf, sizeof(buf));
            if (got == 0) eof = 1;
            else if (got > 0) {
                size_t keep = (size_t)got;
                int overflow = (unsigned long long)got > limit - total;
                if (overflow) keep = (size_t)(limit - total);
                total += keep;
                if (keep) sent = send_frame('D', buf, keep);
                waiting = keep != 0;
                if (sent < 0) { reason = sent == -2 ? 124 : 125; break; }
                if (overflow) { reason = 123; break; }
            } else if (errno != EAGAIN && errno != EINTR) break;
        }
        if (exited && eof && !waiting) {
            reason = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
            /* Prefix distinguishes command status from supervisor failures. */
            n = snprintf(number, sizeof(number), "exit:%d", reason);
            goto done;
        }
    }
    n = snprintf(number, sizeof(number), "%s", reason == 124 ? "timeout" :
                 reason == 123 ? "output_limit" : "guard_failed");
done:
    cleanup();
    close(output[0]);
    deadline = now_ms() + 1000;
    send_frame('X', number, (size_t)n);
    return 0;
}
