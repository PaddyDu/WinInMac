#define __STDC_WANT_LIB_EXT1__ 1
#include "RDPBridge.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#endif

#define WIM_MAX_CLIPBOARD_BYTES (4u * 1024u * 1024u)
#define WIM_MAX_CLIPBOARD_IMAGE_BYTES (32u * 1024u * 1024u)
#define WIM_MAX_LOCAL_FILE_CHUNK (4u * 1024u * 1024u)
#define WIM_MAX_FILE_LIST_BYTES (16u * 1024u * 1024u)
#define WIM_MAX_REMOTE_FILE_ENTRIES 10000u
#define WIM_LOCAL_FILEGROUP_FORMAT_ID 0xC0BCu
#define WIM_LOCAL_PNG_FORMAT_ID 0xC0BDu
#define WIM_MAX_LOCKED_FILE_SNAPSHOTS 8
#define WIM_MAX_PENDING_CLIP_REQUESTS 16

#include <winpr/crt.h>
#include <winpr/file.h>
#include <winpr/string.h>
#include <winpr/synch.h>
#include <winpr/user.h>

#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/rail.h>
#include <freerdp/codec/color.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/error.h>
#include <freerdp/event.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/graphics.h>
#include <freerdp/input.h>
#include <freerdp/pointer.h>
#include <freerdp/session.h>
#include <freerdp/settings.h>
#include <freerdp/utils/cliprdr_utils.h>
#include <freerdp/window.h>

typedef struct {
    rdpPointer common;
    uint8_t* bgraData;
    uint32_t width;
    uint32_t height;
    uint32_t hotX;
    uint32_t hotY;
} WIMPointer;

typedef struct {
    rdpClientContext common;
    WIMRDPSession* session;
} WIMClientContext;

typedef enum {
    WIM_CLIP_ENCODING_NONE = 0,
    WIM_CLIP_ENCODING_UTF16LE = 1,
    WIM_CLIP_ENCODING_UTF8 = 2,
    WIM_CLIP_ENCODING_ANSI = 3,
    WIM_CLIP_ENCODING_FILE_LIST = 4,
    WIM_CLIP_ENCODING_PNG = 5,
    WIM_CLIP_ENCODING_DIB = 6
} WIMClipboardEncoding;

typedef struct {
    char* localPath;
    char* relativeWindowsPath;
    uint64_t fileSize;
    uint64_t lastWriteTimeUnixSec;
    bool isDirectory;
} WIMOwnedLocalFile;

typedef struct {
    bool active;
    uint32_t clipDataId;
    WIMOwnedLocalFile* files;
    size_t count;
} WIMLockedFileSnapshot;

typedef struct {
    uint32_t formatId;
    WIMClipboardEncoding encoding;
    uint32_t seq;
} WIMPendingClipRequest;

struct WIMRDPSession {
    rdpContext* rdpCtx;
    WIMRDPCallbacks callbacks;

    char* host;
    uint16_t port;
    char* username;
    char* password;
    char* domain;
    uint32_t initialWidth;
    uint32_t initialHeight;
    uint32_t desktopScaleFactor;

    bool hasReconnectCookie;
    uint32_t reconnectLogonId;
    uint8_t reconnectRandomBits[16];

    pthread_t workerThread;
    bool workerStarted;
    atomic_bool stopRequested;
    atomic_bool isConnected;
    atomic_bool clipboardEnabled;
    atomic_bool certRejected;

    pthread_mutex_t frameLock;
    pthread_mutex_t clipLock;
    pthread_mutex_t channelLock;
    uint8_t* outgoingClipboardUtf16;
    size_t outgoingClipboardLen;
    uint8_t* outgoingClipboardPng;
    size_t outgoingClipboardPngLen;
    uint8_t* outgoingClipboardDib;
    size_t outgoingClipboardDibLen;
    WIMOwnedLocalFile* outgoingFiles;
    size_t outgoingFileCount;
    WIMLockedFileSnapshot lockedSnapshots[WIM_MAX_LOCKED_FILE_SNAPSHOTS];

    bool hasDirty;
    bool forceFullRefresh;
    uint32_t dirtyMinX;
    uint32_t dirtyMinY;
    uint32_t dirtyMaxX;
    uint32_t dirtyMaxY;
    uint32_t paintLockDepth;
    atomic_bool frameNotifyPending;

    DispClientContext* disp;
    CliprdrClientContext* cliprdr;
    uint32_t maxMonitorAreaFactorA;
    uint32_t maxMonitorAreaFactorB;
    bool clipChannelConnected;
    bool clipboardReady;
    bool hasServerClipCaps;
    bool serverUseLongFormatNames;
    uint32_t serverClipFlags;
    uint32_t negotiatedClipFlags;
    uint32_t clipFormatListSeq;
    uint32_t clipDataRequestSeq;
    WIMPendingClipRequest pendingClipRequests[WIM_MAX_PENDING_CLIP_REQUESTS];
    size_t pendingClipRequestHead;
    size_t pendingClipRequestCount;

    bool remoteAppMode;
    char* remoteAppProgram;
    char* remoteAppWorkingDir;
    char* remoteAppArguments;
    bool audioEnabled;
    char* sharedFolderPath;
    char* sharedFolderName;
    RailClientContext* rail;
    bool railReady;
};

static bool wim_is_utf8_format_name(const char* name) {
    if (!name) return false;
    return strcmp(name, "UTF8_STRING") == 0 ||
           strcmp(name, "text/plain;charset=utf-8") == 0 ||
           strcmp(name, "text/plain") == 0;
}

static bool wim_is_file_group_descriptor_w(const char* name) {
    return name && strcasecmp(name, "FileGroupDescriptorW") == 0;
}

static bool wim_is_png_format_name(const char* name) {
    return name && (strcasecmp(name, "PNG") == 0 || strcasecmp(name, "image/png") == 0);
}

static char* wim_strdup_safe(const char* src) {
    if (!src) return NULL;
    size_t len = strlen(src);
    char* copy = (char*)calloc(len + 1, 1);
    if (copy) memcpy(copy, src, len);
    return copy;
}

static void wim_free_owned_files(WIMOwnedLocalFile* files, size_t count) {
    if (!files) return;
    for (size_t i = 0; i < count; i++) {
        free(files[i].localPath);
        free(files[i].relativeWindowsPath);
    }
    free(files);
}

static WIMOwnedLocalFile* wim_clone_owned_files(const WIMOwnedLocalFile* src, size_t count) {
    if (!src || count == 0) return NULL;
    WIMOwnedLocalFile* copy = (WIMOwnedLocalFile*)calloc(count, sizeof(WIMOwnedLocalFile));
    if (!copy) return NULL;
    for (size_t i = 0; i < count; i++) {
        if (src[i].localPath) {
            copy[i].localPath = wim_strdup_safe(src[i].localPath);
            if (!copy[i].localPath) {
                wim_free_owned_files(copy, i + 1);
                return NULL;
            }
        }
        if (src[i].relativeWindowsPath) {
            copy[i].relativeWindowsPath = wim_strdup_safe(src[i].relativeWindowsPath);
            if (!copy[i].relativeWindowsPath) {
                wim_free_owned_files(copy, i + 1);
                return NULL;
            }
        }
        copy[i].fileSize = src[i].fileSize;
        copy[i].lastWriteTimeUnixSec = src[i].lastWriteTimeUnixSec;
        copy[i].isDirectory = src[i].isDirectory;
    }
    return copy;
}

static void wim_clear_outgoing_text_locked(WIMRDPSession* session) {
    free(session->outgoingClipboardUtf16);
    session->outgoingClipboardUtf16 = NULL;
    session->outgoingClipboardLen = 0;
}

static void wim_clear_outgoing_image_locked(WIMRDPSession* session) {
    free(session->outgoingClipboardPng);
    session->outgoingClipboardPng = NULL;
    session->outgoingClipboardPngLen = 0;
    free(session->outgoingClipboardDib);
    session->outgoingClipboardDib = NULL;
    session->outgoingClipboardDibLen = 0;
}

static void wim_emit_clipboard_event(WIMRDPSession* session, const WIMClipboardEvent* ev) {
    if (!session || !ev || !session->callbacks.onClipboardEvent) return;
    session->callbacks.onClipboardEvent(session->callbacks.userData, ev);
}

static void wim_clip_queue_clear_locked(WIMRDPSession* session) {
    session->pendingClipRequestHead = 0;
    session->pendingClipRequestCount = 0;
    memset(session->pendingClipRequests, 0, sizeof(session->pendingClipRequests));
}

static void wim_clip_queue_push_locked(WIMRDPSession* session,
                                       uint32_t formatId,
                                       WIMClipboardEncoding encoding,
                                       uint32_t seq) {
    if (session->pendingClipRequestCount >= WIM_MAX_PENDING_CLIP_REQUESTS) {
        session->pendingClipRequestHead =
            (session->pendingClipRequestHead + 1) % WIM_MAX_PENDING_CLIP_REQUESTS;
        session->pendingClipRequestCount--;
    }
    size_t idx = (session->pendingClipRequestHead + session->pendingClipRequestCount) %
                 WIM_MAX_PENDING_CLIP_REQUESTS;
    session->pendingClipRequests[idx].formatId = formatId;
    session->pendingClipRequests[idx].encoding = encoding;
    session->pendingClipRequests[idx].seq = seq;
    session->pendingClipRequestCount++;
}

static void wim_clip_queue_rollback_tail_locked(WIMRDPSession* session) {
    if (session->pendingClipRequestCount > 0) {
        session->pendingClipRequestCount--;
    }
}

static bool wim_clip_queue_pop_locked(WIMRDPSession* session, WIMPendingClipRequest* out) {
    if (session->pendingClipRequestCount == 0) {
        return false;
    }
    if (out) {
        *out = session->pendingClipRequests[session->pendingClipRequestHead];
    }
    session->pendingClipRequestHead =
        (session->pendingClipRequestHead + 1) % WIM_MAX_PENDING_CLIP_REQUESTS;
    session->pendingClipRequestCount--;
    return true;
}

static UINT wim_respond_with_clipboard_copy(WIMRDPSession* session,
                                            CliprdrClientContext* cliprdr,
                                            uint32_t formatId,
                                            uint8_t* copy,
                                            size_t copyLen) {
    CLIPRDR_FORMAT_DATA_RESPONSE resp = { 0 };
    resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
    bool hasData = (copy && copyLen > 0 && copyLen <= UINT32_MAX);
    if (hasData) {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = (UINT32)copyLen;
        resp.requestedFormatData = copy;
    } else {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
    }

    UINT rc = CHANNEL_RC_OK;
    if (session) {
        pthread_mutex_lock(&session->channelLock);
        if (atomic_load(&session->isConnected) && session->cliprdr == cliprdr &&
            cliprdr && cliprdr->ClientFormatDataResponse) {
            rc = cliprdr->ClientFormatDataResponse(cliprdr, &resp);
        }
        pthread_mutex_unlock(&session->channelLock);
    } else if (cliprdr && cliprdr->ClientFormatDataResponse) {
        rc = cliprdr->ClientFormatDataResponse(cliprdr, &resp);
    }
    free(copy);

    if (session) {
        WIMClipboardEvent ev = { 0 };
        ev.kind = WIM_CLIP_EVENT_SERVER_FORMAT_DATA_REQUEST;
        ev.formatId = formatId;
        ev.byteLength = hasData ? (uint32_t)copyLen : 0;
        ev.rc = rc;
        ev.ok = hasData && (rc == CHANNEL_RC_OK);
        wim_emit_clipboard_event(session, &ev);
    }
    return rc;
}

static void wim_clear_outgoing_files_locked(WIMRDPSession* session) {
    wim_free_owned_files(session->outgoingFiles, session->outgoingFileCount);
    session->outgoingFiles = NULL;
    session->outgoingFileCount = 0;
}

static void wim_clear_locked_snapshots_locked(WIMRDPSession* session) {
    for (size_t i = 0; i < WIM_MAX_LOCKED_FILE_SNAPSHOTS; i++) {
        if (session->lockedSnapshots[i].active) {
            wim_free_owned_files(session->lockedSnapshots[i].files, session->lockedSnapshots[i].count);
            session->lockedSnapshots[i].files = NULL;
            session->lockedSnapshots[i].count = 0;
            session->lockedSnapshots[i].clipDataId = 0;
            session->lockedSnapshots[i].active = false;
        }
    }
}

static char* wim_extract_sha256_fingerprint(const char* rawFingerprintOrPem, DWORD flags) {
    if (!rawFingerprintOrPem) return wim_strdup_safe("");
    if (flags & VERIFY_CERT_FLAG_FP_IS_PEM) {
        rdpCertificate* cert = freerdp_certificate_new_from_pem(rawFingerprintOrPem);
        if (cert) {
            char* fp = freerdp_certificate_get_fingerprint_by_hash_ex(cert, "sha256", TRUE);
            freerdp_certificate_free(cert);
            if (fp) {
                return fp;
            }
        }
    }
    return wim_strdup_safe(rawFingerprintOrPem);
}

static WIMRDPSession* wim_session_from_context(rdpContext* context) {
    if (!context) return NULL;
    return ((WIMClientContext*)context)->session;
}

static BOOL wim_client_new(freerdp* instance, rdpContext* context) {
    (void)instance;
    (void)context;
    return TRUE;
}

static void wim_client_free(freerdp* instance, rdpContext* context) {
    (void)instance;
    (void)context;
}

/* MARK: - Display Control (MS-RDPEDISP) */

static UINT wim_disp_caps(DispClientContext* context,
                          UINT32 maxNumMonitors,
                          UINT32 maxMonitorAreaFactorA,
                          UINT32 maxMonitorAreaFactorB) {
    WIMRDPSession* session = (WIMRDPSession*)context->custom;
    if (session) {
        pthread_mutex_lock(&session->channelLock);
        session->maxMonitorAreaFactorA = maxMonitorAreaFactorA;
        session->maxMonitorAreaFactorB = maxMonitorAreaFactorB;
        pthread_mutex_unlock(&session->channelLock);
        fprintf(stderr,
                "[WinInMac][RDP] DisplayControlCaps ready: maxMonitors=%u factorA=%u factorB=%u\n",
                maxNumMonitors,
                maxMonitorAreaFactorA,
                maxMonitorAreaFactorB);
        if (session->callbacks.onDisplayControlReady) {
            session->callbacks.onDisplayControlReady(session->callbacks.userData, maxNumMonitors);
        }
    }
    return CHANNEL_RC_OK;
}

/* MARK: - Clipboard (cliprdr) */

static UINT wim_cliprdr_monitor_ready(CliprdrClientContext* cliprdr,
                                      const CLIPRDR_MONITOR_READY* monitorReady) {
    (void)monitorReady;
    if (!cliprdr || !cliprdr->ClientCapabilities) return CHANNEL_RC_OK;

    WIMRDPSession* session = (WIMRDPSession*)cliprdr->custom;

    UINT32 desiredFlags = CB_USE_LONG_FORMAT_NAMES |
                          CB_STREAM_FILECLIP_ENABLED |
                          CB_FILECLIP_NO_FILE_PATHS |
                          CB_CAN_LOCK_CLIPDATA |
                          CB_HUGE_FILE_SUPPORT_ENABLED;

    bool useLongNames = false;
    UINT capRc = CHANNEL_RC_OK;
    UINT listRc = CHANNEL_RC_OK;
    uint32_t initSeq = 0;

    if (session) {
        pthread_mutex_lock(&session->channelLock);
        if (!atomic_load(&session->isConnected) || session->cliprdr != cliprdr) {
            pthread_mutex_unlock(&session->channelLock);
            return CHANNEL_RC_OK;
        }
        wim_clip_queue_clear_locked(session);
        if (session->hasServerClipCaps) {
            desiredFlags &= session->serverClipFlags;
        } else {
            desiredFlags = 0;
        }
        session->negotiatedClipFlags = desiredFlags;
        useLongNames = session->serverUseLongFormatNames;

        CLIPRDR_GENERAL_CAPABILITY_SET generalCap = { 0 };
        generalCap.capabilitySetType = CB_CAPSTYPE_GENERAL;
        generalCap.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
        generalCap.version = CB_CAPS_VERSION_2;
        generalCap.generalFlags = desiredFlags;

        CLIPRDR_CAPABILITIES caps = { 0 };
        caps.cCapabilitiesSets = 1;
        caps.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&generalCap;
        capRc = cliprdr->ClientCapabilities(cliprdr, &caps);

        /* MS-RDPECLIP requires an initial Client Format List PDU after Monitor Ready
         * so Windows rdpclip.exe completes clipboard redirection initialization. */
        if (capRc == CHANNEL_RC_OK && cliprdr->ClientFormatList) {
            CLIPRDR_FORMAT_LIST initList = { 0 };
            initList.common.msgType = CB_FORMAT_LIST;
            initList.common.msgFlags = (!useLongNames) ? CB_ASCII_NAMES : 0;
            initList.numFormats = 0;
            initList.formats = NULL;
            initSeq = ++session->clipFormatListSeq;
            listRc = cliprdr->ClientFormatList(cliprdr, &initList);
        }

        session->clipboardReady = (capRc == CHANNEL_RC_OK && listRc == CHANNEL_RC_OK);
        pthread_mutex_unlock(&session->channelLock);
    } else {
        CLIPRDR_GENERAL_CAPABILITY_SET generalCap = { 0 };
        generalCap.capabilitySetType = CB_CAPSTYPE_GENERAL;
        generalCap.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
        generalCap.version = CB_CAPS_VERSION_2;
        generalCap.generalFlags = 0;
        CLIPRDR_CAPABILITIES caps = { 0 };
        caps.cCapabilitiesSets = 1;
        caps.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&generalCap;
        capRc = cliprdr->ClientCapabilities(cliprdr, &caps);
    }

    fprintf(stderr,
            "[WinInMac][Clip] MonitorReady caps=%u initList=%u seq=%u flags=0x%x longNames=%d\n",
            capRc,
            listRc,
            initSeq,
            desiredFlags,
            useLongNames ? 1 : 0);

    if (session) {
        WIMClipboardEvent ev = { 0 };
        ev.kind = WIM_CLIP_EVENT_MONITOR_READY;
        ev.seq = initSeq;
        ev.flags = desiredFlags;
        ev.rc = (capRc != CHANNEL_RC_OK) ? capRc : listRc;
        ev.ok = (capRc == CHANNEL_RC_OK && listRc == CHANNEL_RC_OK);
        wim_emit_clipboard_event(session, &ev);

        if (ev.ok && session->callbacks.onClipboardReady) {
            session->callbacks.onClipboardReady(session->callbacks.userData);
        }
    }
    return capRc != CHANNEL_RC_OK ? capRc : listRc;
}

static UINT wim_cliprdr_server_capabilities(CliprdrClientContext* cliprdr,
                                            const CLIPRDR_CAPABILITIES* capabilities) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    UINT32 loggedFlags = 0;
    bool longNames = false;
    if (session && capabilities && capabilities->capabilitySets) {
        pthread_mutex_lock(&session->channelLock);
        for (UINT32 i = 0; i < capabilities->cCapabilitiesSets; i++) {
            const CLIPRDR_CAPABILITY_SET* set = &capabilities->capabilitySets[i];
            if (set->capabilitySetType == CB_CAPSTYPE_GENERAL &&
                set->capabilitySetLength >= CB_CAPSTYPE_GENERAL_LEN) {
                const CLIPRDR_GENERAL_CAPABILITY_SET* gen =
                    (const CLIPRDR_GENERAL_CAPABILITY_SET*)set;
                loggedFlags = gen->generalFlags;
                session->hasServerClipCaps = true;
                session->serverClipFlags = gen->generalFlags;
                session->serverUseLongFormatNames = (gen->generalFlags & CB_USE_LONG_FORMAT_NAMES) != 0;
            }
        }
        longNames = session->serverUseLongFormatNames;
        pthread_mutex_unlock(&session->channelLock);
    }
    fprintf(stderr,
            "[WinInMac][Clip] ServerCapabilities flags=0x%x longNames=%d\n",
            loggedFlags,
            longNames ? 1 : 0);
    if (session) {
        WIMClipboardEvent ev = { 0 };
        ev.kind = WIM_CLIP_EVENT_SERVER_CAPS;
        ev.flags = loggedFlags;
        ev.ok = true;
        wim_emit_clipboard_event(session, &ev);
    }
    return CHANNEL_RC_OK;
}

static UINT wim_cliprdr_server_format_list(CliprdrClientContext* cliprdr,
                                           const CLIPRDR_FORMAT_LIST* formatList) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    CLIPRDR_FORMAT_LIST_RESPONSE resp = { 0 };
    resp.common.msgType = CB_FORMAT_LIST_RESPONSE;
    resp.common.msgFlags = CB_RESPONSE_OK;

    UINT respRc = CHANNEL_RC_OK;
    if (session) {
        pthread_mutex_lock(&session->channelLock);
        if (atomic_load(&session->isConnected) && session->cliprdr == cliprdr &&
            cliprdr && cliprdr->ClientFormatListResponse) {
            respRc = cliprdr->ClientFormatListResponse(cliprdr, &resp);
        }
        pthread_mutex_unlock(&session->channelLock);
    } else if (cliprdr && cliprdr->ClientFormatListResponse) {
        respRc = cliprdr->ClientFormatListResponse(cliprdr, &resp);
    }

    if (!session || !formatList) {
        return CHANNEL_RC_OK;
    }

    if (!atomic_load(&session->clipboardEnabled)) {
        WIMClipboardEvent ev = { 0 };
        ev.kind = WIM_CLIP_EVENT_SERVER_FORMAT_LIST_RECEIVED;
        ev.formatCount = formatList->numFormats;
        ev.rc = respRc;
        ev.ok = (respRc == CHANNEL_RC_OK);
        wim_emit_clipboard_event(session, &ev);
        return CHANNEL_RC_OK;
    }

    UINT32 fileGroupFmt = 0;
    UINT32 unicodeFmt = 0;
    UINT32 utf8Fmt = 0;
    UINT32 ansiFmt = 0;
    UINT32 oemFmt = 0;
    UINT32 pngFmt = 0;
    UINT32 dibv5Fmt = 0;
    UINT32 dibFmt = 0;

    for (UINT32 i = 0; i < formatList->numFormats; i++) {
        UINT32 fid = formatList->formats[i].formatId;
        const char* fname = formatList->formats[i].formatName;
        if (fileGroupFmt == 0 && wim_is_file_group_descriptor_w(fname)) {
            fileGroupFmt = fid;
        } else if (fid == CF_UNICODETEXT) {
            unicodeFmt = fid;
        } else if (utf8Fmt == 0 && wim_is_utf8_format_name(fname)) {
            utf8Fmt = fid;
        } else if (fid == CF_TEXT) {
            ansiFmt = fid;
        } else if (fid == CF_OEMTEXT) {
            oemFmt = fid;
        } else if (pngFmt == 0 && wim_is_png_format_name(fname)) {
            pngFmt = fid;
        } else if (fid == CF_DIBV5) {
            dibv5Fmt = fid;
        } else if (fid == CF_DIB) {
            dibFmt = fid;
        }
    }

    UINT32 targetFmt = 0;
    WIMClipboardEncoding targetEncoding = WIM_CLIP_ENCODING_NONE;
    if (fileGroupFmt != 0) {
        targetFmt = fileGroupFmt;
        targetEncoding = WIM_CLIP_ENCODING_FILE_LIST;
    } else if (unicodeFmt != 0) {
        targetFmt = unicodeFmt;
        targetEncoding = WIM_CLIP_ENCODING_UTF16LE;
    } else if (utf8Fmt != 0) {
        targetFmt = utf8Fmt;
        targetEncoding = WIM_CLIP_ENCODING_UTF8;
    } else if (ansiFmt != 0) {
        targetFmt = ansiFmt;
        targetEncoding = WIM_CLIP_ENCODING_ANSI;
    } else if (oemFmt != 0) {
        targetFmt = oemFmt;
        targetEncoding = WIM_CLIP_ENCODING_ANSI;
    } else if (pngFmt != 0) {
        targetFmt = pngFmt;
        targetEncoding = WIM_CLIP_ENCODING_PNG;
    } else if (dibv5Fmt != 0) {
        targetFmt = dibv5Fmt;
        targetEncoding = WIM_CLIP_ENCODING_DIB;
    } else if (dibFmt != 0) {
        targetFmt = dibFmt;
        targetEncoding = WIM_CLIP_ENCODING_DIB;
    }

    WIMClipboardEvent listEv = { 0 };
    listEv.kind = WIM_CLIP_EVENT_SERVER_FORMAT_LIST_RECEIVED;
    listEv.formatCount = formatList->numFormats;
    listEv.formatId = targetFmt;
    listEv.encoding = (uint32_t)targetEncoding;
    listEv.rc = respRc;
    listEv.ok = (respRc == CHANNEL_RC_OK);
    wim_emit_clipboard_event(session, &listEv);

    if (targetFmt != 0 && cliprdr->ClientFormatDataRequest) {
        UINT reqRc = CHANNEL_RC_OK;
        uint32_t reqSeq = 0;
        bool attempted = false;

        pthread_mutex_lock(&session->channelLock);
        if (atomic_load(&session->isConnected) && session->cliprdr == cliprdr) {
            attempted = true;
            reqSeq = ++session->clipDataRequestSeq;
            wim_clip_queue_push_locked(session, targetFmt, targetEncoding, reqSeq);
            CLIPRDR_FORMAT_DATA_REQUEST req = { 0 };
            req.common.msgType = CB_FORMAT_DATA_REQUEST;
            req.common.dataLen = 4;
            req.requestedFormatId = targetFmt;
            reqRc = cliprdr->ClientFormatDataRequest(cliprdr, &req);
            if (reqRc != CHANNEL_RC_OK) {
                wim_clip_queue_rollback_tail_locked(session);
            }
        }
        pthread_mutex_unlock(&session->channelLock);

        if (attempted) {
            WIMClipboardEvent reqEv = { 0 };
            reqEv.kind = WIM_CLIP_EVENT_CLIENT_FORMAT_DATA_REQUEST_SENT;
            reqEv.seq = reqSeq;
            reqEv.formatId = targetFmt;
            reqEv.encoding = (uint32_t)targetEncoding;
            reqEv.rc = reqRc;
            reqEv.ok = (reqRc == CHANNEL_RC_OK);
            wim_emit_clipboard_event(session, &reqEv);
        }
        return reqRc;
    }
    return CHANNEL_RC_OK;
}

static UINT wim_cliprdr_server_format_list_response(CliprdrClientContext* cliprdr,
                                                    const CLIPRDR_FORMAT_LIST_RESPONSE* response) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    if (!session || !response) {
        return CHANNEL_RC_OK;
    }
    UINT16 flags = response->common.msgFlags;
    bool ok = (flags & CB_RESPONSE_OK) != 0 && (flags & CB_RESPONSE_FAIL) == 0;
    uint32_t seq = 0;
    pthread_mutex_lock(&session->channelLock);
    seq = session->clipFormatListSeq;
    pthread_mutex_unlock(&session->channelLock);

    if (!ok) {
        fprintf(stderr,
                "[WinInMac][Clip] ServerFormatListResponse FAILED seq=%u flags=0x%x\n",
                seq,
                flags);
    }

    WIMClipboardEvent ev = { 0 };
    ev.kind = WIM_CLIP_EVENT_SERVER_FORMAT_LIST_RESPONSE;
    ev.seq = seq;
    ev.flags = flags;
    ev.ok = ok;
    wim_emit_clipboard_event(session, &ev);
    return CHANNEL_RC_OK;
}

static UINT wim_cliprdr_server_lock_clipboard_data(CliprdrClientContext* cliprdr,
                                                   const CLIPRDR_LOCK_CLIPBOARD_DATA* lockData) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    if (!session || !lockData) return CHANNEL_RC_OK;

    pthread_mutex_lock(&session->clipLock);
    int freeSlot = -1;
    int existingSlot = -1;
    for (int i = 0; i < WIM_MAX_LOCKED_FILE_SNAPSHOTS; i++) {
        if (session->lockedSnapshots[i].active &&
            session->lockedSnapshots[i].clipDataId == lockData->clipDataId) {
            existingSlot = i;
            break;
        }
        if (!session->lockedSnapshots[i].active && freeSlot < 0) {
            freeSlot = i;
        }
    }
    int targetSlot = existingSlot >= 0 ? existingSlot : freeSlot;
    if (targetSlot < 0) {
        wim_free_owned_files(session->lockedSnapshots[0].files, session->lockedSnapshots[0].count);
        session->lockedSnapshots[0].files = NULL;
        session->lockedSnapshots[0].count = 0;
        session->lockedSnapshots[0].active = false;
        targetSlot = 0;
    }
    if (session->lockedSnapshots[targetSlot].active) {
        wim_free_owned_files(session->lockedSnapshots[targetSlot].files,
                             session->lockedSnapshots[targetSlot].count);
    }
    WIMOwnedLocalFile* cloned = wim_clone_owned_files(session->outgoingFiles, session->outgoingFileCount);
    session->lockedSnapshots[targetSlot].active = true;
    session->lockedSnapshots[targetSlot].clipDataId = lockData->clipDataId;
    session->lockedSnapshots[targetSlot].files = cloned;
    session->lockedSnapshots[targetSlot].count = cloned ? session->outgoingFileCount : 0;
    pthread_mutex_unlock(&session->clipLock);
    return CHANNEL_RC_OK;
}

static UINT wim_cliprdr_server_unlock_clipboard_data(CliprdrClientContext* cliprdr,
                                                     const CLIPRDR_UNLOCK_CLIPBOARD_DATA* unlockData) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    if (!session || !unlockData) return CHANNEL_RC_OK;

    pthread_mutex_lock(&session->clipLock);
    for (int i = 0; i < WIM_MAX_LOCKED_FILE_SNAPSHOTS; i++) {
        if (session->lockedSnapshots[i].active &&
            session->lockedSnapshots[i].clipDataId == unlockData->clipDataId) {
            wim_free_owned_files(session->lockedSnapshots[i].files, session->lockedSnapshots[i].count);
            session->lockedSnapshots[i].files = NULL;
            session->lockedSnapshots[i].count = 0;
            session->lockedSnapshots[i].clipDataId = 0;
            session->lockedSnapshots[i].active = false;
            break;
        }
    }
    pthread_mutex_unlock(&session->clipLock);
    return CHANNEL_RC_OK;
}

static UINT wim_cliprdr_server_format_data_request(CliprdrClientContext* cliprdr,
                                                   const CLIPRDR_FORMAT_DATA_REQUEST* request) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    CLIPRDR_FORMAT_DATA_RESPONSE resp = { 0 };
    resp.common.msgType = CB_FORMAT_DATA_RESPONSE;

    if (!session || !atomic_load(&session->clipboardEnabled) || !request) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        UINT rc = CHANNEL_RC_OK;
        if (session) {
            pthread_mutex_lock(&session->channelLock);
            if (atomic_load(&session->isConnected) && session->cliprdr == cliprdr &&
                cliprdr && cliprdr->ClientFormatDataResponse) {
                rc = cliprdr->ClientFormatDataResponse(cliprdr, &resp);
            }
            pthread_mutex_unlock(&session->channelLock);
        } else if (cliprdr && cliprdr->ClientFormatDataResponse) {
            rc = cliprdr->ClientFormatDataResponse(cliprdr, &resp);
        }
        if (session && request) {
            WIMClipboardEvent ev = { 0 };
            ev.kind = WIM_CLIP_EVENT_SERVER_FORMAT_DATA_REQUEST;
            ev.formatId = request->requestedFormatId;
            ev.rc = rc;
            ev.ok = false;
            wim_emit_clipboard_event(session, &ev);
        }
        return rc;
    }

    if (request->requestedFormatId == WIM_LOCAL_FILEGROUP_FORMAT_ID) {
        pthread_mutex_lock(&session->clipLock);
        size_t count = session->outgoingFileCount;
        WIMOwnedLocalFile* snapshot = wim_clone_owned_files(session->outgoingFiles, count);
        pthread_mutex_unlock(&session->clipLock);

        pthread_mutex_lock(&session->channelLock);
        UINT32 clipFlags = session->negotiatedClipFlags;
        pthread_mutex_unlock(&session->channelLock);
        if ((clipFlags & CB_STREAM_FILECLIP_ENABLED) == 0) {
            clipFlags |= CB_STREAM_FILECLIP_ENABLED;
        }

        BYTE* serialized = NULL;
        UINT32 serializedLen = 0;
        bool ok = false;

        if (snapshot && count > 0) {
            FILEDESCRIPTORW* descriptors = (FILEDESCRIPTORW*)calloc(count, sizeof(FILEDESCRIPTORW));
            if (descriptors) {
                bool convOk = true;
                for (size_t i = 0; i < count; i++) {
                    descriptors[i].dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_WRITESTIME | FD_PROGRESSUI;
                    descriptors[i].dwFileAttributes =
                        snapshot[i].isDirectory ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL;

                    uint64_t fsize = snapshot[i].isDirectory ? 0 : snapshot[i].fileSize;
                    descriptors[i].nFileSizeLow = (DWORD)(fsize & 0xFFFFFFFFu);
                    descriptors[i].nFileSizeHigh = (DWORD)((fsize >> 32) & 0xFFFFFFFFu);

                    if (snapshot[i].lastWriteTimeUnixSec > 0) {
                        uint64_t fileTime = (snapshot[i].lastWriteTimeUnixSec + 11644473600ULL) * 10000000ULL;
                        descriptors[i].ftLastWriteTime.dwLowDateTime = (DWORD)(fileTime & 0xFFFFFFFFu);
                        descriptors[i].ftLastWriteTime.dwHighDateTime = (DWORD)((fileTime >> 32) & 0xFFFFFFFFu);
                    }

                    if (!snapshot[i].relativeWindowsPath || snapshot[i].relativeWindowsPath[0] == '\0') {
                        convOk = false;
                        break;
                    }
                    SSIZE_T conv = ConvertUtf8NToWChar(snapshot[i].relativeWindowsPath,
                                                       strlen(snapshot[i].relativeWindowsPath),
                                                       descriptors[i].cFileName,
                                                       259);
                    if (conv <= 0) {
                        convOk = false;
                        break;
                    }
                    descriptors[i].cFileName[259] = 0;
                }
                if (convOk) {
                    UINT serRc = cliprdr_serialize_file_list_ex(clipFlags,
                                                                descriptors,
                                                                (UINT32)count,
                                                                &serialized,
                                                                &serializedLen);
                    if (serRc == CHANNEL_RC_OK && serialized && serializedLen > 0) {
                        ok = true;
                    }
                }
                free(descriptors);
            }
        }
        wim_free_owned_files(snapshot, count);

        if (ok) {
            resp.common.msgFlags = CB_RESPONSE_OK;
            resp.common.dataLen = serializedLen;
            resp.requestedFormatData = serialized;
        } else {
            resp.common.msgFlags = CB_RESPONSE_FAIL;
        }

        UINT rc = CHANNEL_RC_OK;
        pthread_mutex_lock(&session->channelLock);
        if (atomic_load(&session->isConnected) && session->cliprdr == cliprdr &&
            cliprdr && cliprdr->ClientFormatDataResponse) {
            rc = cliprdr->ClientFormatDataResponse(cliprdr, &resp);
        }
        pthread_mutex_unlock(&session->channelLock);
        free(serialized);

        WIMClipboardEvent ev = { 0 };
        ev.kind = WIM_CLIP_EVENT_SERVER_FORMAT_DATA_REQUEST;
        ev.formatId = request->requestedFormatId;
        ev.byteLength = ok ? serializedLen : 0;
        ev.rc = rc;
        ev.ok = ok && (rc == CHANNEL_RC_OK);
        wim_emit_clipboard_event(session, &ev);
        return rc;
    }

    if (request->requestedFormatId == WIM_LOCAL_PNG_FORMAT_ID) {
        pthread_mutex_lock(&session->clipLock);
        uint8_t* copy = NULL;
        size_t copyLen = session->outgoingClipboardPngLen;
        if (session->outgoingClipboardPng && copyLen > 0) {
            copy = (uint8_t*)malloc(copyLen);
            if (copy) memcpy(copy, session->outgoingClipboardPng, copyLen);
        }
        pthread_mutex_unlock(&session->clipLock);
        return wim_respond_with_clipboard_copy(session, cliprdr, request->requestedFormatId, copy, copyLen);
    }

    if (request->requestedFormatId == CF_DIB) {
        pthread_mutex_lock(&session->clipLock);
        uint8_t* copy = NULL;
        size_t copyLen = session->outgoingClipboardDibLen;
        if (session->outgoingClipboardDib && copyLen > 0) {
            copy = (uint8_t*)malloc(copyLen);
            if (copy) memcpy(copy, session->outgoingClipboardDib, copyLen);
        }
        pthread_mutex_unlock(&session->clipLock);
        return wim_respond_with_clipboard_copy(session, cliprdr, request->requestedFormatId, copy, copyLen);
    }

    if (request->requestedFormatId != CF_UNICODETEXT) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        UINT rc = CHANNEL_RC_OK;
        pthread_mutex_lock(&session->channelLock);
        if (atomic_load(&session->isConnected) && session->cliprdr == cliprdr &&
            cliprdr && cliprdr->ClientFormatDataResponse) {
            rc = cliprdr->ClientFormatDataResponse(cliprdr, &resp);
        }
        pthread_mutex_unlock(&session->channelLock);

        WIMClipboardEvent ev = { 0 };
        ev.kind = WIM_CLIP_EVENT_SERVER_FORMAT_DATA_REQUEST;
        ev.formatId = request->requestedFormatId;
        ev.rc = rc;
        ev.ok = false;
        wim_emit_clipboard_event(session, &ev);
        return rc;
    }

    pthread_mutex_lock(&session->clipLock);
    uint8_t* copy = NULL;
    size_t copyLen = session->outgoingClipboardLen;
    if (session->outgoingClipboardUtf16 && copyLen > 0) {
        copy = (uint8_t*)malloc(copyLen);
        if (copy) memcpy(copy, session->outgoingClipboardUtf16, copyLen);
    }
    pthread_mutex_unlock(&session->clipLock);

    return wim_respond_with_clipboard_copy(session, cliprdr, request->requestedFormatId, copy, copyLen);
}

static UINT wim_cliprdr_server_format_data_response(CliprdrClientContext* cliprdr,
                                                    const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    if (!session || !response) {
        return CHANNEL_RC_OK;
    }

    WIMPendingClipRequest pending = { 0 };
    bool hadPending = false;
    pthread_mutex_lock(&session->channelLock);
    hadPending = wim_clip_queue_pop_locked(session, &pending);
    pthread_mutex_unlock(&session->channelLock);

    WIMClipboardEncoding enc = hadPending ? pending.encoding : WIM_CLIP_ENCODING_NONE;
    bool okFlag = (response->common.msgFlags & CB_RESPONSE_OK) != 0 &&
                  (response->common.msgFlags & CB_RESPONSE_FAIL) == 0;

    WIMClipboardEvent ev = { 0 };
    ev.kind = WIM_CLIP_EVENT_SERVER_FORMAT_DATA_RESPONSE;
    ev.seq = pending.seq;
    ev.flags = response->common.msgFlags;
    ev.formatId = pending.formatId;
    ev.encoding = (uint32_t)enc;
    ev.byteLength = okFlag ? response->common.dataLen : 0;
    ev.ok = okFlag;
    wim_emit_clipboard_event(session, &ev);

    if (!atomic_load(&session->clipboardEnabled) ||
        !okFlag ||
        !response->requestedFormatData ||
        response->common.dataLen == 0) {
        return CHANNEL_RC_OK;
    }

    if (enc == WIM_CLIP_ENCODING_FILE_LIST) {
        if (!session->callbacks.onClipboardFilesAnnounced) {
            return CHANNEL_RC_OK;
        }
        if (response->common.dataLen > WIM_MAX_FILE_LIST_BYTES) {
            fprintf(stderr,
                    "[WinInMac][Clip] Rejecting oversized file list payload (%u bytes)\n",
                    response->common.dataLen);
            return CHANNEL_RC_OK;
        }
        FILEDESCRIPTORW* descriptors = NULL;
        UINT32 fileCount = 0;
        UINT parseRc = cliprdr_parse_file_list(response->requestedFormatData,
                                               response->common.dataLen,
                                               &descriptors,
                                               &fileCount);
        if (parseRc != CHANNEL_RC_OK) {
            fprintf(stderr,
                    "[WinInMac][Clip] cliprdr_parse_file_list failed rc=%u bytes=%u\n",
                    parseRc,
                    response->common.dataLen);
            free(descriptors);
            return CHANNEL_RC_OK;
        }
        if (fileCount > WIM_MAX_REMOTE_FILE_ENTRIES) {
            fprintf(stderr,
                    "[WinInMac][Clip] Rejecting excessive remote file count (%u > %u)\n",
                    fileCount,
                    WIM_MAX_REMOTE_FILE_ENTRIES);
            free(descriptors);
            return CHANNEL_RC_OK;
        }
        if (descriptors && fileCount > 0) {
            WIMClipboardFileItem* items = (WIMClipboardFileItem*)calloc(fileCount, sizeof(WIMClipboardFileItem));
            char** names = (char**)calloc(fileCount, sizeof(char*));
            if (items && names) {
                for (UINT32 i = 0; i < fileCount; i++) {
                    names[i] = ConvertWCharNToUtf8Alloc(descriptors[i].cFileName, 260, NULL);
                    items[i].listIndex = i;
                    items[i].relativePath = names[i] ? names[i] : "";
                    items[i].isDirectory = ((descriptors[i].dwFlags & FD_ATTRIBUTES) &&
                                            (descriptors[i].dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY))
                                               ? true
                                               : false;
                    items[i].hasFileSize = (descriptors[i].dwFlags & FD_FILESIZE) ? true : false;
                    items[i].fileSize = ((uint64_t)descriptors[i].nFileSizeHigh << 32) |
                                        (uint64_t)descriptors[i].nFileSizeLow;
                }
                session->callbacks.onClipboardFilesAnnounced(session->callbacks.userData, items, fileCount);
            }
            if (names) {
                for (UINT32 i = 0; i < fileCount; i++) {
                    free(names[i]);
                }
                free(names);
            }
            free(items);
        }
        free(descriptors);
        return CHANNEL_RC_OK;
    }

    if (enc == WIM_CLIP_ENCODING_PNG ||
        enc == WIM_CLIP_ENCODING_DIB) {
        if (response->common.dataLen <= WIM_MAX_CLIPBOARD_IMAGE_BYTES &&
            session->callbacks.onClipboardImageReceived) {
            bool isPng = (enc == WIM_CLIP_ENCODING_PNG);
            session->callbacks.onClipboardImageReceived(
                session->callbacks.userData,
                response->requestedFormatData,
                response->common.dataLen,
                isPng
            );
        }
        return CHANNEL_RC_OK;
    }

    if (response->common.dataLen <= WIM_MAX_CLIPBOARD_BYTES &&
        session->callbacks.onClipboardDataReceived) {
        if (enc == WIM_CLIP_ENCODING_UTF8) {
            size_t wcharCount = 0;
            WCHAR* utf16 = ConvertUtf8NToWCharAlloc(
                (const char*)response->requestedFormatData,
                response->common.dataLen,
                &wcharCount
            );
            if (utf16) {
                if (wcharCount > 0) {
                    session->callbacks.onClipboardDataReceived(
                        session->callbacks.userData,
                        (const uint8_t*)utf16,
                        wcharCount * sizeof(WCHAR)
                    );
                }
                free(utf16);
            }
        } else if (enc == WIM_CLIP_ENCODING_ANSI) {
            size_t n = response->common.dataLen;
            if (n > 0 && response->requestedFormatData) {
                uint8_t* utf16 = (uint8_t*)calloc(n + 1, 2);
                if (utf16) {
                    size_t actualChars = 0;
                    for (size_t i = 0; i < n; i++) {
                        uint8_t byte = response->requestedFormatData[i];
                        if (byte == 0) {
                            break;
                        }
                        utf16[actualChars * 2] = byte;
                        utf16[actualChars * 2 + 1] = 0;
                        actualChars++;
                    }
                    if (actualChars > 0) {
                        session->callbacks.onClipboardDataReceived(session->callbacks.userData, utf16, actualChars * 2);
                    }
                    free(utf16);
                }
            }
        } else if (enc == WIM_CLIP_ENCODING_UTF16LE) {
            session->callbacks.onClipboardDataReceived(session->callbacks.userData,
                                                       response->requestedFormatData,
                                                       response->common.dataLen);
        }
    }
    return CHANNEL_RC_OK;
}

static UINT wim_cliprdr_send_file_contents_response(WIMRDPSession* session,
                                                    CliprdrClientContext* cliprdr,
                                                    const CLIPRDR_FILE_CONTENTS_RESPONSE* resp) {
    if (!cliprdr || !resp) return CHANNEL_RC_OK;
    UINT rc = CHANNEL_RC_OK;
    if (session) {
        pthread_mutex_lock(&session->channelLock);
        if (atomic_load(&session->isConnected) && session->cliprdr == cliprdr &&
            cliprdr->ClientFileContentsResponse) {
            rc = cliprdr->ClientFileContentsResponse(cliprdr, resp);
        }
        pthread_mutex_unlock(&session->channelLock);
    } else if (cliprdr->ClientFileContentsResponse) {
        rc = cliprdr->ClientFileContentsResponse(cliprdr, resp);
    }
    return rc;
}

static UINT wim_cliprdr_server_file_contents_request(CliprdrClientContext* cliprdr,
                                                     const CLIPRDR_FILE_CONTENTS_REQUEST* request) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    CLIPRDR_FILE_CONTENTS_RESPONSE resp = { 0 };
    resp.common.msgType = CB_FILECONTENTS_RESPONSE;
    resp.streamId = request ? request->streamId : 0;

    if (!session || !atomic_load(&session->clipboardEnabled) || !request ||
        (request->dwFlags & (FILECONTENTS_SIZE | FILECONTENTS_RANGE)) ==
            (FILECONTENTS_SIZE | FILECONTENTS_RANGE)) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
    }

    char* targetPath = NULL;
    uint64_t targetSize = 0;
    bool targetIsDir = false;
    bool found = false;

    pthread_mutex_lock(&session->clipLock);
    const WIMOwnedLocalFile* list = NULL;
    size_t count = 0;
    if (request->haveClipDataId) {
        for (int i = 0; i < WIM_MAX_LOCKED_FILE_SNAPSHOTS; i++) {
            if (session->lockedSnapshots[i].active &&
                session->lockedSnapshots[i].clipDataId == request->clipDataId) {
                list = session->lockedSnapshots[i].files;
                count = session->lockedSnapshots[i].count;
                break;
            }
        }
    } else {
        list = session->outgoingFiles;
        count = session->outgoingFileCount;
    }

    if (list && request->listIndex < count) {
        found = true;
        targetSize = list[request->listIndex].isDirectory ? 0 : list[request->listIndex].fileSize;
        targetIsDir = list[request->listIndex].isDirectory;
        if (!targetIsDir && (request->dwFlags & FILECONTENTS_RANGE) &&
            !(request->dwFlags & FILECONTENTS_SIZE)) {
            targetPath = wim_strdup_safe(list[request->listIndex].localPath);
        }
    }
    pthread_mutex_unlock(&session->clipLock);

    if (!found) {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
    }

    if (request->dwFlags & FILECONTENTS_SIZE) {
        uint8_t sizeBuf[8];
        for (int b = 0; b < 8; b++) {
            sizeBuf[b] = (uint8_t)((targetSize >> (b * 8)) & 0xFFu);
        }
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.cbRequested = 8;
        resp.requestedData = sizeBuf;
        return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
    }

    if (request->dwFlags & FILECONTENTS_RANGE) {
        if (targetIsDir || !targetPath) {
            free(targetPath);
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
        }

        if (request->cbRequested == 0) {
            free(targetPath);
            resp.common.msgFlags = CB_RESPONSE_OK;
            resp.cbRequested = 0;
            resp.requestedData = NULL;
            return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
        }

        uint32_t reqLen = request->cbRequested <= WIM_MAX_LOCAL_FILE_CHUNK
                              ? request->cbRequested
                              : WIM_MAX_LOCAL_FILE_CHUNK;
        uint64_t rawOffset = ((uint64_t)request->nPositionHigh << 32) | (uint64_t)request->nPositionLow;
        if (rawOffset > (uint64_t)INT64_MAX || (uint64_t)reqLen > (uint64_t)INT64_MAX - rawOffset) {
            free(targetPath);
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
        }

        uint8_t* buf = (uint8_t*)malloc(reqLen);
        int fd = open(targetPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        free(targetPath);

        struct stat st;
        if (!buf || fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
            if (fd >= 0) close(fd);
            free(buf);
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
        }

        off_t offset = (off_t)rawOffset;
        size_t totalRead = 0;
        bool readFailed = false;
        while (totalRead < reqLen) {
            ssize_t n = pread(fd, buf + totalRead, reqLen - totalRead, offset + (off_t)totalRead);
            if (n > 0) {
                totalRead += (size_t)n;
            } else if (n == 0) {
                break;
            } else if (errno == EINTR) {
                continue;
            } else {
                readFailed = true;
                break;
            }
        }
        close(fd);

        if (readFailed) {
            free(buf);
            resp.common.msgFlags = CB_RESPONSE_FAIL;
            return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
        }

        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.cbRequested = (UINT32)totalRead;
        resp.requestedData = buf;
        UINT rc = wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
        free(buf);
        return rc;
    }

    free(targetPath);
    resp.common.msgFlags = CB_RESPONSE_FAIL;
    return wim_cliprdr_send_file_contents_response(session, cliprdr, &resp);
}

static UINT wim_cliprdr_server_file_contents_response(CliprdrClientContext* cliprdr,
                                                      const CLIPRDR_FILE_CONTENTS_RESPONSE* response) {
    WIMRDPSession* session = cliprdr ? (WIMRDPSession*)cliprdr->custom : NULL;
    if (!session || !response || !session->callbacks.onClipboardFileContentsResponse) {
        return CHANNEL_RC_OK;
    }
    bool ok = (response->common.msgFlags & CB_RESPONSE_OK) ? true : false;
    session->callbacks.onClipboardFileContentsResponse(
        session->callbacks.userData,
        response->streamId,
        ok,
        ok ? response->requestedData : NULL,
        ok ? response->cbRequested : 0
    );
    return CHANNEL_RC_OK;
}

/* MARK: - Channel Events */

/* MARK: - RemoteApp / RAIL (MS-RDPERP) */

static UINT wim_rail_send_sysparam(RailClientContext* rail, UINT32 param, UINT32 width, UINT32 height) {
    if (!rail || !rail->ClientSystemParam) return CHANNEL_RC_OK;
    RAIL_SYSPARAM_ORDER sysparam = { 0 };
    sysparam.param = param;
    switch (param) {
        case SPI_SET_DRAG_FULL_WINDOWS:
            sysparam.params = SPI_MASK_SET_DRAG_FULL_WINDOWS;
            sysparam.dragFullWindows = TRUE;
            break;
        case SPI_SET_KEYBOARD_CUES:
            sysparam.params = SPI_MASK_SET_KEYBOARD_CUES;
            sysparam.keyboardCues = FALSE;
            break;
        case SPI_SET_KEYBOARD_PREF:
            sysparam.params = SPI_MASK_SET_KEYBOARD_PREF;
            sysparam.keyboardPref = FALSE;
            break;
        case SPI_SET_MOUSE_BUTTON_SWAP:
            sysparam.params = SPI_MASK_SET_MOUSE_BUTTON_SWAP;
            sysparam.mouseButtonSwap = FALSE;
            break;
        case SPI_SET_WORK_AREA: {
            UINT16 w = (UINT16)(width > 0xFFFFu ? 0xFFFFu : width);
            UINT16 h = (UINT16)(height > 0xFFFFu ? 0xFFFFu : height);
            sysparam.params = SPI_MASK_SET_WORK_AREA;
            sysparam.workArea.left = 0;
            sysparam.workArea.top = 0;
            sysparam.workArea.right = w;
            sysparam.workArea.bottom = h;
            break;
        }
        default:
            return CHANNEL_RC_OK;
    }
    return rail->ClientSystemParam(rail, &sysparam);
}

static UINT wim_rail_complete_handshake(RailClientContext* rail) {
    WIMRDPSession* session = rail ? (WIMRDPSession*)rail->custom : NULL;
    if (!session) return CHANNEL_RC_OK;

    if (rail->ClientHandshake) {
        RAIL_HANDSHAKE_ORDER hs = { 0 };
        hs.buildNumber = 0x00001DB0u;
        UINT rc = rail->ClientHandshake(rail, &hs);
        if (rc != CHANNEL_RC_OK) return rc;
    }

    if (rail->ClientInformation) {
        RAIL_CLIENT_STATUS_ORDER status = { 0 };
        status.flags = TS_RAIL_CLIENTSTATUS_HIGH_DPI_ICONS_SUPPORTED;
        (void)rail->ClientInformation(rail, &status);
    }

    UINT32 w = session->initialWidth;
    UINT32 h = session->initialHeight;
    pthread_mutex_lock(&session->frameLock);
    if (session->rdpCtx && session->rdpCtx->gdi &&
        session->rdpCtx->gdi->width > 0 && session->rdpCtx->gdi->height > 0) {
        w = (UINT32)session->rdpCtx->gdi->width;
        h = (UINT32)session->rdpCtx->gdi->height;
    }
    pthread_mutex_unlock(&session->frameLock);
    (void)wim_rail_send_sysparam(rail, SPI_SET_DRAG_FULL_WINDOWS, w, h);
    (void)wim_rail_send_sysparam(rail, SPI_SET_KEYBOARD_CUES, w, h);
    (void)wim_rail_send_sysparam(rail, SPI_SET_KEYBOARD_PREF, w, h);
    (void)wim_rail_send_sysparam(rail, SPI_SET_MOUSE_BUTTON_SWAP, w, h);
    (void)wim_rail_send_sysparam(rail, SPI_SET_WORK_AREA, w, h);

    pthread_mutex_lock(&session->channelLock);
    session->railReady = true;
    pthread_mutex_unlock(&session->channelLock);

    fprintf(stderr, "[WinInMac][RAIL] Handshake complete (%ux%u)\n", w, h);
    if (session->callbacks.onRailReady) {
        session->callbacks.onRailReady(session->callbacks.userData);
    }

    if (session->remoteAppProgram && session->remoteAppProgram[0] != '\0' && rail->ClientExecute) {
        RAIL_EXEC_ORDER exec = { 0 };
        exec.flags = TS_RAIL_EXEC_FLAG_EXPAND_WORKINGDIRECTORY | TS_RAIL_EXEC_FLAG_EXPAND_ARGUMENTS;
        exec.RemoteApplicationProgram = session->remoteAppProgram;
        exec.RemoteApplicationWorkingDir = session->remoteAppWorkingDir ? session->remoteAppWorkingDir : "";
        exec.RemoteApplicationArguments = session->remoteAppArguments ? session->remoteAppArguments : "";
        UINT execRc = rail->ClientExecute(rail, &exec);
        fprintf(stderr, "[WinInMac][RAIL] Initial ClientExecute -> rc=%u\n", execRc);
    }
    return CHANNEL_RC_OK;
}

static UINT wim_rail_server_handshake(RailClientContext* rail, const RAIL_HANDSHAKE_ORDER* handshake) {
    fprintf(stderr,
            "[WinInMac][RAIL] ServerHandshake build=0x%x\n",
            handshake ? handshake->buildNumber : 0u);
    return wim_rail_complete_handshake(rail);
}

static UINT wim_rail_server_handshake_ex(RailClientContext* rail, const RAIL_HANDSHAKE_EX_ORDER* handshakeEx) {
    fprintf(stderr,
            "[WinInMac][RAIL] ServerHandshakeEx build=0x%x flags=0x%x\n",
            handshakeEx ? handshakeEx->buildNumber : 0u,
            handshakeEx ? handshakeEx->railHandshakeFlags : 0u);
    return wim_rail_complete_handshake(rail);
}

static UINT wim_rail_server_execute_result(RailClientContext* rail, const RAIL_EXEC_RESULT_ORDER* execResult) {
    WIMRDPSession* session = rail ? (WIMRDPSession*)rail->custom : NULL;
    if (!session || !execResult) return CHANNEL_RC_OK;
    char* exe = rail_string_to_utf8_string(&execResult->exeOrFile);
    fprintf(stderr,
            "[WinInMac][RAIL] ExecuteResult: exec=%u raw=0x%x\n",
            execResult->execResult,
            execResult->rawResult);
    if (session->callbacks.onRailExecResult) {
        session->callbacks.onRailExecResult(
            session->callbacks.userData,
            execResult->execResult,
            execResult->rawResult,
            exe ? exe : ""
        );
    }
    free(exe);
    return CHANNEL_RC_OK;
}

static UINT wim_rail_server_system_param(RailClientContext* rail, const RAIL_SYSPARAM_ORDER* sysparam) {
    (void)rail;
    (void)sysparam;
    return CHANNEL_RC_OK;
}

static UINT wim_rail_server_minmax_info(RailClientContext* rail, const RAIL_MINMAXINFO_ORDER* minMaxInfo) {
    (void)rail;
    (void)minMaxInfo;
    return CHANNEL_RC_OK;
}

static UINT wim_rail_server_local_move_size(RailClientContext* rail, const RAIL_LOCALMOVESIZE_ORDER* localMoveSize) {
    (void)rail;
    (void)localMoveSize;
    return CHANNEL_RC_OK;
}

static UINT wim_rail_server_zorder_sync(RailClientContext* rail, const RAIL_ZORDER_SYNC* zorder) {
    (void)rail;
    (void)zorder;
    return CHANNEL_RC_OK;
}

static UINT wim_rail_server_cloak(RailClientContext* rail, const RAIL_CLOAK* cloak) {
    (void)rail;
    (void)cloak;
    return CHANNEL_RC_OK;
}

static UINT wim_rail_server_get_appid_response(RailClientContext* rail,
                                               const RAIL_GET_APPID_RESP_ORDER* resp) {
    WIMRDPSession* session = rail ? (WIMRDPSession*)rail->custom : NULL;
    if (!session || !resp) return CHANNEL_RC_OK;

    char* utf8AppId = ConvertWCharNToUtf8Alloc(resp->applicationId, 260, NULL);
    fprintf(stderr,
            "[WinInMac][RAIL] AppId id=0x%x app=\"%s\"\n",
            resp->windowId,
            utf8AppId ? utf8AppId : "");
    if (session->callbacks.onRailAppId) {
        session->callbacks.onRailAppId(
            session->callbacks.userData,
            resp->windowId,
            utf8AppId ? utf8AppId : ""
        );
    }
    free(utf8AppId);
    return CHANNEL_RC_OK;
}

static BOOL wim_window_state_dispatch(rdpContext* context,
                                      const WINDOW_ORDER_INFO* orderInfo,
                                      const WINDOW_STATE_ORDER* windowState,
                                      bool isNew) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (!session || !orderInfo || !windowState || !session->callbacks.onRailWindowState) {
        return TRUE;
    }

    char* title = NULL;
    if ((orderInfo->fieldFlags & WINDOW_ORDER_FIELD_TITLE) != 0) {
        title = rail_string_to_utf8_string(&windowState->titleInfo);
    }

    WIMRailWindowState st = { 0 };
    st.windowId = orderInfo->windowId;
    st.ownerWindowId = windowState->ownerWindowId;
    st.fieldFlags = orderInfo->fieldFlags;
    st.style = windowState->style;
    st.extendedStyle = windowState->extendedStyle;
    st.showState = windowState->showState;
    st.title = title ? title : "";
    st.windowOffsetX = windowState->windowOffsetX;
    st.windowOffsetY = windowState->windowOffsetY;
    st.windowWidth = windowState->windowWidth;
    st.windowHeight = windowState->windowHeight;
    st.visibleOffsetX = windowState->visibleOffsetX;
    st.visibleOffsetY = windowState->visibleOffsetY;
    st.clientOffsetX = windowState->clientOffsetX;
    st.clientOffsetY = windowState->clientOffsetY;
    st.clientAreaWidth = windowState->clientAreaWidth;
    st.clientAreaHeight = windowState->clientAreaHeight;
    st.isNew = isNew;

    if (isNew || (orderInfo->fieldFlags & (WINDOW_ORDER_FIELD_SHOW | WINDOW_ORDER_FIELD_WND_SIZE | WINDOW_ORDER_FIELD_STYLE)) != 0) {
        fprintf(stderr,
                "[WinInMac][RAIL] %s id=0x%x flags=0x%x style=0x%x ex=0x%x show=%u rect=(%d,%d %ux%u) title=\"%s\"\n",
                isNew ? "WindowCreate" : "WindowUpdate",
                st.windowId,
                st.fieldFlags,
                st.style,
                st.extendedStyle,
                st.showState,
                st.windowOffsetX,
                st.windowOffsetY,
                st.windowWidth,
                st.windowHeight,
                st.title);
    }

    session->callbacks.onRailWindowState(session->callbacks.userData, &st);
    free(title);
    return TRUE;
}

static BOOL wim_window_create(rdpContext* context,
                              const WINDOW_ORDER_INFO* orderInfo,
                              const WINDOW_STATE_ORDER* windowState) {
    return wim_window_state_dispatch(context, orderInfo, windowState, true);
}

static BOOL wim_window_update(rdpContext* context,
                              const WINDOW_ORDER_INFO* orderInfo,
                              const WINDOW_STATE_ORDER* windowState) {
    return wim_window_state_dispatch(context, orderInfo, windowState, false);
}

static BOOL wim_window_delete(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (orderInfo) {
        fprintf(stderr, "[WinInMac][RAIL] WindowDelete id=0x%x\n", orderInfo->windowId);
    }
    if (session && orderInfo && session->callbacks.onRailWindowDeleted) {
        session->callbacks.onRailWindowDeleted(session->callbacks.userData, orderInfo->windowId);
    }
    return TRUE;
}

static BOOL wim_monitored_desktop(rdpContext* context,
                                  const WINDOW_ORDER_INFO* orderInfo,
                                  const MONITORED_DESKTOP_ORDER* monitored) {
    (void)orderInfo;
    WIMRDPSession* session = wim_session_from_context(context);
    if (monitored) {
        fprintf(stderr,
                "[WinInMac][RAIL] MonitoredDesktop active=0x%x count=%u\n",
                monitored->activeWindowId,
                monitored->numWindowIds);
    }
    if (session && monitored && session->callbacks.onRailZOrderChanged) {
        session->callbacks.onRailZOrderChanged(
            session->callbacks.userData,
            monitored->activeWindowId,
            monitored->windowIds,
            monitored->numWindowIds
        );
    }
    return TRUE;
}

static BOOL wim_non_monitored_desktop(rdpContext* context, const WINDOW_ORDER_INFO* orderInfo) {
    (void)context;
    (void)orderInfo;
    return TRUE;
}

static BOOL wim_window_icon(rdpContext* context,
                            const WINDOW_ORDER_INFO* orderInfo,
                            const WINDOW_ICON_ORDER* windowIcon) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (!session || !orderInfo || !windowIcon || !windowIcon->iconInfo ||
        !session->callbacks.onRailWindowIcon) {
        return TRUE;
    }

    const ICON_INFO* info = windowIcon->iconInfo;
    WIMRailWindowIcon icon = { 0 };
    icon.windowId = orderInfo->windowId;
    icon.cacheId = info->cacheId;
    icon.cacheEntry = info->cacheEntry;
    icon.bpp = info->bpp;
    icon.width = info->width;
    icon.height = info->height;
    icon.isBig = ((orderInfo->fieldFlags & WINDOW_ORDER_FIELD_ICON_BIG) != 0);
    icon.bitsColor = info->bitsColor;
    icon.cbBitsColor = info->cbBitsColor;
    icon.bitsMask = info->bitsMask;
    icon.cbBitsMask = info->cbBitsMask;
    icon.colorTable = info->colorTable;
    icon.cbColorTable = info->cbColorTable;

    if (icon.isBig || icon.width >= 32) {
        fprintf(stderr,
                "[WinInMac][RAIL] WindowIcon id=0x%x %ux%u bpp=%u big=%d\n",
                icon.windowId,
                icon.width,
                icon.height,
                icon.bpp,
                icon.isBig ? 1 : 0);
    }

    session->callbacks.onRailWindowIcon(session->callbacks.userData, &icon);
    return TRUE;
}

static BOOL wim_window_cached_icon(rdpContext* context,
                                   const WINDOW_ORDER_INFO* orderInfo,
                                   const WINDOW_CACHED_ICON_ORDER* windowCachedIcon) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (!session || !orderInfo || !windowCachedIcon ||
        !session->callbacks.onRailWindowCachedIcon) {
        return TRUE;
    }

    bool isBig = ((orderInfo->fieldFlags & WINDOW_ORDER_FIELD_ICON_BIG) != 0);
    session->callbacks.onRailWindowCachedIcon(
        session->callbacks.userData,
        orderInfo->windowId,
        windowCachedIcon->cachedIcon.cacheId,
        windowCachedIcon->cachedIcon.cacheEntry,
        isBig
    );
    return TRUE;
}

static void wim_on_channel_connected(void* context, const ChannelConnectedEventArgs* e) {
    rdpContext* rdpCtx = (rdpContext*)context;
    WIMRDPSession* session = wim_session_from_context(rdpCtx);
    if (!session || !e || !e->name) {
        freerdp_client_OnChannelConnectedEventHandler(context, e);
        return;
    }

    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        fprintf(stderr, "[WinInMac][RDP] Channel connected: %s\n", e->name);
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        fprintf(stderr, "[WinInMac][RDP] Channel connected: %s\n", e->name);
        DispClientContext* disp = (DispClientContext*)e->pInterface;
        if (disp) {
            pthread_mutex_lock(&session->channelLock);
            disp->custom = session;
            disp->DisplayControlCaps = wim_disp_caps;
            session->disp = disp;
            pthread_mutex_unlock(&session->channelLock);
        }
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        fprintf(stderr, "[WinInMac][RDP] Channel connected: %s\n", e->name);
        CliprdrClientContext* cliprdr = (CliprdrClientContext*)e->pInterface;
        if (cliprdr) {
            pthread_mutex_lock(&session->channelLock);
            cliprdr->custom = session;
            cliprdr->MonitorReady = wim_cliprdr_monitor_ready;
            cliprdr->ServerCapabilities = wim_cliprdr_server_capabilities;
            cliprdr->ServerFormatList = wim_cliprdr_server_format_list;
            cliprdr->ServerFormatListResponse = wim_cliprdr_server_format_list_response;
            cliprdr->ServerLockClipboardData = wim_cliprdr_server_lock_clipboard_data;
            cliprdr->ServerUnlockClipboardData = wim_cliprdr_server_unlock_clipboard_data;
            cliprdr->ServerFormatDataRequest = wim_cliprdr_server_format_data_request;
            cliprdr->ServerFormatDataResponse = wim_cliprdr_server_format_data_response;
            cliprdr->ServerFileContentsRequest = wim_cliprdr_server_file_contents_request;
            cliprdr->ServerFileContentsResponse = wim_cliprdr_server_file_contents_response;
            session->cliprdr = cliprdr;
            session->clipChannelConnected = true;
            session->clipboardReady = false;
            wim_clip_queue_clear_locked(session);
            pthread_mutex_unlock(&session->channelLock);

            WIMClipboardEvent ev = { 0 };
            ev.kind = WIM_CLIP_EVENT_CHANNEL_CONNECTED;
            ev.ok = true;
            wim_emit_clipboard_event(session, &ev);
        }
    } else if (strcmp(e->name, RAIL_SVC_CHANNEL_NAME) == 0) {
        fprintf(stderr, "[WinInMac][RDP] Channel connected: %s\n", e->name);
        RailClientContext* rail = (RailClientContext*)e->pInterface;
        if (rail) {
            pthread_mutex_lock(&session->channelLock);
            rail->custom = session;
            rail->ServerHandshake = wim_rail_server_handshake;
            rail->ServerHandshakeEx = wim_rail_server_handshake_ex;
            rail->ServerExecuteResult = wim_rail_server_execute_result;
            rail->ServerSystemParam = wim_rail_server_system_param;
            rail->ServerMinMaxInfo = wim_rail_server_minmax_info;
            rail->ServerLocalMoveSize = wim_rail_server_local_move_size;
            rail->ServerZOrderSync = wim_rail_server_zorder_sync;
            rail->ServerCloak = wim_rail_server_cloak;
            rail->ServerGetAppIdResponse = wim_rail_server_get_appid_response;
            session->rail = rail;
            pthread_mutex_unlock(&session->channelLock);
        }
    }

    freerdp_client_OnChannelConnectedEventHandler(context, e);
}

static void wim_on_channel_disconnected(void* context, const ChannelDisconnectedEventArgs* e) {
    rdpContext* rdpCtx = (rdpContext*)context;
    WIMRDPSession* session = wim_session_from_context(rdpCtx);
    bool emitClipDisconnected = false;
    if (session && e && e->name) {
        pthread_mutex_lock(&session->channelLock);
        if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
            session->disp = NULL;
        } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
            emitClipDisconnected = session->clipChannelConnected;
            session->cliprdr = NULL;
            session->clipChannelConnected = false;
            session->clipboardReady = false;
            session->hasServerClipCaps = false;
            session->serverUseLongFormatNames = false;
            session->serverClipFlags = 0;
            session->negotiatedClipFlags = 0;
            wim_clip_queue_clear_locked(session);
        } else if (strcmp(e->name, RAIL_SVC_CHANNEL_NAME) == 0) {
            session->rail = NULL;
            session->railReady = false;
        }
        pthread_mutex_unlock(&session->channelLock);
    }
    if (session && emitClipDisconnected) {
        fprintf(stderr, "[WinInMac][RDP] Channel disconnected: %s\n", CLIPRDR_SVC_CHANNEL_NAME);
        WIMClipboardEvent ev = { 0 };
        ev.kind = WIM_CLIP_EVENT_CHANNEL_DISCONNECTED;
        ev.ok = false;
        wim_emit_clipboard_event(session, &ev);
    }
    freerdp_client_OnChannelDisconnectedEventHandler(context, e);
}

/* MARK: - Remote Pointer (Cursor) Callbacks */

static BOOL wim_pointer_new(rdpContext* context, rdpPointer* pointer) {
    if (!context || !pointer) return FALSE;
    WIMPointer* wp = (WIMPointer*)pointer;
    wp->bgraData = NULL;
    wp->width = 0;
    wp->height = 0;
    wp->hotX = 0;
    wp->hotY = 0;

    if (pointer->width == 0 || pointer->height == 0 ||
        pointer->width > 384 || pointer->height > 384) {
        return TRUE;
    }

    size_t pixelCount = (size_t)pointer->width * (size_t)pointer->height;
    if (pixelCount > SIZE_MAX / 4u) {
        return TRUE;
    }
    uint8_t* bgra = (uint8_t*)calloc(pixelCount, 4u);
    if (!bgra) {
        return TRUE;
    }

    const gdiPalette* palette = context->gdi ? &context->gdi->palette : NULL;
    BOOL ok = freerdp_image_copy_from_pointer_data(
        bgra,
        PIXEL_FORMAT_BGRA32,
        pointer->width * 4u,
        0,
        0,
        pointer->width,
        pointer->height,
        pointer->xorMaskData,
        pointer->lengthXorMask,
        pointer->andMaskData,
        pointer->lengthAndMask,
        pointer->xorBpp,
        palette
    );
    if (!ok) {
        free(bgra);
        return TRUE;
    }

    wp->bgraData = bgra;
    wp->width = pointer->width;
    wp->height = pointer->height;
    wp->hotX = (pointer->xPos < pointer->width) ? pointer->xPos : 0;
    wp->hotY = (pointer->yPos < pointer->height) ? pointer->yPos : 0;
    return TRUE;
}

static void wim_pointer_free(rdpContext* context, rdpPointer* pointer) {
    (void)context;
    if (!pointer) return;
    WIMPointer* wp = (WIMPointer*)pointer;
    free(wp->bgraData);
    wp->bgraData = NULL;
    wp->width = 0;
    wp->height = 0;
}

static BOOL wim_pointer_set(rdpContext* context, rdpPointer* pointer) {
    WIMRDPSession* session = wim_session_from_context(context);
    WIMPointer* wp = (WIMPointer*)pointer;
    if (session && wp && wp->bgraData && wp->width > 0 && wp->height > 0 &&
        session->callbacks.onPointerSet) {
        session->callbacks.onPointerSet(
            session->callbacks.userData,
            wp->bgraData,
            wp->width,
            wp->height,
            wp->hotX,
            wp->hotY
        );
    }
    return TRUE;
}

static BOOL wim_pointer_set_null(rdpContext* context) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (session && session->callbacks.onPointerSetNull) {
        session->callbacks.onPointerSetNull(session->callbacks.userData);
    }
    return TRUE;
}

static BOOL wim_pointer_set_default(rdpContext* context) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (session && session->callbacks.onPointerSetDefault) {
        session->callbacks.onPointerSetDefault(session->callbacks.userData);
    }
    return TRUE;
}

static BOOL wim_pointer_set_position(rdpContext* context, UINT32 x, UINT32 y) {
    (void)context;
    (void)x;
    (void)y;
    return TRUE;
}

/* MARK: - Update & GDI Callbacks */

static BOOL wim_begin_paint(rdpContext* context) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (!session) return FALSE;
    pthread_mutex_lock(&session->frameLock);
    if (!context->gdi || !context->gdi->primary ||
        !context->gdi->primary->hdc || !context->gdi->primary->hdc->hwnd ||
        !context->gdi->primary->hdc->hwnd->invalid) {
        pthread_mutex_unlock(&session->frameLock);
        return FALSE;
    }
    session->paintLockDepth++;
    context->gdi->primary->hdc->hwnd->invalid->null = TRUE;
    return TRUE;
}

static BOOL wim_end_paint(rdpContext* context) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (!session) return FALSE;
    pthread_mutex_lock(&session->frameLock);
    if (session->paintLockDepth == 0) {
        pthread_mutex_unlock(&session->frameLock);
        return TRUE;
    }
    session->paintLockDepth--;

    rdpGdi* gdi = context->gdi;
    UINT32 x = 0, y = 0, w = 0, h = 0;
    bool shouldNotify = false;

    if (gdi && gdi->primary && gdi->primary->hdc && gdi->primary->hdc->hwnd) {
        HGDI_RGN inv = gdi->primary->hdc->hwnd->invalid;
        if (inv && !inv->null && inv->w > 0 && inv->h > 0 && gdi->width > 0 && gdi->height > 0) {
            int64_t x1 = inv->x > 0 ? (int64_t)inv->x : 0;
            int64_t y1 = inv->y > 0 ? (int64_t)inv->y : 0;
            int64_t x2 = (int64_t)inv->x + (int64_t)inv->w;
            int64_t y2 = (int64_t)inv->y + (int64_t)inv->h;
            if (x2 > (int64_t)gdi->width) x2 = (int64_t)gdi->width;
            if (y2 > (int64_t)gdi->height) y2 = (int64_t)gdi->height;
            if (x2 > x1 && y2 > y1) {
                x = (UINT32)x1;
                y = (UINT32)y1;
                w = (UINT32)(x2 - x1);
                h = (UINT32)(y2 - y1);

                if (!session->hasDirty) {
                    session->dirtyMinX = x;
                    session->dirtyMinY = y;
                    session->dirtyMaxX = (UINT32)x2;
                    session->dirtyMaxY = (UINT32)y2;
                    session->hasDirty = true;
                } else {
                    if (x < session->dirtyMinX) session->dirtyMinX = x;
                    if (y < session->dirtyMinY) session->dirtyMinY = y;
                    if ((UINT32)x2 > session->dirtyMaxX) session->dirtyMaxX = (UINT32)x2;
                    if ((UINT32)y2 > session->dirtyMaxY) session->dirtyMaxY = (UINT32)y2;
                }
                shouldNotify = !atomic_exchange(&session->frameNotifyPending, true);
            }
        }
    }

    pthread_mutex_unlock(&session->frameLock);
    pthread_mutex_unlock(&session->frameLock);

    if (shouldNotify && session->callbacks.onFrameUpdated) {
        session->callbacks.onFrameUpdated(session->callbacks.userData, x, y, w, h);
    }
    return TRUE;
}

static BOOL wim_desktop_resize(rdpContext* context) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (!session || !context->gdi || !context->settings) return FALSE;

    UINT32 width = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
    UINT32 height = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);

    pthread_mutex_lock(&session->frameLock);
    BOOL ok = TRUE;
    if ((UINT32)context->gdi->width != width || (UINT32)context->gdi->height != height) {
        ok = gdi_resize(context->gdi, width, height);
    }
    if (ok) {
        session->hasDirty = true;
        session->forceFullRefresh = true;
        session->dirtyMinX = 0;
        session->dirtyMinY = 0;
        session->dirtyMaxX = width;
        session->dirtyMaxY = height;
        atomic_store(&session->frameNotifyPending, false);
    }
    pthread_mutex_unlock(&session->frameLock);

    fprintf(stderr, "[WinInMac][RDP] DesktopResize: %ux%u (ok=%d)\n", width, height, ok ? 1 : 0);

    if (ok && session->callbacks.onDesktopResize) {
        session->callbacks.onDesktopResize(session->callbacks.userData, width, height);
    }
    if (ok && session->callbacks.onFrameUpdated) {
        session->callbacks.onFrameUpdated(session->callbacks.userData, 0, 0, width, height);
    }
    return ok;
}

static BOOL wim_save_session_info(rdpContext* context, UINT32 type, const void* data) {
    WIMRDPSession* session = wim_session_from_context(context);
    if (session && data) {
        if (type == INFO_TYPE_LOGON || type == INFO_TYPE_LOGON_LONG) {
            const logon_info* info = (const logon_info*)data;
            if (session->callbacks.onSessionInfo) {
                session->callbacks.onSessionInfo(session->callbacks.userData,
                                                 info->sessionId,
                                                 false,
                                                 0,
                                                 NULL);
            }
        } else if (type == INFO_TYPE_LOGON_EXTENDED_INF) {
            const logon_info_ex* infoEx = (const logon_info_ex*)data;
            if (session->callbacks.onSessionInfo) {
                session->callbacks.onSessionInfo(session->callbacks.userData,
                                                 0,
                                                 infoEx->haveCookie ? true : false,
                                                 infoEx->LogonId,
                                                 infoEx->haveCookie ? infoEx->ArcRandomBits : NULL);
            }
        }
    }
    return client_common_save_session_info(context, type, data);
}

/* MARK: - Certificate Verification */

static DWORD wim_verify_certificate_ex(freerdp* instance,
                                       const char* host,
                                       UINT16 port,
                                       const char* common_name,
                                       const char* subject,
                                       const char* issuer,
                                       const char* fingerprint,
                                       DWORD flags) {
    WIMRDPSession* session = wim_session_from_context(instance->context);
    if (!session || !session->callbacks.onVerifyCertificate) return 0;

    char* sha256 = wim_extract_sha256_fingerprint(fingerprint, flags);
    uint32_t res = session->callbacks.onVerifyCertificate(session->callbacks.userData,
                                                         host ? host : "",
                                                         port,
                                                         common_name ? common_name : "",
                                                         subject ? subject : "",
                                                         issuer ? issuer : "",
                                                         sha256 ? sha256 : "",
                                                         flags);
    free(sha256);
    if (res == 0) {
        atomic_store(&session->certRejected, true);
    }
    return res;
}

static DWORD wim_verify_changed_certificate_ex(freerdp* instance,
                                               const char* host,
                                               UINT16 port,
                                               const char* common_name,
                                               const char* subject,
                                               const char* issuer,
                                               const char* new_fingerprint,
                                               const char* old_subject,
                                               const char* old_issuer,
                                               const char* old_fingerprint,
                                               DWORD flags) {
    WIMRDPSession* session = wim_session_from_context(instance->context);
    if (!session || !session->callbacks.onVerifyChangedCertificate) return 0;

    char* newSha = wim_extract_sha256_fingerprint(new_fingerprint, flags);
    char* oldSha = wim_extract_sha256_fingerprint(old_fingerprint, flags);
    uint32_t res = session->callbacks.onVerifyChangedCertificate(session->callbacks.userData,
                                                                host ? host : "",
                                                                port,
                                                                common_name ? common_name : "",
                                                                subject ? subject : "",
                                                                issuer ? issuer : "",
                                                                newSha ? newSha : "",
                                                                old_subject ? old_subject : "",
                                                                old_issuer ? old_issuer : "",
                                                                oldSha ? oldSha : "",
                                                                flags);
    free(newSha);
    free(oldSha);
    if (res == 0) {
        atomic_store(&session->certRejected, true);
    }
    return res;
}

/* MARK: - Lifecycle Callbacks */

static void wim_apply_macos_tcp_keepalive(rdpContext* context) {
#if defined(__APPLE__) && defined(TCP_KEEPALIVE)
    if (!context) return;
    HANDLE handles[MAXIMUM_WAIT_OBJECTS];
    DWORD count = freerdp_get_event_handles(context, handles, MAXIMUM_WAIT_OBJECTS);
    for (DWORD i = 0; i < count; i++) {
        int fd = GetEventFileDescriptor(handles[i]);
        if (fd < 0) continue;
        int sockType = 0;
        socklen_t sockLen = sizeof(sockType);
        if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &sockType, &sockLen) != 0 || sockType != SOCK_STREAM) {
            continue;
        }
        int on = 1;
        int idleSeconds = 30;
        int intervalSeconds = 10;
        int maxProbes = 5;
        (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof(on));
        (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idleSeconds, sizeof(idleSeconds));
#ifdef TCP_KEEPINTVL
        (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intervalSeconds, sizeof(intervalSeconds));
#endif
#ifdef TCP_KEEPCNT
        (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &maxProbes, sizeof(maxProbes));
#endif
    }
#else
    (void)context;
#endif
}

static BOOL wim_pre_connect(freerdp* instance) {
    rdpContext* context = instance->context;
    PubSub_SubscribeChannelConnected(context->pubSub, wim_on_channel_connected);
    PubSub_SubscribeChannelDisconnected(context->pubSub, wim_on_channel_disconnected);
    return freerdp_client_load_channels(instance);
}

static BOOL wim_post_connect(freerdp* instance) {
    WIMRDPSession* session = wim_session_from_context(instance->context);
    if (!session) return FALSE;

    pthread_mutex_lock(&session->frameLock);
    if (!gdi_init(instance, PIXEL_FORMAT_BGRX32)) {
        pthread_mutex_unlock(&session->frameLock);
        return FALSE;
    }
    session->hasDirty = true;
    session->forceFullRefresh = true;
    atomic_store(&session->frameNotifyPending, false);
    UINT32 w = instance->context->gdi ? (UINT32)instance->context->gdi->width : 0;
    UINT32 h = instance->context->gdi ? (UINT32)instance->context->gdi->height : 0;
    pthread_mutex_unlock(&session->frameLock);

    if (instance->context->graphics) {
        rdpPointer pointerProto = { 0 };
        pointerProto.size = sizeof(WIMPointer);
        pointerProto.New = wim_pointer_new;
        pointerProto.Free = wim_pointer_free;
        pointerProto.Set = wim_pointer_set;
        pointerProto.SetNull = wim_pointer_set_null;
        pointerProto.SetDefault = wim_pointer_set_default;
        pointerProto.SetPosition = wim_pointer_set_position;
        graphics_register_pointer(instance->context->graphics, &pointerProto);
    }

    rdpUpdate* update = instance->context->update;
    update->BeginPaint = wim_begin_paint;
    update->EndPaint = wim_end_paint;
    update->DesktopResize = wim_desktop_resize;
    update->SaveSessionInfo = wim_save_session_info;
    if (session->remoteAppMode && update->window) {
        update->window->WindowCreate = wim_window_create;
        update->window->WindowUpdate = wim_window_update;
        update->window->WindowIcon = wim_window_icon;
        update->window->WindowCachedIcon = wim_window_cached_icon;
        update->window->WindowDelete = wim_window_delete;
        update->window->MonitoredDesktop = wim_monitored_desktop;
        update->window->NonMonitoredDesktop = wim_non_monitored_desktop;
    }

    wim_apply_macos_tcp_keepalive(instance->context);

    pthread_mutex_lock(&session->channelLock);
    atomic_store(&session->isConnected, true);
    pthread_mutex_unlock(&session->channelLock);

    fprintf(stderr, "[WinInMac][RDP] Connected desktop: %ux%u\n", w, h);
    if (session->callbacks.onConnected) {
        session->callbacks.onConnected(session->callbacks.userData, w, h);
    }
    return TRUE;
}

static void wim_post_disconnect(freerdp* instance) {
    WIMRDPSession* session = wim_session_from_context(instance->context);
    if (!session) return;

    pthread_mutex_lock(&session->channelLock);
    atomic_store(&session->isConnected, false);
    session->disp = NULL;
    session->cliprdr = NULL;
    session->clipChannelConnected = false;
    session->rail = NULL;
    session->railReady = false;
    session->clipboardReady = false;
    session->hasServerClipCaps = false;
    session->serverUseLongFormatNames = false;
    session->serverClipFlags = 0;
    session->negotiatedClipFlags = 0;
    wim_clip_queue_clear_locked(session);
    pthread_mutex_unlock(&session->channelLock);

    pthread_mutex_lock(&session->clipLock);
    wim_clear_outgoing_text_locked(session);
    wim_clear_outgoing_files_locked(session);
    wim_clear_outgoing_image_locked(session);
    wim_clear_locked_snapshots_locked(session);
    pthread_mutex_unlock(&session->clipLock);

    pthread_mutex_lock(&session->frameLock);
    uint32_t remaining = session->paintLockDepth;
    session->paintLockDepth = 0;
    gdi_free(instance);
    pthread_mutex_unlock(&session->frameLock);
    while (remaining > 0) {
        pthread_mutex_unlock(&session->frameLock);
        remaining--;
    }

    if (instance->context && instance->context->pubSub) {
        PubSub_UnsubscribeChannelConnected(instance->context->pubSub, wim_on_channel_connected);
        PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, wim_on_channel_disconnected);
    }
}

/* MARK: - Worker Thread */

static bool wim_is_remote_logoff_error(UINT32 code) {
    switch (code) {
        case FREERDP_ERROR_RPC_INITIATED_LOGOFF:
        case FREERDP_ERROR_LOGOFF_BY_USER:
        case FREERDP_ERROR_LOGON_TIMEOUT:
            return true;
        default:
            return false;
    }
}

static bool wim_is_auth_error(UINT32 code) {
    switch (code) {
        case FREERDP_ERROR_AUTHENTICATION_FAILED:
        case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
        case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
        case FREERDP_ERROR_CONNECT_ACCESS_DENIED:
        case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
        case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
        case FREERDP_ERROR_CONNECT_ACCOUNT_EXPIRED:
        case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
        case FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED:
        case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
        case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
        case FREERDP_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED:
            return true;
        default:
            return false;
    }
}

static void* wim_worker_main(void* arg) {
    WIMRDPSession* session = (WIMRDPSession*)arg;
    rdpContext* context = session->rdpCtx;
    freerdp* instance = context->instance;

    if (!freerdp_connect(instance)) {
        UINT32 err = freerdp_get_last_error(context);
        const char* errName = freerdp_get_last_error_name(err);
        const char* errStr = freerdp_get_last_error_string(err);
        if (session->callbacks.onDisconnected) {
            session->callbacks.onDisconnected(session->callbacks.userData,
                                              err,
                                              errName ? errName : "CONNECT_FAILED",
                                              wim_is_remote_logoff_error(err),
                                              wim_is_auth_error(err),
                                              atomic_load(&session->certRejected),
                                              errStr ? errStr : "Connection failed");
        }
        return NULL;
    }

    HANDLE handles[MAXIMUM_WAIT_OBJECTS];
    while (!atomic_load(&session->stopRequested) && !freerdp_shall_disconnect_context(context)) {
        DWORD count = freerdp_get_event_handles(context, handles, MAXIMUM_WAIT_OBJECTS);
        if (count == 0) {
            break;
        }
        DWORD waitStatus = WaitForMultipleObjects(count, handles, FALSE, 100);
        if (waitStatus == WAIT_FAILED) {
            break;
        }
        if (!freerdp_check_event_handles(context)) {
            break;
        }
    }

    UINT32 err = freerdp_get_last_error(context);
    const char* errName = freerdp_get_last_error_name(err);
    const char* errStr = freerdp_get_last_error_string(err);

    pthread_mutex_lock(&session->channelLock);
    atomic_store(&session->isConnected, false);
    session->disp = NULL;
    session->cliprdr = NULL;
    session->clipChannelConnected = false;
    session->rail = NULL;
    session->railReady = false;
    session->clipboardReady = false;
    session->hasServerClipCaps = false;
    wim_clip_queue_clear_locked(session);
    pthread_mutex_unlock(&session->channelLock);

    freerdp_disconnect(instance);

    if (session->callbacks.onDisconnected) {
        session->callbacks.onDisconnected(session->callbacks.userData,
                                          err,
                                          errName ? errName : "DISCONNECTED",
                                          wim_is_remote_logoff_error(err),
                                          wim_is_auth_error(err),
                                          atomic_load(&session->certRejected),
                                          errStr ? errStr : "");
    }
    return NULL;
}

/* MARK: - Public API */

static uint32_t wim_clamp_even(uint32_t value) {
    if (value < DISPLAY_CONTROL_MIN_MONITOR_WIDTH) value = DISPLAY_CONTROL_MIN_MONITOR_WIDTH;
    if (value > DISPLAY_CONTROL_MAX_MONITOR_WIDTH) value = DISPLAY_CONTROL_MAX_MONITOR_WIDTH;
    value &= ~1u;
    if (value < DISPLAY_CONTROL_MIN_MONITOR_WIDTH) value = DISPLAY_CONTROL_MIN_MONITOR_WIDTH;
    return value;
}

WIMRDPSession* wim_rdp_session_create(const WIMRDPConfig* config, WIMRDPCallbacks callbacks) {
    if (!config || !config->host) return NULL;

    WIMRDPSession* session = (WIMRDPSession*)calloc(1, sizeof(WIMRDPSession));
    if (!session) return NULL;

    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&session->frameLock, &attr);
    pthread_mutex_init(&session->channelLock, &attr);
    pthread_mutexattr_destroy(&attr);
    pthread_mutex_init(&session->clipLock, NULL);
    atomic_init(&session->frameNotifyPending, false);

    session->callbacks = callbacks;
    session->host = wim_strdup_safe(config->host);
    session->port = config->port == 0 ? 3389 : config->port;
    session->username = wim_strdup_safe(config->username ? config->username : "");
    session->password = wim_strdup_safe(config->password ? config->password : "");
    session->domain = wim_strdup_safe(config->domain ? config->domain : "");
    session->initialWidth = wim_clamp_even(config->initialWidth);
    session->initialHeight = wim_clamp_even(config->initialHeight);
    session->desktopScaleFactor = (config->desktopScaleFactor >= 150) ? 200 : 100;
    atomic_init(&session->clipboardEnabled, config->clipboardEnabled);
    atomic_init(&session->stopRequested, false);
    atomic_init(&session->isConnected, false);
    atomic_init(&session->certRejected, false);

    session->hasReconnectCookie = config->hasReconnectCookie;
    session->reconnectLogonId = config->reconnectLogonId;
    if (config->hasReconnectCookie) {
        memcpy(session->reconnectRandomBits, config->reconnectRandomBits, 16);
    }
    session->remoteAppMode = config->remoteAppMode;
    session->remoteAppProgram = wim_strdup_safe(config->remoteAppProgram ? config->remoteAppProgram : "");
    session->remoteAppWorkingDir = wim_strdup_safe(config->remoteAppWorkingDir ? config->remoteAppWorkingDir : "");
    session->remoteAppArguments = wim_strdup_safe(config->remoteAppArguments ? config->remoteAppArguments : "");
    session->audioEnabled = config->audioEnabled;
    session->sharedFolderPath = wim_strdup_safe(config->sharedFolderPath ? config->sharedFolderPath : "");
    session->sharedFolderName = wim_strdup_safe(config->sharedFolderName ? config->sharedFolderName : "");

    RDP_CLIENT_ENTRY_POINTS entryPoints = { 0 };
    entryPoints.Size = sizeof(RDP_CLIENT_ENTRY_POINTS);
    entryPoints.Version = RDP_CLIENT_INTERFACE_VERSION;
    entryPoints.ContextSize = sizeof(WIMClientContext);
    entryPoints.ClientNew = wim_client_new;
    entryPoints.ClientFree = wim_client_free;

    rdpContext* context = freerdp_client_context_new(&entryPoints);
    if (!context) {
        wim_rdp_session_destroy(session);
        return NULL;
    }

    ((WIMClientContext*)context)->session = session;
    session->rdpCtx = context;

    freerdp* instance = context->instance;
    instance->PreConnect = wim_pre_connect;
    instance->PostConnect = wim_post_connect;
    instance->PostDisconnect = wim_post_disconnect;
    instance->VerifyCertificateEx = wim_verify_certificate_ex;
    instance->VerifyChangedCertificateEx = wim_verify_changed_certificate_ex;

    rdpSettings* settings = context->settings;
    freerdp_settings_set_string(settings, FreeRDP_ServerHostname, session->host);
    freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, session->port);
    freerdp_settings_set_string(settings, FreeRDP_Username, session->username);
    freerdp_settings_set_string(settings, FreeRDP_Password, session->password);
    if (session->password) {
        size_t passLen = strlen(session->password);
        if (passLen > 0) {
            memset_s(session->password, passLen, 0, passLen);
        }
        free(session->password);
        session->password = NULL;
    }
    if (session->domain && strlen(session->domain) > 0) {
        freerdp_settings_set_string(settings, FreeRDP_Domain, session->domain);
    }

    freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, FALSE);

    freerdp_settings_set_bool(settings, FreeRDP_SupportDynamicChannels, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxH264, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxSmallCache, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxThinClient, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxSendQoeAck, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FastPathOutput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FrameMarkerCommandEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SurfaceFrameMarkerEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportHeartbeatPdu, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, TRUE);
    freerdp_settings_set_uint32(settings, FreeRDP_ConnectionType, CONNECTION_TYPE_LAN);
    freerdp_settings_set_uint32(settings,
                                FreeRDP_PerformanceFlags,
                                PERF_ENABLE_FONT_SMOOTHING | PERF_ENABLE_DESKTOP_COMPOSITION);
    freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_DisableFullWindowDrag, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_DisableMenuAnims, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_DisableThemes, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, TRUE);
    freerdp_settings_set_uint32(settings, FreeRDP_ClipboardFeatureMask, CLIPRDR_FLAG_DEFAULT_MASK);
    freerdp_settings_set_bool(settings, FreeRDP_AutoReconnectionEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_TcpKeepAlive, TRUE);
    freerdp_settings_set_uint32(settings, FreeRDP_TcpKeepAliveDelay, 30);
    freerdp_settings_set_uint32(settings, FreeRDP_TcpKeepAliveInterval, 10);
    freerdp_settings_set_uint32(settings, FreeRDP_TcpKeepAliveRetries, 5);
    freerdp_settings_set_uint32(settings, FreeRDP_TcpConnectTimeout, 10000);
    freerdp_settings_set_uint32(settings, FreeRDP_PointerCacheSize, 64);
    freerdp_settings_set_uint32(settings, FreeRDP_LargePointerFlag, LARGE_POINTER_FLAG_96x96 | LARGE_POINTER_FLAG_384x384);

    freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, session->audioEnabled ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, FALSE);
    if (session->audioEnabled) {
        const char* const rdpsndArgs[2] = { "rdpsnd", "sys:mac" };
        (void)freerdp_client_add_static_channel(settings, 2, rdpsndArgs);
    }

    if (session->sharedFolderPath && session->sharedFolderPath[0] != '\0') {
        const char* shareName = (session->sharedFolderName && session->sharedFolderName[0] != '\0')
                                    ? session->sharedFolderName
                                    : "Mac";
        freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_RedirectDrives, FALSE);
        const char* const driveArgs[3] = { "drive", shareName, session->sharedFolderPath };
        (void)freerdp_client_add_device_channel(settings, 3, driveArgs);
    }

    if (session->remoteAppMode) {
        const UINT32 railCaps = RAIL_LEVEL_SUPPORTED |
                                RAIL_LEVEL_SHELL_INTEGRATION_SUPPORTED |
                                RAIL_LEVEL_HIDE_MINIMIZED_APPS_SUPPORTED;
        freerdp_settings_set_bool(settings, FreeRDP_RemoteApplicationMode, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_DisableRemoteAppCapsCheck, TRUE);
        freerdp_settings_set_bool(settings, FreeRDP_HiDefRemoteApp, FALSE);
        freerdp_settings_set_uint32(settings, FreeRDP_RemoteWndSupportLevel, 0x00000003u);
        freerdp_settings_set_uint32(settings, FreeRDP_RemoteApplicationSupportLevel, railCaps);
        freerdp_settings_set_uint32(settings, FreeRDP_RemoteApplicationSupportMask, railCaps);
        freerdp_settings_set_uint32(settings, FreeRDP_RemoteApplicationExpandWorkingDir, 1);
        freerdp_settings_set_uint32(settings, FreeRDP_RemoteApplicationExpandCmdLine, 1);
        if (session->remoteAppProgram && session->remoteAppProgram[0] != '\0') {
            freerdp_settings_set_string(settings, FreeRDP_RemoteApplicationProgram, session->remoteAppProgram);
        }
        if (session->remoteAppWorkingDir && session->remoteAppWorkingDir[0] != '\0') {
            freerdp_settings_set_string(settings, FreeRDP_RemoteApplicationWorkingDir, session->remoteAppWorkingDir);
        }
        if (session->remoteAppArguments && session->remoteAppArguments[0] != '\0') {
            freerdp_settings_set_string(settings, FreeRDP_RemoteApplicationCmdLine, session->remoteAppArguments);
        }
    }

    {
        const char* const rdpgfxArgs[1] = { "rdpgfx" };
        freerdp_client_add_dynamic_channel(settings, 1, rdpgfxArgs);

        const char* const dispArgs[1] = { "disp" };
        freerdp_client_add_dynamic_channel(settings, 1, dispArgs);
    }

    freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, session->initialWidth);
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, session->initialHeight);
    freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, session->desktopScaleFactor);
    /* MS-RDPEDISP requires DeviceScaleFactor in {100, 140, 180}; 200 is invalid and rejected by Windows. */
    freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, 100);

    if (session->hasReconnectCookie) {
        ARC_SC_PRIVATE_PACKET scCookie = { 0 };
        scCookie.cbLen = sizeof(ARC_SC_PRIVATE_PACKET);
        scCookie.version = 1;
        scCookie.logonId = session->reconnectLogonId;
        memcpy(scCookie.arcRandomBits, session->reconnectRandomBits, 16);
        freerdp_settings_set_pointer_len(settings,
                                         FreeRDP_ServerAutoReconnectCookie,
                                         &scCookie,
                                         1);
    }

    return session;
}

bool wim_rdp_connect(WIMRDPSession* session) {
    if (!session || session->workerStarted) return false;
    atomic_store(&session->stopRequested, false);
    if (pthread_create(&session->workerThread, NULL, wim_worker_main, session) != 0) {
        return false;
    }
    session->workerStarted = true;
    return true;
}

void wim_rdp_disconnect(WIMRDPSession* session) {
    if (!session) return;
    atomic_store(&session->stopRequested, true);
    if (session->rdpCtx) {
        freerdp_abort_connect_context(session->rdpCtx);
    }
}

void wim_rdp_session_destroy(WIMRDPSession* session) {
    if (!session) return;
    wim_rdp_disconnect(session);

    if (session->workerStarted) {
        pthread_join(session->workerThread, NULL);
        session->workerStarted = false;
    }

    if (session->rdpCtx) {
        freerdp_client_context_free(session->rdpCtx);
        session->rdpCtx = NULL;
    }

    if (session->password) {
        size_t passLen = strlen(session->password);
        if (passLen > 0) {
            memset_s(session->password, passLen, 0, passLen);
        }
        free(session->password);
    }
    free(session->host);
    free(session->username);
    free(session->domain);
    free(session->remoteAppProgram);
    free(session->remoteAppWorkingDir);
    free(session->remoteAppArguments);
    free(session->sharedFolderPath);
    free(session->sharedFolderName);

    pthread_mutex_lock(&session->clipLock);
    wim_clear_outgoing_text_locked(session);
    wim_clear_outgoing_files_locked(session);
    wim_clear_outgoing_image_locked(session);
    wim_clear_locked_snapshots_locked(session);
    pthread_mutex_unlock(&session->clipLock);

    pthread_mutex_destroy(&session->frameLock);
    pthread_mutex_destroy(&session->clipLock);
    pthread_mutex_destroy(&session->channelLock);
    free(session);
}

bool wim_rdp_send_monitor_layout(WIMRDPSession* session,
                                 uint32_t width,
                                 uint32_t height,
                                 uint32_t desktopScaleFactor,
                                 uint32_t* outSentWidth,
                                 uint32_t* outSentHeight,
                                 uint32_t* outSentScaleFactor) {
    if (!session) return false;

    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->disp || !session->disp->SendMonitorLayout) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }

    uint32_t w = wim_clamp_even(width);
    uint32_t h = wim_clamp_even(height);
    if (session->maxMonitorAreaFactorA > 0 && session->maxMonitorAreaFactorB > 0) {
        uint64_t maxArea = (uint64_t)session->maxMonitorAreaFactorA * (uint64_t)session->maxMonitorAreaFactorB;
        uint64_t requestedArea = (uint64_t)w * (uint64_t)h;
        if (maxArea >= (uint64_t)DISPLAY_CONTROL_MIN_MONITOR_WIDTH * DISPLAY_CONTROL_MIN_MONITOR_HEIGHT &&
            requestedArea > maxArea) {
            double ratio = sqrt((double)maxArea / (double)requestedArea);
            w = wim_clamp_even((uint32_t)((double)w * ratio));
            h = wim_clamp_even((uint32_t)((double)h * ratio));
        }
    }
    uint32_t scale = (desktopScaleFactor >= 150) ? 200 : 100;
    if (outSentWidth) *outSentWidth = w;
    if (outSentHeight) *outSentHeight = h;
    if (outSentScaleFactor) *outSentScaleFactor = scale;

    DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
    layout.Left = 0;
    layout.Top = 0;
    layout.Width = w;
    layout.Height = h;
    layout.PhysicalWidth = (UINT32)((w * 254) / 960);
    layout.PhysicalHeight = (UINT32)((h * 254) / 960);
    if (layout.PhysicalWidth < DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_WIDTH) {
        layout.PhysicalWidth = DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_WIDTH;
    }
    if (layout.PhysicalHeight < DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_HEIGHT) {
        layout.PhysicalHeight = DISPLAY_CONTROL_MIN_PHYSICAL_MONITOR_HEIGHT;
    }
    layout.Orientation = ORIENTATION_LANDSCAPE;
    layout.DesktopScaleFactor = scale;
    layout.DeviceScaleFactor = 100;

    UINT rc = session->disp->SendMonitorLayout(session->disp, 1, &layout);
    pthread_mutex_unlock(&session->channelLock);
    fprintf(stderr,
            "[WinInMac][RDP] SendMonitorLayout %ux%u scale=%u -> rc=%u\n",
            w,
            h,
            scale,
            rc);
    return rc == CHANNEL_RC_OK;
}

void wim_rdp_set_clipboard_enabled(WIMRDPSession* session, bool enabled) {
    if (!session) return;
    atomic_store(&session->clipboardEnabled, enabled);
    if (!enabled) {
        pthread_mutex_lock(&session->clipLock);
        wim_clear_outgoing_text_locked(session);
        wim_clear_outgoing_files_locked(session);
        wim_clear_outgoing_image_locked(session);
        wim_clear_locked_snapshots_locked(session);
        pthread_mutex_unlock(&session->clipLock);

        pthread_mutex_lock(&session->channelLock);
        wim_clip_queue_clear_locked(session);
        if (atomic_load(&session->isConnected) && session->clipboardReady &&
            session->cliprdr && session->cliprdr->ClientFormatList) {
            CLIPRDR_FORMAT_LIST emptyList = { 0 };
            emptyList.common.msgType = CB_FORMAT_LIST;
            emptyList.common.msgFlags = session->serverUseLongFormatNames ? 0 : CB_ASCII_NAMES;
            emptyList.numFormats = 0;
            emptyList.formats = NULL;
            (void)++session->clipFormatListSeq;
            (void)session->cliprdr->ClientFormatList(session->cliprdr, &emptyList);
        }
        pthread_mutex_unlock(&session->channelLock);
    }
}

bool wim_rdp_clipboard_reinitialize(WIMRDPSession* session) {
    if (!session || !atomic_load(&session->clipboardEnabled)) {
        return false;
    }

    UINT capRc = CHANNEL_RC_OK;
    UINT listRc = CHANNEL_RC_OK;
    UINT32 desiredFlags = 0;
    uint32_t seq = 0;
    bool attempted = false;

    pthread_mutex_lock(&session->channelLock);
    if (atomic_load(&session->isConnected) && session->cliprdr &&
        session->cliprdr->ClientCapabilities && session->cliprdr->ClientFormatList) {
        attempted = true;
        wim_clip_queue_clear_locked(session);

        desiredFlags = CB_USE_LONG_FORMAT_NAMES |
                       CB_STREAM_FILECLIP_ENABLED |
                       CB_FILECLIP_NO_FILE_PATHS |
                       CB_CAN_LOCK_CLIPDATA |
                       CB_HUGE_FILE_SUPPORT_ENABLED;
        if (session->hasServerClipCaps) {
            desiredFlags &= session->serverClipFlags;
        } else {
            desiredFlags = 0;
        }
        session->negotiatedClipFlags = desiredFlags;
        bool useLongNames = session->serverUseLongFormatNames;

        CLIPRDR_GENERAL_CAPABILITY_SET generalCap = { 0 };
        generalCap.capabilitySetType = CB_CAPSTYPE_GENERAL;
        generalCap.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
        generalCap.version = CB_CAPS_VERSION_2;
        generalCap.generalFlags = desiredFlags;

        CLIPRDR_CAPABILITIES caps = { 0 };
        caps.cCapabilitiesSets = 1;
        caps.capabilitySets = (CLIPRDR_CAPABILITY_SET*)&generalCap;
        capRc = session->cliprdr->ClientCapabilities(session->cliprdr, &caps);

        if (capRc == CHANNEL_RC_OK) {
            CLIPRDR_FORMAT_LIST initList = { 0 };
            initList.common.msgType = CB_FORMAT_LIST;
            initList.common.msgFlags = useLongNames ? 0 : CB_ASCII_NAMES;
            initList.numFormats = 0;
            initList.formats = NULL;
            seq = ++session->clipFormatListSeq;
            listRc = session->cliprdr->ClientFormatList(session->cliprdr, &initList);
        }
        if (capRc == CHANNEL_RC_OK && listRc == CHANNEL_RC_OK) {
            session->clipboardReady = true;
        }
    }
    pthread_mutex_unlock(&session->channelLock);

    if (!attempted) {
        return false;
    }

    UINT combinedRc = (capRc != CHANNEL_RC_OK) ? capRc : listRc;
    bool ok = (combinedRc == CHANNEL_RC_OK);
    fprintf(stderr,
            "[WinInMac][Clip] Reinitialize caps=%u list=%u seq=%u flags=0x%x\n",
            capRc,
            listRc,
            seq,
            desiredFlags);

    WIMClipboardEvent ev = { 0 };
    ev.kind = WIM_CLIP_EVENT_REINIT_SENT;
    ev.seq = seq;
    ev.flags = desiredFlags;
    ev.rc = combinedRc;
    ev.ok = ok;
    wim_emit_clipboard_event(session, &ev);
    return ok;
}

bool wim_rdp_clipboard_announce_utf16(WIMRDPSession* session,
                                      const uint8_t* utf16Data,
                                      size_t byteLength) {
    if (!session || !atomic_load(&session->clipboardEnabled) ||
        !utf16Data || byteLength == 0 || byteLength > WIM_MAX_CLIPBOARD_BYTES) {
        return false;
    }

    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->cliprdr ||
        !session->cliprdr->ClientFormatList || !session->clipboardReady) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }

    uint8_t* nextBuf = (uint8_t*)malloc(byteLength);
    if (!nextBuf) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    memcpy(nextBuf, utf16Data, byteLength);

    pthread_mutex_lock(&session->clipLock);
    wim_clear_outgoing_files_locked(session);
    wim_clear_outgoing_image_locked(session);
    free(session->outgoingClipboardUtf16);
    session->outgoingClipboardUtf16 = nextBuf;
    session->outgoingClipboardLen = byteLength;
    pthread_mutex_unlock(&session->clipLock);

    CLIPRDR_FORMAT format = { 0 };
    format.formatId = CF_UNICODETEXT;
    format.formatName = NULL;

    CLIPRDR_FORMAT_LIST list = { 0 };
    list.common.msgType = CB_FORMAT_LIST;
    list.common.msgFlags = session->serverUseLongFormatNames ? 0 : CB_ASCII_NAMES;
    list.numFormats = 1;
    list.formats = &format;

    uint32_t seq = ++session->clipFormatListSeq;
    UINT rc = session->cliprdr->ClientFormatList(session->cliprdr, &list);
    pthread_mutex_unlock(&session->channelLock);

    WIMClipboardEvent ev = { 0 };
    ev.kind = WIM_CLIP_EVENT_CLIENT_FORMAT_LIST_SENT;
    ev.seq = seq;
    ev.formatId = CF_UNICODETEXT;
    ev.formatCount = 1;
    ev.encoding = (uint32_t)WIM_CLIP_ENCODING_UTF16LE;
    ev.byteLength = (uint32_t)byteLength;
    ev.rc = rc;
    ev.ok = (rc == CHANNEL_RC_OK);
    wim_emit_clipboard_event(session, &ev);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_clipboard_announce_files(WIMRDPSession* session,
                                      const WIMLocalClipboardFile* files,
                                      size_t count) {
    if (!session || !atomic_load(&session->clipboardEnabled) || !files || count == 0) {
        return false;
    }

    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->cliprdr ||
        !session->cliprdr->ClientFormatList || !session->clipboardReady ||
        !session->serverUseLongFormatNames ||
        (session->negotiatedClipFlags & CB_STREAM_FILECLIP_ENABLED) == 0) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }

    WIMOwnedLocalFile* owned = (WIMOwnedLocalFile*)calloc(count, sizeof(WIMOwnedLocalFile));
    if (!owned) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    for (size_t i = 0; i < count; i++) {
        owned[i].localPath = wim_strdup_safe(files[i].localPath ? files[i].localPath : "");
        owned[i].relativeWindowsPath = wim_strdup_safe(files[i].relativeWindowsPath ? files[i].relativeWindowsPath : "");
        if (!owned[i].localPath || !owned[i].relativeWindowsPath) {
            wim_free_owned_files(owned, i + 1);
            pthread_mutex_unlock(&session->channelLock);
            return false;
        }
        owned[i].fileSize = files[i].fileSize;
        owned[i].lastWriteTimeUnixSec = files[i].lastWriteTimeUnixSec;
        owned[i].isDirectory = files[i].isDirectory;
    }

    pthread_mutex_lock(&session->clipLock);
    wim_clear_outgoing_text_locked(session);
    wim_clear_outgoing_image_locked(session);
    wim_clear_outgoing_files_locked(session);
    session->outgoingFiles = owned;
    session->outgoingFileCount = count;
    pthread_mutex_unlock(&session->clipLock);

    CLIPRDR_FORMAT format = { 0 };
    format.formatId = WIM_LOCAL_FILEGROUP_FORMAT_ID;
    format.formatName = (char*)"FileGroupDescriptorW";

    CLIPRDR_FORMAT_LIST list = { 0 };
    list.common.msgType = CB_FORMAT_LIST;
    list.common.msgFlags = 0;
    list.numFormats = 1;
    list.formats = &format;

    uint32_t seq = ++session->clipFormatListSeq;
    UINT rc = session->cliprdr->ClientFormatList(session->cliprdr, &list);
    pthread_mutex_unlock(&session->channelLock);

    WIMClipboardEvent ev = { 0 };
    ev.kind = WIM_CLIP_EVENT_CLIENT_FORMAT_LIST_SENT;
    ev.seq = seq;
    ev.formatId = WIM_LOCAL_FILEGROUP_FORMAT_ID;
    ev.formatCount = (uint32_t)(count <= UINT32_MAX ? count : UINT32_MAX);
    ev.encoding = (uint32_t)WIM_CLIP_ENCODING_FILE_LIST;
    ev.rc = rc;
    ev.ok = (rc == CHANNEL_RC_OK);
    wim_emit_clipboard_event(session, &ev);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_clipboard_announce_image(WIMRDPSession* session,
                                      const uint8_t* pngData,
                                      size_t pngLength,
                                      const uint8_t* dibData,
                                      size_t dibLength) {
    if (!session || !atomic_load(&session->clipboardEnabled)) {
        return false;
    }
    if ((pngData == NULL || pngLength == 0) && (dibData == NULL || dibLength == 0)) {
        return false;
    }
    if (pngLength > WIM_MAX_CLIPBOARD_IMAGE_BYTES || dibLength > WIM_MAX_CLIPBOARD_IMAGE_BYTES) {
        return false;
    }

    uint8_t* pngCopy = NULL;
    if (pngData && pngLength > 0) {
        pngCopy = (uint8_t*)malloc(pngLength);
        if (!pngCopy) {
            return false;
        }
        memcpy(pngCopy, pngData, pngLength);
    }

    uint8_t* dibCopy = NULL;
    if (dibData && dibLength > 0) {
        dibCopy = (uint8_t*)malloc(dibLength);
        if (!dibCopy) {
            free(pngCopy);
            return false;
        }
        memcpy(dibCopy, dibData, dibLength);
    }

    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->cliprdr ||
        !session->cliprdr->ClientFormatList || !session->clipboardReady) {
        pthread_mutex_unlock(&session->channelLock);
        free(pngCopy);
        free(dibCopy);
        return false;
    }

    CLIPRDR_FORMAT formats[2] = { 0 };
    UINT32 numFormats = 0;
    if (session->serverUseLongFormatNames && pngCopy && pngLength > 0) {
        formats[numFormats].formatId = WIM_LOCAL_PNG_FORMAT_ID;
        formats[numFormats].formatName = (char*)"PNG";
        numFormats++;
    }
    if (dibCopy && dibLength > 0) {
        formats[numFormats].formatId = CF_DIB;
        formats[numFormats].formatName = NULL;
        numFormats++;
    }
    if (numFormats == 0) {
        pthread_mutex_unlock(&session->channelLock);
        free(pngCopy);
        free(dibCopy);
        return false;
    }

    pthread_mutex_lock(&session->clipLock);
    wim_clear_outgoing_text_locked(session);
    wim_clear_outgoing_files_locked(session);
    wim_clear_outgoing_image_locked(session);
    session->outgoingClipboardPng = pngCopy;
    session->outgoingClipboardPngLen = pngCopy ? pngLength : 0;
    session->outgoingClipboardDib = dibCopy;
    session->outgoingClipboardDibLen = dibCopy ? dibLength : 0;
    pthread_mutex_unlock(&session->clipLock);

    CLIPRDR_FORMAT_LIST list = { 0 };
    list.common.msgType = CB_FORMAT_LIST;
    list.common.msgFlags = session->serverUseLongFormatNames ? 0 : CB_ASCII_NAMES;
    list.numFormats = numFormats;
    list.formats = formats;

    uint32_t seq = ++session->clipFormatListSeq;
    UINT rc = session->cliprdr->ClientFormatList(session->cliprdr, &list);
    pthread_mutex_unlock(&session->channelLock);

    WIMClipboardEvent ev = { 0 };
    ev.kind = WIM_CLIP_EVENT_CLIENT_FORMAT_LIST_SENT;
    ev.seq = seq;
    ev.formatId = formats[0].formatId;
    ev.formatCount = numFormats;
    ev.encoding = (uint32_t)((pngLength > 0) ? WIM_CLIP_ENCODING_PNG : WIM_CLIP_ENCODING_DIB);
    ev.byteLength = (uint32_t)(pngLength > 0 ? pngLength : dibLength);
    ev.rc = rc;
    ev.ok = (rc == CHANNEL_RC_OK);
    wim_emit_clipboard_event(session, &ev);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_clipboard_lock(WIMRDPSession* session, uint32_t clipDataId) {
    if (!session || !atomic_load(&session->clipboardEnabled)) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->clipboardReady || !session->cliprdr ||
        (session->negotiatedClipFlags & CB_CAN_LOCK_CLIPDATA) == 0 ||
        !session->cliprdr->ClientLockClipboardData) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    CLIPRDR_LOCK_CLIPBOARD_DATA lockData = { 0 };
    lockData.common.msgType = CB_LOCK_CLIPDATA;
    lockData.common.dataLen = 4;
    lockData.clipDataId = clipDataId;
    UINT rc = session->cliprdr->ClientLockClipboardData(session->cliprdr, &lockData);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_clipboard_unlock(WIMRDPSession* session, uint32_t clipDataId) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->clipboardReady || !session->cliprdr ||
        (session->negotiatedClipFlags & CB_CAN_LOCK_CLIPDATA) == 0 ||
        !session->cliprdr->ClientUnlockClipboardData) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    CLIPRDR_UNLOCK_CLIPBOARD_DATA unlockData = { 0 };
    unlockData.common.msgType = CB_UNLOCK_CLIPDATA;
    unlockData.common.dataLen = 4;
    unlockData.clipDataId = clipDataId;
    UINT rc = session->cliprdr->ClientUnlockClipboardData(session->cliprdr, &unlockData);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_clipboard_request_file_size(WIMRDPSession* session,
                                         uint32_t streamId,
                                         uint32_t listIndex,
                                         bool hasClipDataId,
                                         uint32_t clipDataId) {
    if (!session || !atomic_load(&session->clipboardEnabled)) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->clipboardReady || !session->cliprdr ||
        !session->cliprdr->ClientFileContentsRequest) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    CLIPRDR_FILE_CONTENTS_REQUEST req = { 0 };
    req.common.msgType = CB_FILECONTENTS_REQUEST;
    req.streamId = streamId;
    req.listIndex = listIndex;
    req.dwFlags = FILECONTENTS_SIZE;
    req.cbRequested = 8;
    req.haveClipDataId = hasClipDataId ? TRUE : FALSE;
    req.clipDataId = clipDataId;
    UINT rc = session->cliprdr->ClientFileContentsRequest(session->cliprdr, &req);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_clipboard_request_file_range(WIMRDPSession* session,
                                          uint32_t streamId,
                                          uint32_t listIndex,
                                          uint64_t offset,
                                          uint32_t length,
                                          bool hasClipDataId,
                                          uint32_t clipDataId) {
    if (!session || !atomic_load(&session->clipboardEnabled)) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->clipboardReady || !session->cliprdr ||
        !session->cliprdr->ClientFileContentsRequest) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    CLIPRDR_FILE_CONTENTS_REQUEST req = { 0 };
    req.common.msgType = CB_FILECONTENTS_REQUEST;
    req.streamId = streamId;
    req.listIndex = listIndex;
    req.dwFlags = FILECONTENTS_RANGE;
    req.nPositionLow = (UINT32)(offset & 0xFFFFFFFFu);
    req.nPositionHigh = (UINT32)((offset >> 32) & 0xFFFFFFFFu);
    req.cbRequested = length;
    req.haveClipDataId = hasClipDataId ? TRUE : FALSE;
    req.clipDataId = clipDataId;
    UINT rc = session->cliprdr->ClientFileContentsRequest(session->cliprdr, &req);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_send_scancode(WIMRDPSession* session,
                           uint8_t scancode,
                           bool extended,
                           bool isDown) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rdpCtx || !session->rdpCtx->input) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    UINT16 flags = isDown ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE;
    if (extended) flags |= KBD_FLAGS_EXTENDED;
    bool ok = freerdp_input_send_keyboard_event(session->rdpCtx->input, flags, scancode) ? true : false;
    pthread_mutex_unlock(&session->channelLock);
    return ok;
}

bool wim_rdp_send_unicode(WIMRDPSession* session,
                          uint16_t unicodeCodeUnit,
                          bool isDown) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rdpCtx || !session->rdpCtx->input) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    UINT16 flags = isDown ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE;
    bool ok = freerdp_input_send_unicode_keyboard_event(session->rdpCtx->input, flags, unicodeCodeUnit) ? true : false;
    pthread_mutex_unlock(&session->channelLock);
    return ok;
}

bool wim_rdp_send_mouse(WIMRDPSession* session, uint16_t flags, uint16_t x, uint16_t y) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rdpCtx || !session->rdpCtx->input) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    bool ok = freerdp_input_send_mouse_event(session->rdpCtx->input, flags, x, y) ? true : false;
    pthread_mutex_unlock(&session->channelLock);
    return ok;
}

bool wim_rdp_send_extended_mouse(WIMRDPSession* session, uint16_t flags, uint16_t x, uint16_t y) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rdpCtx || !session->rdpCtx->input) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    bool ok = freerdp_input_send_extended_mouse_event(session->rdpCtx->input, flags, x, y) ? true : false;
    pthread_mutex_unlock(&session->channelLock);
    return ok;
}

bool wim_rdp_send_wheel(WIMRDPSession* session, uint16_t flags, uint16_t x, uint16_t y) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rdpCtx || !session->rdpCtx->input) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    bool ok = freerdp_input_send_mouse_event(session->rdpCtx->input, flags, x, y) ? true : false;
    pthread_mutex_unlock(&session->channelLock);
    return ok;
}

bool wim_rdp_send_focus_in(WIMRDPSession* session, uint16_t toggleFlags) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rdpCtx || !session->rdpCtx->input) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    bool ok = freerdp_input_send_focus_in_event(session->rdpCtx->input, toggleFlags) ? true : false;
    pthread_mutex_unlock(&session->channelLock);
    return ok;
}

bool wim_rdp_rail_execute(WIMRDPSession* session,
                          const char* program,
                          const char* workingDir,
                          const char* arguments) {
    if (!session || !program || program[0] == '\0') return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rail ||
        !session->railReady || !session->rail->ClientExecute) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    RAIL_EXEC_ORDER exec = { 0 };
    exec.flags = TS_RAIL_EXEC_FLAG_EXPAND_WORKINGDIRECTORY | TS_RAIL_EXEC_FLAG_EXPAND_ARGUMENTS;
    exec.RemoteApplicationProgram = program;
    exec.RemoteApplicationWorkingDir = workingDir ? workingDir : "";
    exec.RemoteApplicationArguments = arguments ? arguments : "";
    UINT rc = session->rail->ClientExecute(session->rail, &exec);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_rail_activate_window(WIMRDPSession* session, uint32_t windowId, bool enabled) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rail ||
        !session->railReady || !session->rail->ClientActivate) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    RAIL_ACTIVATE_ORDER act = { 0 };
    act.windowId = windowId;
    act.enabled = enabled ? TRUE : FALSE;
    UINT rc = session->rail->ClientActivate(session->rail, &act);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_rail_window_move(WIMRDPSession* session,
                              uint32_t windowId,
                              int16_t left,
                              int16_t top,
                              int16_t right,
                              int16_t bottom) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rail ||
        !session->railReady || !session->rail->ClientWindowMove) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    RAIL_WINDOW_MOVE_ORDER move = { 0 };
    move.windowId = windowId;
    move.left = left;
    move.top = top;
    move.right = right;
    move.bottom = bottom;
    UINT rc = session->rail->ClientWindowMove(session->rail, &move);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_rail_syscommand(WIMRDPSession* session, uint32_t windowId, uint16_t command) {
    if (!session) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rail ||
        !session->railReady || !session->rail->ClientSystemCommand) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    RAIL_SYSCOMMAND_ORDER cmd = { 0 };
    cmd.windowId = windowId;
    cmd.command = command;
    UINT rc = session->rail->ClientSystemCommand(session->rail, &cmd);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_rail_get_appid(WIMRDPSession* session, uint32_t windowId) {
    if (!session || windowId == 0) return false;
    pthread_mutex_lock(&session->channelLock);
    if (!atomic_load(&session->isConnected) || !session->rail ||
        !session->railReady || !session->rail->ClientGetAppIdRequest) {
        pthread_mutex_unlock(&session->channelLock);
        return false;
    }
    RAIL_GET_APPID_REQ_ORDER req = { 0 };
    req.windowId = windowId;
    UINT rc = session->rail->ClientGetAppIdRequest(session->rail, &req);
    pthread_mutex_unlock(&session->channelLock);
    return rc == CHANNEL_RC_OK;
}

bool wim_rdp_with_framebuffer(WIMRDPSession* session, WIMFramebufferReader reader, void* ctx) {
    if (!session || !reader || !session->rdpCtx) return false;

    pthread_mutex_lock(&session->frameLock);
    rdpGdi* gdi = session->rdpCtx->gdi;
    bool ok = false;
    if (gdi && gdi->primary_buffer && gdi->width > 0 && gdi->height > 0 && gdi->stride > 0) {
        reader(ctx, gdi->primary_buffer, (uint32_t)gdi->width, (uint32_t)gdi->height, gdi->stride);
        ok = true;
    }
    pthread_mutex_unlock(&session->frameLock);
    return ok;
}

bool wim_rdp_consume_dirty_framebuffer(WIMRDPSession* session,
                                       WIMDirtyFramebufferReader reader,
                                       void* ctx) {
    if (!session || !reader || !session->rdpCtx) return false;

    pthread_mutex_lock(&session->frameLock);
    atomic_store(&session->frameNotifyPending, false);
    bool ok = false;
    if (session->hasDirty) {
        rdpGdi* gdi = session->rdpCtx->gdi;
        if (gdi && gdi->primary_buffer && gdi->width > 0 && gdi->height > 0 && gdi->stride > 0) {
            uint32_t w = (uint32_t)gdi->width;
            uint32_t h = (uint32_t)gdi->height;
            bool full = session->forceFullRefresh;
            uint32_t dx = 0;
            uint32_t dy = 0;
            uint32_t dw = w;
            uint32_t dh = h;

            if (!full) {
                uint32_t minX = session->dirtyMinX < w ? session->dirtyMinX : 0;
                uint32_t minY = session->dirtyMinY < h ? session->dirtyMinY : 0;
                uint32_t maxX = session->dirtyMaxX <= w ? session->dirtyMaxX : w;
                uint32_t maxY = session->dirtyMaxY <= h ? session->dirtyMaxY : h;
                if (maxX > minX && maxY > minY) {
                    dx = minX;
                    dy = minY;
                    dw = maxX - minX;
                    dh = maxY - minY;
                } else {
                    full = true;
                }
            }

            session->hasDirty = false;
            session->forceFullRefresh = false;

            reader(ctx, gdi->primary_buffer, w, h, gdi->stride, dx, dy, dw, dh, full);
            ok = true;
        }
    }
    pthread_mutex_unlock(&session->frameLock);
    return ok;
}
