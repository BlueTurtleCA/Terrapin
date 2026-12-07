//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// terrapin_winhttp.c
//
// Implementation of the asynchronous WinHTTP transport declared in
// terrapin_winhttp.h — that header is the contract this file fulfils
// (callback rules, error codes, lifetime guarantees).
//
// The async flow, per the WinHTTP documentation:
//
//   WinHttpSendRequest           (returns at once; session opened with
//                                WINHTTP_FLAG_ASYNC)
//     -> SENDREQUEST_COMPLETE    (request fully uploaded)
//     -> WinHttpReceiveResponse  (returns at once; may dispatch
//                                HEADERS_AVAILABLE inline on this thread)
//     -> HEADERS_AVAILABLE       (query status + raw headers, deliver on_head)
//     -> WinHttpQueryDataAvailable (async availability probe; the first one
//                                is deferred until ReceiveResponse unwinds)
//     -> DATA_AVAILABLE(n)       (n bytes buffered — read min(n, 64 KB))
//     -> READ_COMPLETE(m)        (deliver on_chunk, then probe again)
//     -> DATA_AVAILABLE(0), READ_COMPLETE(0), or REQUEST_ERROR with
//                                ERROR_HANDLE_EOF   (end of body — on_done(0))
//
// Reads are sized to the advertised availability on purpose: a blind
// fixed-size read was measured to batch the whole body to end-of-response,
// which would stall live SSE streams until they finish. Probing per
// availability delivers chunks as they arrive.
//
// Documentation constraints honoured here:
//
// - No other async function may run before SENDREQUEST_COMPLETE (anything
//   earlier fails with ERROR_WINHTTP_INCORRECT_HANDLE_STATE). ReceiveResponse
//   is therefore issued only from SENDREQUEST_COMPLETE, and the first
//   availability probe only after HEADERS_AVAILABLE — and only once
//   ReceiveResponse has actually unwound (it may still be on the stack when
//   HEADERS_AVAILABLE is dispatched inline).
// - WinHttpQueryHeaders is synchronous even in async mode, so calling it from
//   inside a status callback is safe.
// - WinHTTP may dispatch a status notification synchronously on the calling
//   thread from inside WinHttpReceiveResponse (measured: HEADERS_AVAILABLE
//   arrives within ReceiveResponse when it is called from the
//   SENDREQUEST_COMPLETE callback). The record lock is therefore never held
//   across a WinHTTP call or a user callback; concurrency is governed by the
//   reentrant "busy" span counter and the terminal latch instead (see the
//   Termination protocol below).
// - The lpOptional body buffer must stay valid until the request handle is
//   closed (natural end) — or, when the app aborts via WinHttpCloseHandle,
//   until WinHTTP reports REQUEST_ERROR/ERROR_WINHTTP_OPERATION_CANCELLED.
//   The body copy is freed after the handles close on the natural path, and
//   deferred to that acknowledgement on the cancel path (if the ack never
//   arrives the copy leaks — bounded, and consistent with the header's
//   "records outlive handles" rule).
// - Status callbacks run on WinHTTP worker threads and must not block: user
//   callbacks are invoked outside the record lock, and handles are only
//   closed once no span is in flight, so a concurrent th_cancel can never
//   close a handle out from under an in-flight WinHTTP call.
//

#include "terrapin_winhttp.h"

#include <windows.h>
#include <winhttp.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

/* Diagnostics: compile with -DTH_DEBUG to trace every step and notification.
   Inert in shipped builds. */
#ifdef TH_DEBUG
#define TH_LOG(...) fprintf(stderr, __VA_ARGS__)
#else
#define TH_LOG(...) ((void)0)
#endif

/* Size of the buffer async body reads are delivered into. */
#define TH_READ_BUFFER_SIZE 65536

/* opState values: which read-loop operation is in flight. */
#define TH_OP_IDLE 0
#define TH_OP_QUERY 1
#define TH_OP_READ 2

/* Cap on concurrent live requests (TH_ERR_TOO_MANY_LIVE beyond it). Terrapin
   runs a handful of requests at most; this only guards against a runaway loop. */
#define TH_MAX_LIVE_REQUESTS 256

/* ---------------------------------------------------------------------- */
/* Record                                                                  */
/* ---------------------------------------------------------------------- */

struct th_request {
    /* 0 = live, 1 = terminal (finished or cancelled). One-way latch, set
       exactly once by th_retire. Guarded by `lock`. */
    LONG terminal;
    /* Number of "spans" in flight — regions where this record's WinHTTP
       handles are being used or a user callback is being delivered. The
       counter is reentrant: WinHTTP may dispatch a notification inline on
       the calling thread (measured), so nested notifications nest spans.
       Guarded by `lock`. Invariants: handles are closed only when busy == 0
       (no WinHTTP frame on any stack), and th_cancel drains busy to 0
       before closing, so no user callback can fire after th_cancel returns. */
    LONG busy;
    /* Thread id owning the outermost active span; 0 when no span is in
       flight. Lets th_cancel detect being called from inside its own
       callback (where draining would self-deadlock) and defer the close to
       the span-exit path. Guarded by `lock`. */
    DWORD_PTR spanOwner;
    SRWLOCK lock;

    HINTERNET hSession;
    HINTERNET hConnect;
    HINTERNET hRequest;

    th_callbacks callbacks;
    void *ctx;

    int headDelivered;       /* set under lock before on_head is invoked */
    unsigned char *bodyCopy; /* owned copy of the request body (see header
                                comment for when it may be freed) */
    unsigned int bodyLen;
    int awaitingCancelAck;   /* bodyCopy must stay valid until the
                                ERROR_WINHTTP_OPERATION_CANCELLED ack */

    unsigned char readBuf[TH_READ_BUFFER_SIZE];
    /* Availability-driven read loop state (see th_kick_query). MSDN requires
       WinHttpReceiveResponse to have completed before reading, but
       HEADERS_AVAILABLE may be dispatched inline inside ReceiveResponse;
       respReturned marks that the receive has unwound, and kickPending that
       on_head was delivered — the first availability probe waits on
       respReturned. opState tracks the in-flight async operation. Guarded
       by `lock`. */
    int respReturned;
    int kickPending;
    int opState;        /* TH_OP_IDLE / TH_OP_QUERY / TH_OP_READ */
    DWORD availScratch; /* out-param slot for WinHttpQueryDataAvailable */
};

/* Live-request counter backing TH_ERR_TOO_MANY_LIVE. */
static LONG g_liveCount = 0;

/* Per-thread storage for the failure code of the most recent failed
   th_begin (the contract says "on this thread", hence the TLS). */
__declspec(thread) static int g_thLastError = 0;

int th_last_error(void) {
    return g_thLastError;
}

/* ---------------------------------------------------------------------- */
/* Small helpers                                                           */
/* ---------------------------------------------------------------------- */

/* UTF-8 -> NUL-terminated UTF-16 in a malloc'd buffer (WinHTTP is a
   wide-character API). NULL for NULL input or conversion failure. */
static wchar_t *th_widen(const char *utf8) {
    int chars;
    wchar_t *wide;
    if (!utf8) {
        return NULL;
    }
    chars = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    if (chars <= 0) {
        return NULL;
    }
    wide = (wchar_t *)malloc((size_t)chars * sizeof(wchar_t));
    if (!wide) {
        return NULL;
    }
    if (MultiByteToWideChar(CP_UTF8, 0, utf8, -1, wide, chars) != chars) {
        free(wide);
        return NULL;
    }
    return wide;
}

/* NUL-terminated UTF-16 -> NUL-terminated UTF-8 in a malloc'd buffer. */
static char *th_narrow(const wchar_t *wide) {
    int chars;
    char *utf8;
    if (!wide) {
        return NULL;
    }
    chars = WideCharToMultiByte(CP_UTF8, 0, wide, -1, NULL, 0, NULL, NULL);
    if (chars <= 0) {
        return NULL;
    }
    utf8 = (char *)malloc((size_t)chars);
    if (!utf8) {
        return NULL;
    }
    if (WideCharToMultiByte(CP_UTF8, 0, wide, -1, utf8, chars, NULL, NULL) != chars) {
        free(utf8);
        return NULL;
    }
    return utf8;
}

/* Loopback targets get a NO_PROXY session so a system proxy/PAC can never
   hijack local AI servers. The host is compared as given; bracketed IPv6
   literals ("[::1]") are normalised by the caller (the Swift layer), which
   decides what WinHttpConnect accepts for IPv6. */
static int th_is_loopback_host(const char *host) {
    if (!host) {
        return 0;
    }
    if (_stricmp(host, "localhost") == 0) {
        return 1;
    }
    if (_strnicmp(host, "127.", 4) == 0) { /* 127.0.0.0/8 */
        return 1;
    }
    if (strcmp(host, "::1") == 0 || strcmp(host, "[::1]") == 0) {
        return 1;
    }
    return 0;
}

/* ---------------------------------------------------------------------- */
/* Termination protocol                                                   */
/* ---------------------------------------------------------------------- */

/* Lifecycle is governed by three rules:

   1. `lock` is never held across a WinHTTP call or a user callback —
      WinHTTP may dispatch a status notification synchronously on the
      calling thread (measured), and a non-reentrant lock held across the
      call would self-deadlock.

   2. Handle use and callback delivery happen inside a *span* (busy > 0).
      WinHttpCloseHandle is only called when busy == 0, i.e. when no
      WinHTTP frame is on any thread's stack and no user callback is in
      flight.

   3. The terminal latch is one-way (th_retire), and the close is exactly
      once (th_close_and_release NULLs the handles under the lock, so the
      first of {outermost span exit, th_cancel} to grab them owns the
      close). */

/* Latch the record terminal and record the body's fate. Does NOT close
   handles — that is th_close_and_release's job, run when no span is in
   flight. `freeBody` 1 = natural end (the closer frees the body copy once
   the handles are closed, satisfying the MSDN lpOptional rule); 0 = cancel
   (the body copy survives until WinHTTP acknowledges the abort with
   ERROR_WINHTTP_OPERATION_CANCELLED; the acknowledgement handler frees it
   then — if the ack never arrives the copy leaks, bounded and documented).
   Returns 1 if this call won the latch, 0 if the record was already
   terminal (the loser of the race stays out of the way). */
static int th_retire(th_request *req, int freeBody) {
    AcquireSRWLockExclusive(&req->lock);
    if (req->terminal) {
        ReleaseSRWLockExclusive(&req->lock);
        return 0;
    }
    req->terminal = 1;
    if (!freeBody) {
        req->awaitingCancelAck = 1;
    }
    ReleaseSRWLockExclusive(&req->lock);
    TH_LOG("  [retire] live -> terminal (freeBody=%d)\n", freeBody);
    return 1;
}

/* Ends the request naturally: latch, then report `errorCode` through
   on_done (0 = clean end). Must be called in span context — on_done is
   delivered inside the span, so a concurrent th_cancel (which drains busy)
   cannot return while the report is in flight. Only the latch winner
   reports; the terminal latch guarantees at-most-one on_done across every
   end path (EOF read, error path, cancel race). The handles and body copy
   are closed/freed by the span-exit path once the outermost span ends. */
static void th_finish(th_request *req, int errorCode) {
    th_callbacks callbacks = req->callbacks; /* immutable after th_begin */
    void *ctx = req->ctx;

    if (!th_retire(req, 1)) {
        return;
    }
    TH_LOG("  [finish] code=%d\n", errorCode);
    callbacks.on_done(ctx, errorCode);
}

/* Grab any pending handles under the lock and close them, freeing the body
   copy unless it is deferred to the cancel acknowledgement. Call only when
   no span is in flight (busy == 0), so no WinHTTP frame or user callback
   can be running. Exactly-once is enforced by NULLing the handles under
   the lock: the first caller to grab them closes; later callers no-op. */
static void th_close_and_release(th_request *req) {
    HINTERNET hSession = NULL, hConnect = NULL, hRequest = NULL;
    unsigned char *body = NULL;

    AcquireSRWLockExclusive(&req->lock);
    if (req->hSession || req->hConnect || req->hRequest) {
        hSession = req->hSession;
        hConnect = req->hConnect;
        hRequest = req->hRequest;
        req->hSession = NULL;
        req->hConnect = NULL;
        req->hRequest = NULL;
        if (!req->awaitingCancelAck) {
            body = req->bodyCopy;
            req->bodyCopy = NULL;
        }
    }
    ReleaseSRWLockExclusive(&req->lock);

    if (hRequest || hConnect || hSession) {
        TH_LOG("  [close] handles closed (body %s)\n",
               body ? "freed" : "deferred");
        InterlockedDecrement(&g_liveCount);
        if (hRequest) {
            WinHttpCloseHandle(hRequest);
        }
        if (hConnect) {
            WinHttpCloseHandle(hConnect);
        }
        if (hSession) {
            WinHttpCloseHandle(hSession);
        }
        if (body) {
            free(body);
        }
    }
}

/* Enter a span. Returns 0 on success — the caller MUST eventually call
   th_span_leave — or 1 if the record is already terminal (the caller must
   then touch neither the handles nor the callbacks). */
static int th_span_enter(th_request *req) {
    int ok = 0;
    AcquireSRWLockExclusive(&req->lock);
    if (!req->terminal) {
        if (req->busy == 0) {
            req->spanOwner = (DWORD_PTR)GetCurrentThreadId();
        }
        req->busy++;
        ok = 1;
    }
    ReleaseSRWLockExclusive(&req->lock);
    return !ok;
}

/* Leave a span. When the outermost span ends on a terminal record, the
   handles (if still pending) are closed and the body released here — the
   last WinHTTP frame has unwound by now, so closing is safe. */
static void th_span_leave(th_request *req) {
    int doClose;
    AcquireSRWLockExclusive(&req->lock);
    req->busy--;
    doClose = (req->busy == 0 && req->terminal);
    if (req->busy == 0) {
        req->spanOwner = 0;
    }
    ReleaseSRWLockExclusive(&req->lock);
    if (doClose) {
        th_close_and_release(req);
    }
}

/* ---------------------------------------------------------------------- */
/* Status callback (fires on WinHTTP worker threads)                      */
/* ---------------------------------------------------------------------- */

/* Kicks the next availability probe. The read loop is self-sustaining:
   probe -> DATA_AVAILABLE(n) -> read min(n, buffer) -> READ_COMPLETE ->
   probe again. MSDN: an async WinHttpQueryDataAvailable completes when
   data is available (the count rides the DATA_AVAILABLE notification's
   lpStatusInfo) or with ERROR_HANDLE_EOF. Call in span context. */
static void th_kick_query(th_request *req) {
    AcquireSRWLockExclusive(&req->lock);
    if (req->terminal || req->opState != TH_OP_IDLE) {
        ReleaseSRWLockExclusive(&req->lock);
        return;
    }
    req->opState = TH_OP_QUERY;
    ReleaseSRWLockExclusive(&req->lock);

    req->availScratch = 0;
    if (!WinHttpQueryDataAvailable(req->hRequest, &req->availScratch)) {
        int err = (int)GetLastError();
        TH_LOG("  [kick] QueryDataAvailable FAILED err=%d\n", err);
        AcquireSRWLockExclusive(&req->lock);
        req->opState = TH_OP_IDLE;
        ReleaseSRWLockExclusive(&req->lock);
        th_finish(req, err);
    }
}

/* Runs the first availability probe once it is safe: MSDN requires
   WinHttpReceiveResponse to have completed before reading, but
   HEADERS_AVAILABLE may be dispatched inline inside ReceiveResponse (while
   it is still on the stack). When that happens the probe is deferred to
   the SENDREQUEST_COMPLETE handler, which runs the moment ReceiveResponse
   unwinds. Call in span context. */
static void th_kick_if_ready(th_request *req) {
    int go = 0;
    AcquireSRWLockExclusive(&req->lock);
    if (!req->terminal && req->respReturned && req->kickPending) {
        req->kickPending = 0;
        go = 1;
    }
    ReleaseSRWLockExclusive(&req->lock);
    if (go) {
        TH_LOG("  [kick] first probe\n");
        th_kick_query(req);
    }
}

static void CALLBACK th_status_callback(HINTERNET hInternet, DWORD_PTR dwContext,
                                        DWORD dwStatus, LPVOID lpStatusInfo,
                                        DWORD dwStatusInfoLength) {
    th_request *req = (th_request *)dwContext;
    TH_LOG("  [cb] notification 0x%08X ctx=%p infoLen=%u\n",
           (unsigned)dwStatus, (void *)dwContext, (unsigned)dwStatusInfoLength);
    if (!req) {
        return;
    }

    /* Cancel acknowledgements are the one notification that must be
       processed on a terminal record — the record was terminalised by the
       cancel itself — and they touch neither handles nor callbacks, so
       they bypass the span gate below. */
    if (dwStatus == WINHTTP_CALLBACK_STATUS_REQUEST_ERROR && lpStatusInfo) {
        WINHTTP_ASYNC_RESULT *result = (WINHTTP_ASYNC_RESULT *)lpStatusInfo;
        if (result->dwError == ERROR_WINHTTP_OPERATION_CANCELLED) {
            unsigned char *body;
            TH_LOG("  [ack] operation cancelled — releasing deferred body\n");
            AcquireSRWLockExclusive(&req->lock);
            body = req->bodyCopy;
            req->bodyCopy = NULL;
            req->awaitingCancelAck = 0;
            ReleaseSRWLockExclusive(&req->lock);
            if (body) {
                free(body);
            }
            return;
        }
    }

    /* Wrap the rest in a span: handle use and callback delivery inside are
       then safe against a concurrent th_cancel (which drains busy before
       closing), and the span counter is reentrant, so notifications WinHTTP
       dispatches inline on this thread (measured: HEADERS_AVAILABLE inside
       ReceiveResponse) nest cleanly. */
    if (th_span_enter(req)) {
        return; /* terminal — cancel or finish already owns this record */
    }

    switch (dwStatus) {

    case WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE: {
        /* Request fully uploaded — now (and only now) may the response
           receive be started. ReceiveResponse returns at once in async
           mode; HEADERS_AVAILABLE is what follows — possibly inline on
           this very thread, inside the call below (the reentrant span
           counter makes that nesting safe). */
        BOOL ok;
        DWORD err;
        TH_LOG("  [send-complete] calling ReceiveResponse\n");
        ok = WinHttpReceiveResponse(req->hRequest, NULL);
        err = ok ? 0 : GetLastError();
        TH_LOG("  [send-complete] ReceiveResponse -> %d (err=%lu)\n",
               (int)ok, (unsigned long)err);
        if (!ok) {
            th_finish(req, (int)err);
            break;
        }
        /* ReceiveResponse has now unwound — the first availability probe
           (if it was deferred because HEADERS_AVAILABLE was dispatched
           inline) may run. */
        AcquireSRWLockExclusive(&req->lock);
        req->respReturned = 1;
        ReleaseSRWLockExclusive(&req->lock);
        th_kick_if_ready(req);
        break;
    }

    case WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE: {
        BOOL ok;
        DWORD status = 0;
        DWORD statusSize = sizeof(status);
        DWORD capBytes = 0;
        DWORD lenBytes = 0;
        wchar_t *wideHeaders = NULL;
        char *utf8Headers = NULL;
        th_callbacks callbacks;
        void *ctx;

        TH_LOG("  [headers] entered case\n");

        /* Status code (a DWORD, thanks to WINHTTP_QUERY_FLAG_NUMBER). */
        ok = WinHttpQueryHeaders(req->hRequest,
                                 WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                                 WINHTTP_HEADER_NAME_BY_INDEX,
                                 &status, &statusSize, WINHTTP_NO_HEADER_INDEX);
        TH_LOG("  [headers] status query -> %d (status=%lu)\n",
               (int)ok, (unsigned long)status);
        if (!ok) {
            th_finish(req, (int)GetLastError());
            break;
        }

        /* Raw headers: size first (the NULL-buffer call returns FALSE with
           ERROR_INSUFFICIENT_BUFFER and the required size in bytes), then
           fill. QueryHeaders is synchronous even in async mode. */
        WinHttpQueryHeaders(req->hRequest, WINHTTP_QUERY_RAW_HEADERS_CRLF,
                            WINHTTP_HEADER_NAME_BY_INDEX, NULL, &capBytes,
                            WINHTTP_NO_HEADER_INDEX);
        TH_LOG("  [headers] size query capBytes=%lu\n", (unsigned long)capBytes);
        if (capBytes == 0) {
            /* A valid response always carries at least the status line. */
            th_finish(req, ERROR_WINHTTP_INVALID_SERVER_RESPONSE);
            break;
        }
        wideHeaders = (wchar_t *)malloc((size_t)capBytes + sizeof(wchar_t));
        if (!wideHeaders) {
            th_finish(req, ERROR_OUTOFMEMORY);
            break;
        }
        lenBytes = capBytes + (DWORD)sizeof(wchar_t);
        ok = WinHttpQueryHeaders(req->hRequest, WINHTTP_QUERY_RAW_HEADERS_CRLF,
                                 WINHTTP_HEADER_NAME_BY_INDEX, wideHeaders,
                                 &lenBytes, WINHTTP_NO_HEADER_INDEX);
        TH_LOG("  [headers] fill query -> %d (%lu bytes)\n",
               (int)ok, (unsigned long)lenBytes);
        if (!ok) {
            DWORD err = GetLastError();
            free(wideHeaders);
            th_finish(req, (int)err);
            break;
        }
        /* Convert to the UTF-8 blob the contract promises (valid only for
           the duration of the on_head call). */
        utf8Headers = th_narrow(wideHeaders);
        free(wideHeaders);
        if (!utf8Headers) {
            th_finish(req, ERROR_OUTOFMEMORY);
            break;
        }

        /* Latch headDelivered and copy the callback table under the lock;
           deliver on_head with the lock released (user code must never run
           under it). A second HEADERS_AVAILABLE (e.g. after an internal
           redirect) must not deliver a second head. */
        AcquireSRWLockExclusive(&req->lock);
        if (req->terminal || req->headDelivered) {
            ReleaseSRWLockExclusive(&req->lock);
            free(utf8Headers);
            break;
        }
        req->headDelivered = 1;
        callbacks = req->callbacks;
        ctx = req->ctx;
        ReleaseSRWLockExclusive(&req->lock);

        TH_LOG("  [headers] calling on_head (status=%lu)\n",
               (unsigned long)status);
        callbacks.on_head(ctx, (int)status, utf8Headers);
        free(utf8Headers);
        TH_LOG("  [headers] on_head returned\n");

        /* Arm the first availability probe. It cannot necessarily run
           here: this notification may have been dispatched inline inside
           ReceiveResponse, which has not returned yet (MSDN: the receive
           must have completed before reading). th_kick_if_ready runs it
           now when safe, or the SENDREQUEST_COMPLETE handler does the
           moment ReceiveResponse unwinds. It also re-checks the terminal
           state (a cancel may have landed during on_head). */
        AcquireSRWLockExclusive(&req->lock);
        if (!req->terminal) {
            req->kickPending = 1;
        }
        ReleaseSRWLockExclusive(&req->lock);
        th_kick_if_ready(req);
        break;
    }

    case WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE: {
        /* Completion of an availability probe: lpStatusInfo points at a
           DWORD with the number of bytes buffered (MSDN). Read exactly
           what was advertised — sized reads complete per arrival, which
           is what keeps live streams incremental. */
        DWORD avail = lpStatusInfo ? *(const DWORD *)lpStatusInfo : 0;
        TH_LOG("  [avail] data available n=%lu\n", (unsigned long)avail);
        if (!lpStatusInfo) {
            break; /* malformed notification — ignore */
        }
        if (avail == 0) {
            /* The probe completed with nothing buffered: end of response.
               (REQUEST_ERROR/ERROR_HANDLE_EOF is the alternate signal;
               the terminal latch dedupes.) */
            th_finish(req, 0);
            break;
        }
        {
            int issue = 0;
            AcquireSRWLockExclusive(&req->lock);
            if (!req->terminal && req->opState != TH_OP_READ) {
                req->opState = TH_OP_READ;
                issue = 1;
            }
            ReleaseSRWLockExclusive(&req->lock);
            if (issue) {
                DWORD n = (avail > (DWORD)TH_READ_BUFFER_SIZE)
                              ? (DWORD)TH_READ_BUFFER_SIZE
                              : avail;
                /* MSDN: in async mode lpdwNumberOfBytesRead must be NULL
                   (passing a pointer risks a memory fault); the count
                   arrives as dwStatusInfoLength on READ_COMPLETE, and the
                   data lands in the buffer passed here. */
                if (!WinHttpReadData(req->hRequest, req->readBuf, n, NULL)) {
                    int err = (int)GetLastError();
                    TH_LOG("  [avail] ReadData FAILED err=%d\n", err);
                    AcquireSRWLockExclusive(&req->lock);
                    req->opState = TH_OP_IDLE;
                    ReleaseSRWLockExclusive(&req->lock);
                    th_finish(req, err);
                }
            }
            /* opState == TH_OP_READ: a read is already in flight; its
               completion re-probes, so nothing is lost. */
        }
        break;
    }

    case WINHTTP_CALLBACK_STATUS_READ_COMPLETE: {
        /* In async mode the byte count arrives as dwStatusInfoLength (MSDN:
           lpdwNumberOfBytesRead must be NULL in async mode); zero means
           end of response. The data itself landed in the buffer passed to
           WinHttpReadData. */
        DWORD n = dwStatusInfoLength;
        TH_LOG("  [read] complete, n=%lu info=%p buf=%p first=%02X%02X%02X%02X\n",
               (unsigned long)n, lpStatusInfo, (void *)req->readBuf,
               req->readBuf[0], req->readBuf[1], req->readBuf[2],
               req->readBuf[3]);

        if (n > 0) {
            req->callbacks.on_chunk(req->ctx, req->readBuf, n);
            /* Chunk delivered — probe for the next one (self-sustaining
               loop). The probe is skipped if the record went terminal
               during on_chunk (a cancel may have landed). */
            AcquireSRWLockExclusive(&req->lock);
            req->opState = TH_OP_IDLE;
            ReleaseSRWLockExclusive(&req->lock);
            th_kick_query(req);
        } else {
            /* End of body (dwStatusInfoLength == 0 per MSDN). (Some WinHTTP
               versions report the end through REQUEST_ERROR/ERROR_HANDLE_EOF
               instead; both paths end here exactly once thanks to the
               terminal latch.) */
            th_finish(req, 0);
        }
        break;
    }

    case WINHTTP_CALLBACK_STATUS_REQUEST_ERROR: {
        WINHTTP_ASYNC_RESULT *result = (WINHTTP_ASYNC_RESULT *)lpStatusInfo;
        if (!result) {
            break;
        }
        TH_LOG("  [error] async result=%lu error=%lu\n",
               (unsigned long)result->dwResult, (unsigned long)result->dwError);
        /* (ERROR_WINHTTP_OPERATION_CANCELLED acks never reach here — they
           are handled above the span gate, since they must be processed on
           an already-terminal record.) */
        if (result->dwError == ERROR_HANDLE_EOF) {
            /* Clean end of response (any operation: read or probe). */
            th_finish(req, 0);
            break;
        }
        th_finish(req, (int)result->dwError);
        break;
    }

    default:
        /* Notifications that are not registered (resolution, connecting,
           proxy detection, redirects, ...) need no action. */
        break;
    }

    th_span_leave(req);
}

/* ---------------------------------------------------------------------- */
/* Public API                                                             */
/* ---------------------------------------------------------------------- */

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
                     void *ctx) {
    int isHttps;
    wchar_t *wMethod = NULL, *wHost = NULL, *wPath = NULL, *wHeaders = NULL;
    th_request *req;

    g_thLastError = 0;

    /* ---- Validation ---------------------------------------------------- */
    if (!method || !scheme || !host || !url_path) {
        g_thLastError = TH_ERR_INVALID_ARGUMENT;
        return NULL;
    }
    isHttps = (strcmp(scheme, "https") == 0);
    if (!isHttps && strcmp(scheme, "http") != 0) {
        g_thLastError = TH_ERR_INVALID_ARGUMENT;
        return NULL;
    }
    if (port < 1 || port > 65535) {
        g_thLastError = TH_ERR_INVALID_ARGUMENT;
        return NULL;
    }
    if (body_len > 0 && !body) {
        g_thLastError = TH_ERR_INVALID_ARGUMENT;
        return NULL;
    }
    if (head_timeout_ms < 0) {
        g_thLastError = TH_ERR_INVALID_ARGUMENT;
        return NULL;
    }

    /* ---- Live cap ------------------------------------------------------ */
    if (InterlockedIncrement(&g_liveCount) > TH_MAX_LIVE_REQUESTS) {
        InterlockedDecrement(&g_liveCount);
        g_thLastError = TH_ERR_TOO_MANY_LIVE;
        return NULL;
    }

    req = (th_request *)calloc(1, sizeof(th_request));
    if (!req) {
        InterlockedDecrement(&g_liveCount);
        g_thLastError = ERROR_OUTOFMEMORY;
        return NULL;
    }
    InitializeSRWLock(&req->lock);
    req->callbacks = callbacks;
    req->ctx = ctx;

    /* ---- Wide-string conversion (WinHTTP is wide-character) ------------ */
    wMethod = th_widen(method);
    wHost = th_widen(host);
    wPath = th_widen(url_path);
    if (headers_blob && headers_blob[0]) {
        wHeaders = th_widen(headers_blob);
        if (!wHeaders) {
            g_thLastError = ERROR_INVALID_PARAMETER;
            goto fail;
        }
    }
    if (!wMethod || !wHost || !wPath) {
        g_thLastError = ERROR_INVALID_PARAMETER;
        goto fail;
    }

    /* ---- Body copy ------------------------------------------------------
       WinHTTP may re-read lpOptional (auth challenges, redirects) and in
       async mode reads it after this call returns, so the caller's buffer
       must not be referenced. */
    if (body_len > 0) {
        req->bodyCopy = (unsigned char *)malloc(body_len);
        if (!req->bodyCopy) {
            g_thLastError = ERROR_OUTOFMEMORY;
            goto fail;
        }
        memcpy(req->bodyCopy, body, body_len);
        req->bodyLen = body_len;
    }

    /* ---- Handles --------------------------------------------------------
       One session per request: clean isolation, and the proxy choice
       (loopback vs system) is per-request. WINHTTP_FLAG_ASYNC makes every
       operation on the session asynchronous. No agent string: Terrapin's
       callers set their own User-Agent, and WinHTTP adds none of its own. */
    {
        DWORD accessType = th_is_loopback_host(host)
                               ? WINHTTP_ACCESS_TYPE_NO_PROXY
                               : WINHTTP_ACCESS_TYPE_DEFAULT_PROXY;
        req->hSession = WinHttpOpen(NULL, accessType,
                                    WINHTTP_NO_PROXY_NAME,
                                    WINHTTP_NO_PROXY_BYPASS,
                                    WINHTTP_FLAG_ASYNC);
    }
    if (!req->hSession) {
        g_thLastError = (int)GetLastError();
        goto fail;
    }

    req->hConnect = WinHttpConnect(req->hSession, wHost, (INTERNET_PORT)port, 0);
    if (!req->hConnect) {
        g_thLastError = (int)GetLastError();
        goto fail;
    }

    req->hRequest = WinHttpOpenRequest(req->hConnect, wMethod, wPath,
                                       NULL, WINHTTP_NO_REFERER,
                                       WINHTTP_DEFAULT_ACCEPT_TYPES,
                                       isHttps ? WINHTTP_FLAG_SECURE : 0);
    if (!req->hRequest) {
        g_thLastError = (int)GetLastError();
        goto fail;
    }

    /* Timeouts: resolve/connect/send are bounded by the head timeout; the
       receive timeout stays INFINITE so body reads are never cut. The head
       wait is bounded end-to-end by the caller's watchdog calling th_cancel
       (the contract's head_timeout_ms is a hint to WinHTTP's own phases;
       the Swift layer's watchdog is the real bound, same as the URLSession
       path's design). */
    if (!WinHttpSetTimeouts(req->hRequest, head_timeout_ms, head_timeout_ms,
                            head_timeout_ms, (int)INFINITE)) {
        g_thLastError = (int)GetLastError();
        TH_LOG("th_begin: SetTimeouts failed err=%d\n", g_thLastError);
        goto fail;
    }
    TH_LOG("th_begin: SetTimeouts ok (head=%dms)\n", head_timeout_ms);

    /* Register exactly the notifications the state machine acts on. The
       return value is deliberately not checked: on success it carries the
       (initially invalid) previous callback, which is indistinguishable
       from the failure signal, and a valid static function pointer cannot
       trip the documented "invalid address" case. If registration ever
       failed in practice the request would simply never progress, and the
       caller's watchdog would cancel it cleanly. */
    {
        WINHTTP_STATUS_CALLBACK prev = WinHttpSetStatusCallback(
            req->hRequest, th_status_callback,
            WINHTTP_CALLBACK_FLAG_SENDREQUEST_COMPLETE |
            WINHTTP_CALLBACK_FLAG_HEADERS_AVAILABLE |
            WINHTTP_CALLBACK_FLAG_DATA_AVAILABLE |
            WINHTTP_CALLBACK_FLAG_READ_COMPLETE |
            WINHTTP_CALLBACK_FLAG_REQUEST_ERROR,
            0);
        TH_LOG("th_begin: SetStatusCallback prev=%p (invalid=%p)\n",
               (void *)prev, (void *)WINHTTP_INVALID_STATUS_CALLBACK);
    }

    /* ---- Send (async) ---------------------------------------------------
       The record pointer rides along as dwContext, so every notification
       finds its record without a registry. dwHeadersLength is the length in
       CHARACTERS per MSDN (-1 = NUL-terminated, which the widened blob is);
       no body -> NULL/0. */
    if (!WinHttpSendRequest(req->hRequest,
                            wHeaders,
                            wHeaders ? (DWORD)-1 : 0,
                            req->bodyCopy, body_len, body_len,
                            (DWORD_PTR)req)) {
        g_thLastError = (int)GetLastError();
        TH_LOG("th_begin: SendRequest FAILED err=%d headers=%p body=%u\n",
               g_thLastError, (void *)wHeaders, body_len);
        goto fail;
    }
    TH_LOG("th_begin: SendRequest queued (headers=%p body=%u)\n",
           (void *)wHeaders, body_len);

    free(wMethod);
    free(wHost);
    free(wPath);
    free(wHeaders);
    return req;

fail:
    /* Unwind. The record was never returned to the caller and no async
       operation is in flight (either SendRequest failed synchronously or
       was never reached), so no notification can reference it — close the
       handles directly and free the record rather than leaking it. */
    InterlockedDecrement(&g_liveCount);
    if (req->hRequest) {
        WinHttpCloseHandle(req->hRequest);
    }
    if (req->hConnect) {
        WinHttpCloseHandle(req->hConnect);
    }
    if (req->hSession) {
        WinHttpCloseHandle(req->hSession);
    }
    free(req->bodyCopy);
    free(wMethod);
    free(wHost);
    free(wPath);
    free(wHeaders);
    free(req);
    return NULL;
}

void th_cancel(th_request *request) {
    th_request *req = request;
    DWORD_PTR owner;
    if (!req) {
        return;
    }
    /* Contract: idempotent, any thread, no-op once terminal, and no user
       callback fires after this returns. The body copy stays valid until
       WinHTTP acknowledges the abort with
       ERROR_WINHTTP_OPERATION_CANCELLED (th_retire(0) defers the free). */
    th_retire(req, 0);

    AcquireSRWLockExclusive(&req->lock);
    owner = req->spanOwner;
    ReleaseSRWLockExclusive(&req->lock);
    if (owner == (DWORD_PTR)GetCurrentThreadId()) {
        /* Called from inside this record's own callback span: draining
           here would wait on ourselves. The span-exit path closes the
           handles (busy hits 0 on a terminal record), so just return. */
        return;
    }

    /* Drain in-flight spans. The terminal latch is set, so no new span
       can begin; busy is guaranteed to reach 0. */
    while (InterlockedOr(&req->busy, 0) != 0) {
        Sleep(0);
    }
    th_close_and_release(req);
}