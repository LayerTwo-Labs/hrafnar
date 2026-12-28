// Closed-loop load generator: N connections, each sends one request, waits
// for the whole response, sends the next. Measures completed requests per
// second over a window after a warm-up.
//
//   lt http     <port> <conns> <warm_s> <run_s> <requests-file>   (one path per line)
//   lt electrum <port> <conns> <warm_s> <run_s> <requests-file>   (one JSON line per line)
//
// Output: "<req/s> <errors> <bytes/req> <p50 us> <p99 us>"
// Latency is send-to-last-byte per request, over the measured window.
// With LT_DIST set in the environment a first line gives the whole
// distribution (p10 ... p99.9).
//
//   cc -O2 -o lt lt.c -lpthread
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <time.h>
#include <stdint.h>
#define LAT_CAP (1 << 20)
static uint32_t **g_lat;
static long *g_nlat;
static inline uint64_t now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}
static int cmp_u32(const void *a, const void *b) { uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b; return x < y ? -1 : x > y; }

static int g_http, g_port;
static char **g_reqs;
static size_t *g_req_len;
static int g_nreq;
static atomic_int g_phase; // 0 warm, 1 measure, 2 stop
static atomic_llong g_done, g_err, g_bytes;

static double now(void) {
  struct timeval tv;
  gettimeofday(&tv, NULL);
  return tv.tv_sec + tv.tv_usec / 1e6;
}

static int dial(void) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in a = {0};
  a.sin_family = AF_INET;
  a.sin_port = htons(g_port);
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) return -1;
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  struct timeval tv = {10, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  return fd;
}

static int send_all(int fd, const char *p, size_t n) {
  while (n) {
    ssize_t w = send(fd, p, n, 0);
    if (w <= 0) return -1;
    p += w;
    n -= w;
  }
  return 0;
}

// Reads one response. Returns bytes read (>0), or -1 on failure. *bad is
// set for a non-200 HTTP status or an Electrum error object.
static long read_response(int fd, char *buf, size_t cap, size_t *have, int *bad) {
  // *have: bytes already in buf from a previous read (always 0 here: the
  // loop is strictly request/response, but be safe).
  size_t n = *have;
  if (g_http) {
    char *hdr_end = NULL;
    while (!(hdr_end = (n >= 4) ? memmem(buf, n, "\r\n\r\n", 4) : NULL)) {
      if (n == cap) return -1;
      ssize_t r = recv(fd, buf + n, cap - n, 0);
      if (r <= 0) return -1;
      n += r;
    }
    if (n < 12 || memcmp(buf + 9, "200", 3) != 0) *bad = 1;
    size_t head = (hdr_end - buf) + 4;
    long clen = -1;
    for (char *p = buf; p < hdr_end; p++) {
      if ((*p == 'C' || *p == 'c') && strncasecmp(p, "content-length:", 15) == 0) {
        clen = strtol(p + 15, NULL, 10);
        break;
      }
    }
    if (clen < 0) return -1; // chunked or close-delimited: not supported
    size_t total = head + clen;
    size_t got = n;
    while (got < total) {
      // The body may be larger than buf: it is not kept.
      size_t room = cap;
      ssize_t r = recv(fd, buf, room < total - got ? room : total - got, 0);
      if (r <= 0) return -1;
      got += r;
    }
    *have = 0;
    return (long)total;
  }
  // Electrum: one line.
  size_t total = 0;
  int first = 1;
  for (;;) {
    ssize_t r = recv(fd, buf, cap, 0);
    if (r <= 0) return -1;
    if (first) {
      first = 0;
      if (memmem(buf, r < 64 ? r : 64, "\"error\"", 7)) *bad = 1;
    }
    total += r;
    if (buf[r - 1] == '\n') break;
  }
  *have = 0;
  return (long)total;
}

static void *worker(void *arg) {
  long id = (long)arg;
  int fd = dial();
  if (fd < 0) {
    atomic_fetch_add(&g_err, 1);
    return NULL;
  }
  size_t cap = 1 << 20;
  char *buf = malloc(cap);
  int i = (int)((id * 7919) % g_nreq);
  long long done = 0, err = 0, bytes = 0;
  int measuring = 0;
  uint32_t *lat = malloc(LAT_CAP * sizeof *lat);
  long nlat = 0;
  for (;;) {
    int ph = atomic_load_explicit(&g_phase, memory_order_relaxed);
    if (ph == 2) break;
    if (ph == 1 && !measuring) {
      measuring = 1;
      done = err = bytes = 0;
      nlat = 0;
    }
    uint64_t t_req = now_ns();
    if (send_all(fd, g_reqs[i], g_req_len[i]) != 0) {
      err++;
      break;
    }
    size_t have = 0;
    int bad = 0;
    long n = read_response(fd, buf, cap, &have, &bad);
    if (n < 0) {
      err++;
      break;
    }
    done++;
    if (nlat < LAT_CAP) lat[nlat++] = (uint32_t)((now_ns() - t_req) / 100); // tenths of a microsecond
    bytes += n;
    if (bad) err++;
    if (++i == g_nreq) i = 0;
  }
  if (measuring) {
    atomic_fetch_add(&g_done, done);
    atomic_fetch_add(&g_err, err);
    atomic_fetch_add(&g_bytes, bytes);
  } else {
    atomic_fetch_add(&g_err, err ? err : 1);
  }
  g_lat[id] = lat;
  g_nlat[id] = measuring ? nlat : 0;
  close(fd);
  free(buf);
  return NULL;
}

int main(int argc, char **argv) {
  if (argc < 7) return 2;
  g_http = strcmp(argv[1], "http") == 0;
  g_port = atoi(argv[2]);
  int conns = atoi(argv[3]);
  double warm = atof(argv[4]), run = atof(argv[5]);
  FILE *f = fopen(argv[6], "r");
  if (!f) return 2;
  size_t cap = 1024;
  g_reqs = malloc(cap * sizeof *g_reqs);
  g_req_len = malloc(cap * sizeof *g_req_len);
  char *line = NULL;
  size_t lcap = 0;
  ssize_t ll;
  while ((ll = getline(&line, &lcap, f)) > 0) {
    while (ll && (line[ll - 1] == '\n' || line[ll - 1] == '\r')) line[--ll] = 0;
    if (!ll) continue;
    if ((size_t)g_nreq == cap) {
      cap *= 2;
      g_reqs = realloc(g_reqs, cap * sizeof *g_reqs);
      g_req_len = realloc(g_req_len, cap * sizeof *g_req_len);
    }
    char *r = malloc(ll + 96);
    int n = g_http ? snprintf(r, ll + 96, "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", line)
                   : snprintf(r, ll + 96, "%s\n", line);
    g_reqs[g_nreq] = r;
    g_req_len[g_nreq] = n;
    g_nreq++;
  }
  if (!g_nreq) return 2;
  pthread_t *th = malloc(conns * sizeof *th);
  g_lat = calloc(conns, sizeof *g_lat);
  g_nlat = calloc(conns, sizeof *g_nlat);
  for (long i = 0; i < conns; i++) pthread_create(&th[i], NULL, worker, (void *)i);
  usleep((useconds_t)(warm * 1e6));
  double t0 = now();
  atomic_store(&g_phase, 1);
  usleep((useconds_t)(run * 1e6));
  atomic_store(&g_phase, 2);
  double t1 = now();
  for (int i = 0; i < conns; i++) pthread_join(th[i], NULL);
  long long d = atomic_load(&g_done);
  long total = 0;
  for (int i = 0; i < conns; i++) total += g_nlat[i];
  uint32_t *all = malloc((total ? total : 1) * sizeof *all);
  long at = 0;
  for (int i = 0; i < conns; i++) {
    if (g_lat[i] && g_nlat[i]) memcpy(all + at, g_lat[i], g_nlat[i] * sizeof *all);
    at += g_nlat[i];
  }
  qsort(all, total, sizeof *all, cmp_u32);
  double p50 = total ? all[total / 2] / 10.0 : 0, p99 = total ? all[(long)(total * 0.99)] / 10.0 : 0;
  if (getenv("LT_DIST")) { double q[]={0.10,0.25,0.50,0.75,0.90,0.95,0.99,0.999}; for (int k=0;k<8;k++) printf("p%g=%.1f ", q[k]*100, total ? all[(long)(total*q[k])]/10.0 : 0); printf("\n"); }
  printf("%.0f %lld %lld %.1f %.1f\n", d / (t1 - t0), atomic_load(&g_err), d ? atomic_load(&g_bytes) / d : 0, p50, p99);
  return 0;
}
