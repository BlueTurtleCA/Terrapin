//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// terrapin_winhttp.h
//
// A minimal asynchronous WinHTTP transport for Terrapin's Windows builds.
// swift-corelibs-foundation's URLSession stalls uploads whose headers plus
// body exceed one ~64 KB socket send-buffer fill (swift-corelibs-foundation
// issue #5532: write readiness is never re-armed after the first
// WSAEWOULDBLOCK), which is exactly the shape of a grown chat-completions
// request. WinHTTP has its own I/O implementation and is unaffected, so this
// shim drives it in asynchronous mode and reports the response head and body
// chunks through callbacks.
//
// Threading: callbacks fire on WinHTTP worker threads and must not block.
// th_cancel is safe from any thread: from a thread that is itself inside one
// of this record's callbacks it latches the record terminal and returns at
// once (the shim's span-exit path performs the teardown); from any other
// thread it drains in-flight callbacks and closes the handles before
// returning. Once a cancel has latched the record terminal, no further user
// callbacks fire.
//

#ifndef TERRAPIN_WINHTTP_H
#define TERRAPIN_WINHTTP_H

#ifdef __cplusplus
extern "C" {
#endif

/* Failure codes for th_begin (WinHTTP's own ERROR_WINHTTP_* codes start at
   12000; these are the shim's). */
#define TH_ERR_INVALID_ARGUMENT 1001
#define TH_ERR_TOO_MANY_LIVE 1002

/* The callbacks a request reports through. on_done fires at most once, and
   never after th_cancel (the caller that cancels has already unwound). */
typedef struct {
    /* The response head arrived. `raw_headers` is a NUL-terminated UTF-8
       blob of "Name: Value\r\n" lines whose first line is the status line
       ("HTTP/1.1 200 OK"). Valid only for the duration of the call. */
    void (*on_head)(void *ctx, int status, const char *raw_headers);
    /* One body chunk. `bytes` points into a buffer owned by the shim; copy
       anything you need. Valid only for the duration of the call. */
    void (*on_chunk)(void *ctx, const unsigned char *bytes, unsigned int len);
    /* The request reached a terminal state: 0 means the response was read
       cleanly to the end, otherwise a WinHTTP ERROR_WINHTTP_* code (or a
       TH_ERR_* code). */
    void (*on_done)(void *ctx, int error_code);
} th_callbacks;

/* Opaque request record. Records are never freed: a WinHTTP callback can
   arrive after its request handle is closed, so the record outlives the
   handle to keep those callbacks safe to ignore. */
typedef struct th_request th_request;

/* Starts one asynchronous request.
   - `method`/`scheme`/`host`/`port`/`url_path`: the target. `url_path` is
     the percent-encoded path plus query, starting with "/" (pass "/" for no
     path). WinHTTP generates Host and Content-Length itself; the blob must
     not carry them.
   - `headers_blob`: UTF-8 "Name: Value\r\n" pairs, or NULL/"" for none.
   - `body`/`body_len`: the request body; it is copied internally (WinHTTP
     may re-read it for auth or redirect retries, and in async mode it reads
     after this call returns). May be NULL with length 0.
   - `head_timeout_ms`: bounds the resolve/connect/send phases and the wait
     for response headers. Body reads are never cut by it.
   Returns the request record, or NULL on failure (th_last_error then
   carries the reason: a WinHTTP error code or a TH_ERR_* code). */
th_request *th_begin(const char *method,
                     const char *scheme,
                     const char *host,
                     int port,
                     const char *url_path,
                     const char *headers_blob,
                     const unsigned char *body,
                     unsigned int body_len,
                     int head_timeout_ms,
                     th_callbacks callbacks,
                     void *ctx);

/* The failure code of the most recent failed th_begin on this thread. */
int th_last_error(void);

/* Requests cancellation from any thread. Closes the request (and its
   connect/session) and deregisters the record, so late WinHTTP callbacks
   find nothing to act on. Idempotent, and a no-op once the request reached
   a terminal state. Does not invoke on_done. */
void th_cancel(th_request *request);

#ifdef __cplusplus
}
#endif

#endif /* TERRAPIN_WINHTTP_H */