// What touching memory costs in this machine: first-touch faults per 4 KiB
// page, the same after the memory was freed and left idle (a VM's free page
// reporting hands it back to the host), and random-access latency over a
// buffer much larger than the TLBs cover, with the guest's own pages at 4 KiB
// and at 2 MiB.
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static void *region(size_t bytes, int huge) {
    void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) { perror("mmap"); exit(1); }
    madvise(p, bytes, huge ? MADV_HUGEPAGE : MADV_NOHUGEPAGE);
    return p;
}

// ns per 4 KiB page to write one byte into every page of a fresh region.
static double touch(size_t bytes, int huge) {
    char *p = region(bytes, huge);
    double s = now();
    for (size_t i = 0; i < bytes; i += 4096) p[i] = 1;
    double e = now();
    munmap(p, bytes);
    return (e - s) / (double)(bytes / 4096) * 1e9;
}

// ns per load of a random cyclic walk over every cache line of the buffer.
static double chase(size_t bytes, int huge) {
    size_t lines = bytes / 64, steps = 20000000;
    char *a = region(bytes, huge);
    size_t *order = malloc(lines * sizeof(size_t));
    for (size_t i = 0; i < lines; i++) order[i] = i;
    uint64_t x = 88172645463325252ull;
    for (size_t i = lines - 1; i > 0; i--) { // Sattolo: one cycle through every line
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        size_t j = x % i, t = order[i]; order[i] = order[j]; order[j] = t;
    }
    for (size_t i = 0; i < lines; i++) *(char **)(a + order[i] * 64) = a + order[(i + 1) % lines] * 64;
    free(order);
    char **p = (char **)a;
    for (size_t i = 0; i < steps / 10; i++) p = (char **)*p; // warm
    double s = now();
    for (size_t i = 0; i < steps; i++) p = (char **)*p;
    double e = now();
    if (p == NULL) puts("");
    munmap(a, bytes);
    return (e - s) / steps * 1e9;
}

int main(void) {
    size_t gib = 1ull << 30;
    printf("first touch, 2 GiB, guest 4 KiB pages: %7.0f ns per 4 KiB\n", touch(2 * gib, 0));
    printf("first touch, 2 GiB, guest 2 MiB pages: %7.0f ns per 4 KiB\n", touch(2 * gib, 1));
    sleep(6);
    printf("after 6 s idle,  2 GiB, guest 4 KiB:   %7.0f ns per 4 KiB\n", touch(2 * gib, 0));
    printf("again at once,   2 GiB, guest 4 KiB:   %7.0f ns per 4 KiB\n", touch(2 * gib, 0));
    printf("random load, 16 MiB, guest 2 MiB pages: %6.1f ns\n", chase(16ull << 20, 1));
    printf("random load, 1 GiB, guest 4 KiB pages:  %6.1f ns\n", chase(gib, 0));
    printf("random load, 1 GiB, guest 2 MiB pages:  %6.1f ns\n", chase(gib, 1));
    return 0;
}
