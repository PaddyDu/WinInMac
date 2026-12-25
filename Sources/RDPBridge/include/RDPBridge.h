#ifndef WININMAC_RDP_BRIDGE_H
#define WININMAC_RDP_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WIMRDPSession WIMRDPSession;

typedef struct {
    const char* host;
    uint16_t port;
    const char* username;
    const char* password;
    const char* domain;
    uint32_t initialWidth;
    uint32_t initialHeight;
    uint32_t desktopScaleFactor;
    bool clipboardEnabled;
    bool hasReconnectCookie;
    uint32_t reconnectLogonId;
    uint8_t reconnectRandomBits[16];
    bool remoteAppMode;
    const char* remoteAppProgram;
    const char* remoteAppWorkingDir;
    const char* remoteAppArguments;
    bool audioEnabled;
    const char* sharedFolderPath;
    const char* sharedFolderName;
} WIMRDPConfig;

typedef struct {
    uint32_t windowId;
    uint32_t ownerWindowId;
    uint32_t fieldFlags;
    uint32_t style;
    uint32_t extendedStyle;
    uint32_t showState;
    const char* title;
    int32_t windowOffsetX;
    int32_t windowOffsetY;
    uint32_t windowWidth;
    uint32_t windowHeight;
    int32_t visibleOffsetX;
    int32_t visibleOffsetY;
    int32_t clientOffsetX;
    int32_t clientOffsetY;
    uint32_t clientAreaWidth;
    uint32_t clientAreaHeight;
    bool isNew;
} WIMRailWindowState;

typedef struct {
    uint32_t windowId;
    uint32_t cacheId;
    uint32_t cacheEntry;
    uint32_t bpp;
    uint32_t width;
    uint32_t height;
    bool isBig;
    const uint8_t* bitsColor;
    uint32_t cbBitsColor;
    const uint8_t* bitsMask;
    uint32_t cbBitsMask;
    const uint8_t* colorTable;
    uint32_t cbColorTable;
} WIMRailWindowIcon;

typedef struct {
    uint32_t listIndex;
    const char* relativePath;
    uint64_t fileSize;
    bool hasFileSize;
    bool isDirectory;
} WIMClipboardFileItem;

typedef struct {
    const char* localPath;
    const char* relativeWindowsPath;
    uint64_t fileSize;
    uint64_t lastWriteTimeUnixSec;
    bool isDirectory;
} WIMLocalClipboardFile;

typedef enum {
    WIM_CLIP_EVENT_CHANNEL_CONNECTED = 1,
    WIM_CLIP_EVENT_CHANNEL_DISCONNECTED = 2,
    WIM_CLIP_EVENT_SERVER_CAPS = 3,
    WIM_CLIP_EVENT_MONITOR_READY = 4,
    WIM_CLIP_EVENT_CLIENT_FORMAT_LIST_SENT = 5,
    WIM_CLIP_EVENT_SERVER_FORMAT_LIST_RESPONSE = 6,
    WIM_CLIP_EVENT_SERVER_FORMAT_LIST_RECEIVED = 7,
    WIM_CLIP_EVENT_CLIENT_FORMAT_DATA_REQUEST_SENT = 8,
    WIM_CLIP_EVENT_SERVER_FORMAT_DATA_RESPONSE = 9,
    WIM_CLIP_EVENT_SERVER_FORMAT_DATA_REQUEST = 10,
    WIM_CLIP_EVENT_REINIT_SENT = 11
} WIMClipboardEventKind;

typedef struct {
    WIMClipboardEventKind kind;
    uint32_t seq;
    uint32_t flags;
    uint32_t formatId;
    uint32_t formatCount;
    uint32_t encoding;
    uint32_t rc;
    uint32_t byteLength;
    bool ok;
} WIMClipboardEvent;

typedef struct {
    void* userData;
    void (*onConnected)(void* userData, uint32_t width, uint32_t height);
    void (*onDisconnected)(void* userData,
                           uint32_t errorCode,
                           const char* errorName,
                           bool isRemoteLogoff,
                           bool isAuthFailure,
                           bool isCertRejected,
                           const char* message);
    void (*onDesktopResize)(void* userData, uint32_t width, uint32_t height);
    void (*onFrameUpdated)(void* userData, uint32_t x, uint32_t y, uint32_t width, uint32_t height);
    void (*onDisplayControlReady)(void* userData, uint32_t maxMonitors);
    uint32_t (*onVerifyCertificate)(void* userData,
                                    const char* host,
                                    uint16_t port,
                                    const char* commonName,
                                    const char* subject,
                                    const char* issuer,
                                    const char* fingerprint,
                                    uint32_t flags);
    uint32_t (*onVerifyChangedCertificate)(void* userData,
                                           const char* host,
                                           uint16_t port,
                                           const char* commonName,
                                           const char* subject,
                                           const char* issuer,
                                           const char* newFingerprint,
                                           const char* oldSubject,
                                           const char* oldIssuer,
                                           const char* oldFingerprint,
                                           uint32_t flags);
    void (*onClipboardDataReceived)(void* userData, const uint8_t* utf16Data, size_t byteLength);
    void (*onClipboardImageReceived)(void* userData,
                                     const uint8_t* data,
                                     size_t byteLength,
                                     bool isPng);
    void (*onClipboardReady)(void* userData);
    void (*onClipboardFilesAnnounced)(void* userData, const WIMClipboardFileItem* items, size_t count);
    void (*onClipboardFileContentsResponse)(void* userData,
                                            uint32_t streamId,
                                            bool ok,
                                            const uint8_t* data,
                                            size_t byteLength);
    void (*onSessionInfo)(void* userData,
                          uint32_t sessionId,
                          bool hasAutoReconnectCookie,
                          uint32_t logonId,
                          const uint8_t* randomBits16);
    void (*onRailReady)(void* userData);
    void (*onRailExecResult)(void* userData,
                             uint16_t execResult,
                             uint32_t rawResult,
                             const char* exeOrFile);
    void (*onRailWindowState)(void* userData, const WIMRailWindowState* state);
    void (*onRailWindowDeleted)(void* userData, uint32_t windowId);
    void (*onRailZOrderChanged)(void* userData,
                                uint32_t activeWindowId,
                                const uint32_t* windowIds,
                                size_t count);
    void (*onRailWindowIcon)(void* userData, const WIMRailWindowIcon* icon);
    void (*onRailWindowCachedIcon)(void* userData,
                                   uint32_t windowId,
                                   uint32_t cacheId,
                                   uint32_t cacheEntry,
                                   bool isBig);
    void (*onRailAppId)(void* userData, uint32_t windowId, const char* appId);
    void (*onPointerSet)(void* userData,
                         const uint8_t* bgraPixels,
                         uint32_t width,
                         uint32_t height,
                         uint32_t hotX,
                         uint32_t hotY);
    void (*onPointerSetNull)(void* userData);
    void (*onPointerSetDefault)(void* userData);
    void (*onClipboardEvent)(void* userData, const WIMClipboardEvent* event);
} WIMRDPCallbacks;

typedef void (*WIMFramebufferReader)(void* ctx,
                                     const uint8_t* bgraPixels,
                                     uint32_t width,
                                     uint32_t height,
                                     uint32_t stride);

typedef void (*WIMDirtyFramebufferReader)(void* ctx,
                                          const uint8_t* bgraPixels,
                                          uint32_t width,
                                          uint32_t height,
                                          uint32_t stride,
                                          uint32_t dirtyX,
                                          uint32_t dirtyY,
                                          uint32_t dirtyW,
                                          uint32_t dirtyH,
                                          bool fullRefresh);

WIMRDPSession* wim_rdp_session_create(const WIMRDPConfig* config, WIMRDPCallbacks callbacks);
void wim_rdp_session_destroy(WIMRDPSession* session);

bool wim_rdp_connect(WIMRDPSession* session);
void wim_rdp_disconnect(WIMRDPSession* session);

bool wim_rdp_send_monitor_layout(WIMRDPSession* session,
                                 uint32_t width,
                                 uint32_t height,
                                 uint32_t desktopScaleFactor,
                                 uint32_t* outSentWidth,
                                 uint32_t* outSentHeight,
                                 uint32_t* outSentScaleFactor);

void wim_rdp_set_clipboard_enabled(WIMRDPSession* session, bool enabled);
bool wim_rdp_clipboard_reinitialize(WIMRDPSession* session);
bool wim_rdp_clipboard_announce_utf16(WIMRDPSession* session,
                                      const uint8_t* utf16Data,
                                      size_t byteLength);
bool wim_rdp_clipboard_announce_image(WIMRDPSession* session,
                                      const uint8_t* pngData,
                                      size_t pngLength,
                                      const uint8_t* dibData,
                                      size_t dibLength);
bool wim_rdp_clipboard_announce_files(WIMRDPSession* session,
                                      const WIMLocalClipboardFile* files,
                                      size_t count);
bool wim_rdp_clipboard_lock(WIMRDPSession* session, uint32_t clipDataId);
bool wim_rdp_clipboard_unlock(WIMRDPSession* session, uint32_t clipDataId);
bool wim_rdp_clipboard_request_file_size(WIMRDPSession* session,
                                         uint32_t streamId,
                                         uint32_t listIndex,
                                         bool hasClipDataId,
                                         uint32_t clipDataId);
bool wim_rdp_clipboard_request_file_range(WIMRDPSession* session,
                                          uint32_t streamId,
                                          uint32_t listIndex,
                                          uint64_t offset,
                                          uint32_t length,
                                          bool hasClipDataId,
                                          uint32_t clipDataId);

bool wim_rdp_send_scancode(WIMRDPSession* session,
                           uint8_t scancode,
                           bool extended,
                           bool isDown);
bool wim_rdp_send_unicode(WIMRDPSession* session,
                          uint16_t unicodeCodeUnit,
                          bool isDown);
bool wim_rdp_send_mouse(WIMRDPSession* session, uint16_t flags, uint16_t x, uint16_t y);
bool wim_rdp_send_extended_mouse(WIMRDPSession* session, uint16_t flags, uint16_t x, uint16_t y);
bool wim_rdp_send_wheel(WIMRDPSession* session, uint16_t flags, uint16_t x, uint16_t y);
bool wim_rdp_send_focus_in(WIMRDPSession* session, uint16_t toggleFlags);

bool wim_rdp_rail_execute(WIMRDPSession* session,
                          const char* program,
                          const char* workingDir,
                          const char* arguments);
bool wim_rdp_rail_activate_window(WIMRDPSession* session, uint32_t windowId, bool enabled);
bool wim_rdp_rail_window_move(WIMRDPSession* session,
                              uint32_t windowId,
                              int16_t left,
                              int16_t top,
                              int16_t right,
                              int16_t bottom);
bool wim_rdp_rail_syscommand(WIMRDPSession* session, uint32_t windowId, uint16_t command);
bool wim_rdp_rail_get_appid(WIMRDPSession* session, uint32_t windowId);

bool wim_rdp_with_framebuffer(WIMRDPSession* session, WIMFramebufferReader reader, void* ctx);
bool wim_rdp_consume_dirty_framebuffer(WIMRDPSession* session,
                                       WIMDirtyFramebufferReader reader,
                                       void* ctx);

#ifdef __cplusplus
}
#endif

#endif
