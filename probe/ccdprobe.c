// Round trip of one cache line between two vCPUs, for every pair, a few
// times over. Cores that share an L3 pass it in tens of nanoseconds; across
// AMD CCDs, or sockets, it takes well over a hundred.
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

#define ROUNDS 200000

static _Alignas(64) atomic_long line;

static void pin(int cpu) {
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    pthread_setaffinity_np(pthread_self(), sizeof(set), &set);
}

static void *echo(void *arg) {
    pin(*(int *)arg);
    for (long i = 1; i < 2 * ROUNDS; i += 2) {
        while (atomic_load_explicit(&line, memory_order_acquire) != i) {}
        atomic_store_explicit(&line, i + 1, memory_order_release);
    }
    return NULL;
}

static double pair(int a, int b) {
    pthread_t t;
    atomic_store(&line, 0);
    pthread_create(&t, NULL, echo, &b);
    pin(a);
    struct timespec s, e;
    clock_gettime(CLOCK_MONOTONIC, &s);
    for (long i = 0; i < 2 * ROUNDS; i += 2) {
        atomic_store_explicit(&line, i + 1, memory_order_release);
        while (atomic_load_explicit(&line, memory_order_acquire) != i + 2) {}
    }
    clock_gettime(CLOCK_MONOTONIC, &e);
    pthread_join(t, NULL);
    return ((e.tv_sec - s.tv_sec) * 1e9 + (e.tv_nsec - s.tv_nsec)) / ROUNDS;
}

int main(void) {
    int n = sysconf(_SC_NPROCESSORS_ONLN);
    for (int pass = 1; pass <= 4; pass++) {
        printf("pass %d:", pass);
        for (int a = 0; a < n; a++)
            for (int b = a + 1; b < n; b++) printf("  %d-%d %4.0f ns", a, b, pair(a, b));
        printf("\n");
        fflush(stdout);
        sleep(3);
    }
    return 0;
}
