#include "curl_bridge.h"
#include <curl/curl.h>
#include <pthread.h>
#include <poll.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>

/* Shared DNS/connection/TLS-session cache across every easy handle, so
   concurrent proxy connections to the same Jellyfin host reuse lookups and
   handshakes instead of redoing them per-connection. libcurl nests locks of
   DIFFERENT types while sharing (e.g. holds CONNECT while taking DNS or
   SSL_SESSION), so this needs one mutex PER lock-data type, not one mutex
   for all of them — a single shared mutex self-deadlocks on the first
   transfer. */
static CURLSH *g_share = NULL;
static pthread_mutex_t g_share_locks[CURL_LOCK_DATA_LAST];

static void curl_bridge_share_lock(CURL *handle, curl_lock_data data, curl_lock_access access, void *userptr) {
    (void)handle; (void)access; (void)userptr;
    if (data >= 0 && data < CURL_LOCK_DATA_LAST) pthread_mutex_lock(&g_share_locks[data]);
}

static void curl_bridge_share_unlock(CURL *handle, curl_lock_data data, void *userptr) {
    (void)handle; (void)userptr;
    if (data >= 0 && data < CURL_LOCK_DATA_LAST) pthread_mutex_unlock(&g_share_locks[data]);
}

void curl_bridge_global_init(void) {
    curl_global_init(CURL_GLOBAL_ALL);
    for (int i = 0; i < CURL_LOCK_DATA_LAST; i++) {
        pthread_mutex_init(&g_share_locks[i], NULL);
    }
    g_share = curl_share_init();
    if (g_share) {
        curl_share_setopt(g_share, CURLSHOPT_LOCKFUNC, curl_bridge_share_lock);
        curl_share_setopt(g_share, CURLSHOPT_UNLOCKFUNC, curl_bridge_share_unlock);
        curl_share_setopt(g_share, CURLSHOPT_SHARE, CURL_LOCK_DATA_DNS);
        curl_share_setopt(g_share, CURLSHOPT_SHARE, CURL_LOCK_DATA_CONNECT);
        curl_share_setopt(g_share, CURLSHOPT_SHARE, CURL_LOCK_DATA_SSL_SESSION);
    }
}

CurlHandle curl_bridge_init(void) {
    CURL *e = curl_easy_init();
    if (e) {
        /* Required whenever curl_easy_perform runs off the main thread: with
           the synchronous resolver, libcurl times out DNS/connect via
           SIGALRM/alarm(); perform() racing across threads without this can
           hang up to the full timeout. */
        curl_easy_setopt(e, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(e, CURLOPT_CONNECTTIMEOUT, 15L);
        if (g_share) curl_easy_setopt(e, CURLOPT_SHARE, g_share);
    }
    return e;
}

void curl_bridge_cleanup(CurlHandle h) {
    curl_easy_cleanup(h);
}

void curl_bridge_set_url(CurlHandle h, const char *url) {
    curl_easy_setopt(h, CURLOPT_URL, url);
}

void curl_bridge_set_ssl_noverify(CurlHandle h) {
    curl_easy_setopt(h, CURLOPT_SSL_VERIFYPEER, 0L);
    curl_easy_setopt(h, CURLOPT_SSL_VERIFYHOST, 0L);
}

void curl_bridge_set_follow_redirects(CurlHandle h) {
    curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(h, CURLOPT_MAXREDIRS, 10L);
}

void curl_bridge_set_timeout(CurlHandle h, long secs) {
    curl_easy_setopt(h, CURLOPT_TIMEOUT, secs);
}

void curl_bridge_set_connect_timeout(CurlHandle h, long secs) {
    curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT, secs);
}

void curl_bridge_set_write_fn(CurlHandle h, CurlBridgeWriteFn fn, void *userdata) {
    curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, fn);
    curl_easy_setopt(h, CURLOPT_WRITEDATA, userdata);
}

void curl_bridge_set_progress_fn(CurlHandle h, CurlBridgeProgressFn fn, void *clientp) {
    curl_easy_setopt(h, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(h, CURLOPT_XFERINFOFUNCTION, fn);
    curl_easy_setopt(h, CURLOPT_XFERINFODATA, clientp);
}

void curl_bridge_set_header_fn(CurlHandle h, CurlBridgeWriteFn fn, void *userdata) {
    curl_easy_setopt(h, CURLOPT_HEADERFUNCTION, fn);
    curl_easy_setopt(h, CURLOPT_HEADERDATA, userdata);
}

/* POSTFIELDSIZE must be set before COPYPOSTFIELDS so curl copies exactly len
   bytes (the body is not NUL-terminated). COPYPOSTFIELDS also switches the
   method to POST and takes its own copy, so the caller's buffer can be freed
   immediately after this call. */
void curl_bridge_set_post_body(CurlHandle h, const void *body, long len) {
    curl_easy_setopt(h, CURLOPT_POSTFIELDSIZE, len);
    curl_easy_setopt(h, CURLOPT_COPYPOSTFIELDS, body);
}

void *curl_bridge_headers_append(void *list, const char *header) {
    return curl_slist_append((struct curl_slist *)list, header);
}

void curl_bridge_set_headers(CurlHandle h, void *list) {
    curl_easy_setopt(h, CURLOPT_HTTPHEADER, (struct curl_slist *)list);
}

void curl_bridge_headers_free(void *list) {
    curl_slist_free_all((struct curl_slist *)list);
}

/* POST goes through curl's own POST mode with an empty body, so it carries the
   Content-Length: 0 servers expect (POSTFIELDS NULL would read the body from stdin
   instead). Any other method only changes the request line. */
void curl_bridge_set_bodyless_method(CurlHandle h, const char *method) {
    if (strcmp(method, "POST") == 0) {
        curl_easy_setopt(h, CURLOPT_POSTFIELDSIZE, 0L);
        curl_easy_setopt(h, CURLOPT_POSTFIELDS, "");
    } else {
        curl_easy_setopt(h, CURLOPT_CUSTOMREQUEST, method);
    }
}

/* --- Raw TLS socket mode (Chromecast CASTV2) --- */

static int curl_bridge_active_fd(CURL *e) {
    curl_socket_t sock = CURL_SOCKET_BAD;
    if (curl_easy_getinfo(e, CURLINFO_ACTIVESOCKET, &sock) != CURLE_OK) return -1;
    if (sock == CURL_SOCKET_BAD) return -1;
    return (int)sock;
}

static int curl_bridge_poll(int fd, short events, long timeout_ms) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = events;
    pfd.revents = 0;
    int r = poll(&pfd, 1, (int)timeout_ms);
    if (r < 0) return -1;
    if (r == 0) return 0;
    return 1;
}

int curl_bridge_connect_only(CurlHandle h, const char *host, long port) {
    CURL *e = (CURL *)h;
    /* A Chromecast presents a self-signed device cert — don't verify. */
    curl_easy_setopt(e, CURLOPT_SSL_VERIFYPEER, 0L);
    curl_easy_setopt(e, CURLOPT_SSL_VERIFYHOST, 0L);
    curl_easy_setopt(e, CURLOPT_URL, host);
    curl_easy_setopt(e, CURLOPT_PORT, port);
    /* Force a TLS layer even though the bare host carries no https scheme. */
    curl_easy_setopt(e, CURLOPT_DEFAULT_PROTOCOL, "https");
    curl_easy_setopt(e, CURLOPT_USE_SSL, (long)CURLUSESSL_ALL);
    /* CONNECT_ONLY = DNS + TCP + TLS handshake, then stop and expose the socket. */
    curl_easy_setopt(e, CURLOPT_CONNECT_ONLY, 1L);
    return (int)curl_easy_perform(e);
}

long curl_bridge_send(CurlHandle h, const void *buf, long len) {
    CURL *e = (CURL *)h;
    const char *p = (const char *)buf;
    long remaining = len;
    while (remaining > 0) {
        size_t sent = 0;
        CURLcode rc = curl_easy_send(e, p, (size_t)remaining, &sent);
        if (rc == CURLE_OK) {
            p += sent;
            remaining -= (long)sent;
        } else if (rc == CURLE_AGAIN) {
            int fd = curl_bridge_active_fd(e);
            if (fd < 0) return -1;
            if (curl_bridge_poll(fd, POLLOUT, 15000) <= 0) return -1;   /* timeout or poll error */
        } else {
            return -1;
        }
    }
    return len;
}

long curl_bridge_recv(CurlHandle h, void *buf, long len, long timeout_ms) {
    return curl_bridge_recv_or_wake(h, buf, len, timeout_ms, -1);
}

long curl_bridge_recv_or_wake(CurlHandle h, void *buf, long len, long timeout_ms, int wake_fd) {
    CURL *e = (CURL *)h;
    int fd = curl_bridge_active_fd(e);
    if (fd < 0) return -1;
    /* Wait first so we don't spin — curl_easy_recv would just return CURLE_AGAIN. */
    struct pollfd pfd[2];
    pfd[0].fd = fd;      pfd[0].events = POLLIN; pfd[0].revents = 0;
    pfd[1].fd = wake_fd; pfd[1].events = POLLIN; pfd[1].revents = 0;
    int w = poll(pfd, wake_fd >= 0 ? 2 : 1, (int)timeout_ms);
    if (w < 0) return -1;
    if (w == 0) return 0;   /* timeout, no data */
    if (wake_fd >= 0 && pfd[1].revents != 0) {
        char drain[64];
        while (read(wake_fd, drain, sizeof drain) > 0) {}
    }
    if (pfd[0].revents == 0) return 0;   /* only woken */
    size_t got = 0;
    CURLcode rc = curl_easy_recv(e, buf, (size_t)len, &got);
    if (rc == CURLE_OK) {
        return (got == 0) ? -1 : (long)got;   /* 0 bytes on a readable socket = peer closed */
    }
    if (rc == CURLE_AGAIN) return 0;   /* readable flag was stale — treat as timeout */
    return -1;
}

int curl_bridge_wake_pipe(int *read_fd, int *write_fd) {
    int fds[2];
    *read_fd = -1;
    *write_fd = -1;
    if (pipe(fds) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(fds[i], F_SETFL, fcntl(fds[i], F_GETFL) | O_NONBLOCK);
        fcntl(fds[i], F_SETFD, FD_CLOEXEC);
    }
    *read_fd = fds[0];
    *write_fd = fds[1];
    return 0;
}

void curl_bridge_wake(int fd) {
    if (fd < 0) return;
    char b = 1;
    (void)write(fd, &b, 1);
}

void curl_bridge_fd_close(int fd) {
    if (fd >= 0) close(fd);
}

int curl_bridge_perform(CurlHandle h) {
    return (int)curl_easy_perform(h);
}

long curl_bridge_response_code(CurlHandle h) {
    long code = 0;
    curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &code);
    return code;
}

const char *curl_bridge_effective_url(CurlHandle h) {
    char *url = NULL;
    curl_easy_getinfo(h, CURLINFO_EFFECTIVE_URL, &url);
    return url;
}

const char *curl_bridge_strerror(int code) {
    return curl_easy_strerror((CURLcode)code);
}
