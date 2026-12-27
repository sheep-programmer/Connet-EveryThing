#ifndef CET_MACOS_CAPTURE_H
#define CET_MACOS_CAPTURE_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
/* No function requests TCC access. Only capture requires a worker thread.
 * 0 success, 1 macOS <13, 2 unauthorized, 3 no active display/source/data, 4 timeout,
 * 5 native failure, 6 capture on main thread, 7 invalid argument, 8 invalid PCM,
 * 9 invalid image, 10 encoded JPEG exceeds the byte limit.
 * screen_authorized returns 1/0 and is available from macOS 10.15.
 */
int32_t cet_macos_screen_authorized(void);
/* Fast, synchronous, thread-independent prerequisite check:
 * macOS >=13, current CGPreflightScreenCaptureAccess, active display count.
 * No SCK enumeration, callbacks or waits. Success does not guarantee a shareable
 * source can be opened; capture performs that runtime validation.
 * Parameter retained for ABI compatibility; ignored for all values.
 */
int32_t cet_macos_audio_support(uint32_t reserved_timeout_ms);
/* Synchronous; output is never retained. bytes_written is zero on failure.
 * 1..30 seconds, capacity >= seconds*192000 and <= 8MiB.
 * PCM = 48000Hz, stereo, interleaved signed 16-bit little endian.
 * deadline includes discovery/start/capture; <= (seconds+5)*1000ms.
 * Stop acknowledgement has a separate maximum 2000ms cleanup wait.
 * Timeout/revocation seals the owned PCM, detaches output and stops the stream;
 * late discovery/start completions are cancelled/stopped too.
 */
int32_t cet_macos_audio_capture(uint32_t seconds, uint8_t *output,
                               size_t capacity, size_t *bytes_written,
                               uint32_t timeout_ms);
/* Same fast prerequisites as audio_support, no source enumeration or prompts.
 * Frames require macOS >=13 (14+ SCScreenshotManager, 13 SCStream first frame).
 */
int32_t cet_macos_frame_support(void);
/* Synchronous worker-only native capture; never spawns a subprocess.
 * 0 < capacity <= 1200000, 0 < timeout_ms <= 4000. Complete JPEG with actual
 * dimensions, both axes <=1280. All outputs are zero on failure. No caller
 * pointer is retained. Deadline includes discovery/capture/encoding; SCStream
 * stop acknowledgement has a separate <=2000ms cleanup wait. Timeout/revocation
 * seals state, detaches SCStream output and requests stop. Late discovery cannot
 * start; late one-shot pixels are dropped; late stream start requests stop again.
 */
int32_t cet_macos_frame_capture(uint8_t *output, size_t capacity,
                               size_t *bytes_written, uint32_t *width,
                               uint32_t *height, uint32_t timeout_ms);
#ifdef __cplusplus
}
#endif
#endif
