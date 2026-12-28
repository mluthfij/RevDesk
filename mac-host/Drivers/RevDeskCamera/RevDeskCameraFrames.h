// The frame file shared by RevDesk.app (writer, RevDeskHostLib/DalFrameWriter.swift) and the
// RevDesk Camera DAL plug-in (reader, RevDeskCameraDAL.c), loaded inside apps such as Firefox-based browsers.
//
// /tmp/com.revdesk.camera.<uid>, mode 0600, mmap'ed by both sides:
//   [header: 4096 bytes][slot 0: height * bytesPerRow][slot 1: same]
// A seqlock: the writer fills slot (sequence + 1) & 1, then publishes sequence + 1. The reader
// copies slot sequence & 1 and drops the copy if the sequence moved by 2 or more meanwhile.
#ifndef REVDESK_CAMERA_FRAMES_H
#define REVDESK_CAMERA_FRAMES_H

#include <stdint.h>

#define REVDESK_CAMERA_MAGIC 0x544D4346u /* 'TMCF' */
#define REVDESK_CAMERA_VERSION 1u
#define REVDESK_CAMERA_WIDTH 1280u
#define REVDESK_CAMERA_HEIGHT 720u
#define REVDESK_CAMERA_BYTES_PER_ROW (REVDESK_CAMERA_WIDTH * 4u) /* 32BGRA */
#define REVDESK_CAMERA_HEADER_SIZE 4096u
#define REVDESK_CAMERA_SLOT_SIZE (REVDESK_CAMERA_HEIGHT * REVDESK_CAMERA_BYTES_PER_ROW)
#define REVDESK_CAMERA_FILE_SIZE (REVDESK_CAMERA_HEADER_SIZE + 2u * REVDESK_CAMERA_SLOT_SIZE)
/// A frame older than this is stale: the plug-in shows its placeholder instead.
#define REVDESK_CAMERA_STALE_NS 1000000000ull

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t bytesPerRow;
    uint32_t reserved;
    uint64_t sequence;      /* frames published; the newest is in slot sequence & 1 */
    uint64_t updatedNanos;  /* clock_gettime_nsec_np(CLOCK_UPTIME_RAW) of the newest frame */
} RevDeskCameraHeader;

#endif
