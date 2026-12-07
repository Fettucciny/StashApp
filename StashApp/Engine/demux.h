// A small C layer over FFmpeg for the app's own playback engine: it opens a file (a path or an
// http(s) address), hands out the video track's packets as they are stored, and decodes the
// audio track to 48 kHz stereo float samples. Swift does the rest (see DirectEngine.swift).
#ifndef SX_DEMUX_H
#define SX_DEMUX_H

#include <stdint.h>

typedef struct SXDemux SXDemux;

enum { SX_VIDEO_NONE = 0, SX_VIDEO_H264 = 1, SX_VIDEO_HEVC = 2, SX_VIDEO_OTHER = -1 };

typedef struct {
    double duration;            // seconds, 0 when unknown
    int video_codec;            // SX_VIDEO_*
    int width, height;
    int bit_depth;              // 8, 10, ... (0 unknown)
    double fps;                 // 0 when unknown
    int packaged;               // 1: the codec setup is an avcC/hvcC record (what the phone's decoder takes)
    const uint8_t *extradata;   // that record
    int extradata_size;
    int transfer;               // 0: ordinary (SDR) video, 1: HDR PQ (HDR10), 2: HDR HLG
    int subtitle_tracks;        // text subtitle tracks (see sx_subtitle)
    int has_audio;              // 1: an audio track is being decoded
    int audio_tracks;           // how many the file has
    char container[32];
    char video_name[32];
    char audio_name[32];        // set even when it can't be decoded
} SXInfo;

enum { SX_END = 0, SX_VIDEO = 1, SX_AUDIO = 2, SX_SUBTITLE = 3, SX_ERROR = -1, SX_STOPPED = -2 };

typedef struct {
    char language[16];          // as the file gives it ("eng", "chi", ...), may be empty
    char title[64];
    char codec[16];
    int ass;                    // 1: the text is an ASS dialogue line (fields before the text, override tags in braces)
} SXSubtitle;

typedef struct {
    const uint8_t *data;        // video: one access unit; audio: interleaved float32 stereo; subtitle: UTF-8 text.
                                // Valid until the next call.
    int size;                   // bytes
    int frames;                 // audio: sample frames
    int key;                    // video: a key frame
    int track;                  // subtitle: which of the subtitle tracks
    double pts, dts, duration;  // seconds from the start of the file (pts of the first sample for audio)
} SXPacket;

#define SX_AUDIO_RATE 48000
#define SX_AUDIO_CHANNELS 2

SXDemux *sx_open(const char *url, char *error, int error_size);
const SXInfo *sx_info(const SXDemux *d);
/// Describes subtitle track `index` (0 ..< subtitle_tracks). 0 on success.
int sx_subtitle(const SXDemux *d, int index, SXSubtitle *out);
/// The next piece: SX_VIDEO, SX_AUDIO, SX_END, or an error.
int sx_read(SXDemux *d, SXPacket *out);
/// Moves to the key frame at or before `seconds`. 0 on success.
int sx_seek(SXDemux *d, double seconds);
/// Makes a blocked read or open return (from another thread), before closing.
void sx_stop(SXDemux *d);
void sx_close(SXDemux *d);

#endif
