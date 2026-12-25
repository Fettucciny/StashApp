#include "demux.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>

#define SX_MAX_SUBTITLES 16

struct SXDemux {
    AVFormatContext *format;
    AVCodecContext *audio;
    SwrContext *resampler;
    AVChannelLayout in_layout;      // what the resampler was set up for
    int in_format, in_rate;
    AVPacket *packet;
    AVFrame *frame;
    int video_index, audio_index;
    int subtitle_index[SX_MAX_SUBTITLES];   // stream numbers of the text subtitle tracks
    int subtitle_kind[SX_MAX_SUBTITLES];    // 0 plain text, 1 ASS line, 2 MP4 timed text
    double start;                   // the file's own start time, taken off every timestamp
    float *pcm;
    int pcm_frames;                 // capacity
    volatile int stop;
    SXInfo info;
};

static int interrupted(void *opaque) {
    return ((SXDemux *)opaque)->stop;
}

static void copy_name(char *to, const char *from) {
    snprintf(to, 32, "%s", from ? from : "");
}

/// Which kind of text subtitle a codec is, or -1 (pictures, or something else).
static int subtitle_kind(enum AVCodecID id) {
    switch (id) {
    case AV_CODEC_ID_SUBRIP:
    case AV_CODEC_ID_TEXT:
    case AV_CODEC_ID_WEBVTT: return 0;
    case AV_CODEC_ID_ASS:
    case AV_CODEC_ID_SSA: return 1;
    case AV_CODEC_ID_MOV_TEXT: return 2;
    default: return -1;
    }
}

static double seconds(const SXDemux *d, int64_t ts, AVRational base) {
    if (ts == AV_NOPTS_VALUE) return NAN;
    return ts * av_q2d(base) - d->start;
}

SXDemux *sx_open(const char *url, char *error, int error_size) {
    SXDemux *d = calloc(1, sizeof(SXDemux));
    if (!d) return NULL;
    d->video_index = d->audio_index = -1;
    d->in_format = -1;
    int r = 0;
    const char *step = "open";

    avformat_network_init();
    d->format = avformat_alloc_context();
    d->packet = av_packet_alloc();
    d->frame = av_frame_alloc();
    if (!d->format || !d->packet || !d->frame) { r = AVERROR(ENOMEM); goto fail; }
    d->format->interrupt_callback.callback = interrupted;
    d->format->interrupt_callback.opaque = d;

    AVDictionary *options = NULL;
    if (!strncmp(url, "http", 4)) {
        av_dict_set(&options, "reconnect", "1", 0);
        av_dict_set(&options, "reconnect_streamed", "1", 0);
        av_dict_set(&options, "reconnect_delay_max", "4", 0);
        av_dict_set(&options, "rw_timeout", "15000000", 0);     // 15 s, in microseconds
        av_dict_set(&options, "multiple_requests", "1", 0);
        av_dict_set(&options, "user_agent", "StashApp", 0);
        av_dict_set(&options, "tls_verify", "1", 0);            // off by default; the address carries the API key
    }
    r = avformat_open_input(&d->format, url, NULL, &options);
    av_dict_free(&options);
    if (r < 0) goto fail;

    step = "read the file's layout";
    r = avformat_find_stream_info(d->format, NULL);
    if (r < 0) goto fail;

    AVFormatContext *f = d->format;
    d->video_index = av_find_best_stream(f, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    d->audio_index = av_find_best_stream(f, AVMEDIA_TYPE_AUDIO, -1, d->video_index, NULL, 0);
    d->start = f->start_time != AV_NOPTS_VALUE ? f->start_time / (double)AV_TIME_BASE : 0;

    SXInfo *info = &d->info;
    info->duration = f->duration > 0 ? f->duration / (double)AV_TIME_BASE : 0;
    copy_name(info->container, f->iformat ? f->iformat->name : "");
    for (unsigned i = 0; i < f->nb_streams; i++) {
        AVCodecParameters *p = f->streams[i]->codecpar;
        if (p->codec_type == AVMEDIA_TYPE_AUDIO) info->audio_tracks++;
        if (p->codec_type == AVMEDIA_TYPE_SUBTITLE && subtitle_kind(p->codec_id) >= 0
            && info->subtitle_tracks < SX_MAX_SUBTITLES) {
            d->subtitle_index[info->subtitle_tracks] = (int)i;
            d->subtitle_kind[info->subtitle_tracks] = subtitle_kind(p->codec_id);
            info->subtitle_tracks++;
            continue;
        }
        if ((int)i != d->video_index && (int)i != d->audio_index) f->streams[i]->discard = AVDISCARD_ALL;
    }

    if (d->video_index >= 0) {
        AVStream *s = f->streams[d->video_index];
        AVCodecParameters *p = s->codecpar;
        info->video_codec = p->codec_id == AV_CODEC_ID_H264 ? SX_VIDEO_H264
                          : p->codec_id == AV_CODEC_ID_HEVC ? SX_VIDEO_HEVC : SX_VIDEO_OTHER;
        info->width = p->width;
        info->height = p->height;
        copy_name(info->video_name, avcodec_get_name(p->codec_id));
        const AVPixFmtDescriptor *pix = p->format >= 0 ? av_pix_fmt_desc_get(p->format) : NULL;
        info->bit_depth = pix ? pix->comp[0].depth : 0;
        info->transfer = p->color_trc == AVCOL_TRC_SMPTE2084 ? 1 : p->color_trc == AVCOL_TRC_ARIB_STD_B67 ? 2 : 0;
        if (s->avg_frame_rate.den > 0 && s->avg_frame_rate.num > 0) info->fps = av_q2d(s->avg_frame_rate);
        info->extradata = p->extradata;
        info->extradata_size = p->extradata_size;
        // an avcC/hvcC record starts with its version (1); raw parameter sets start with 00 00 (00) 01
        const uint8_t *e = p->extradata;
        int raw = p->extradata_size >= 4 && e[0] == 0 && e[1] == 0 && (e[2] == 1 || (e[2] == 0 && e[3] == 1));
        info->packaged = p->extradata_size > 6 && !raw;
    }

    if (d->audio_index >= 0) {
        AVStream *s = f->streams[d->audio_index];
        copy_name(info->audio_name, avcodec_get_name(s->codecpar->codec_id));
        const AVCodec *codec = avcodec_find_decoder(s->codecpar->codec_id);
        if (codec) {
            d->audio = avcodec_alloc_context3(codec);
            if (d->audio && avcodec_parameters_to_context(d->audio, s->codecpar) >= 0) {
                d->audio->pkt_timebase = s->time_base;
                if (avcodec_open2(d->audio, codec, NULL) >= 0) info->has_audio = 1;
            }
            if (!info->has_audio) avcodec_free_context(&d->audio);
        }
        if (!info->has_audio) s->discard = AVDISCARD_ALL;
    }
    return d;

fail:
    if (error && error_size > 0) {
        char reason[128] = "";
        av_strerror(r, reason, sizeof(reason));
        snprintf(error, error_size, "Couldn't %s: %s", step, reason);
    }
    sx_close(d);
    return NULL;
}

const SXInfo *sx_info(const SXDemux *d) {
    return &d->info;
}

int sx_subtitle(const SXDemux *d, int index, SXSubtitle *out) {
    if (index < 0 || index >= d->info.subtitle_tracks) return -1;
    memset(out, 0, sizeof(*out));
    AVStream *s = d->format->streams[d->subtitle_index[index]];
    const AVDictionaryEntry *e = av_dict_get(s->metadata, "language", NULL, 0);
    snprintf(out->language, sizeof(out->language), "%s", e ? e->value : "");
    e = av_dict_get(s->metadata, "title", NULL, 0);
    snprintf(out->title, sizeof(out->title), "%s", e ? e->value : "");
    snprintf(out->codec, sizeof(out->codec), "%s", avcodec_get_name(s->codecpar->codec_id));
    out->ass = d->subtitle_kind[index] == 1;
    return 0;
}

/// Decoded audio in `frame` -> 48 kHz stereo floats appended at `have` frames. Returns the new count.
static int convert(SXDemux *d, int have) {
    AVFrame *fr = d->frame;
    if (!d->resampler || d->in_format != fr->format || d->in_rate != fr->sample_rate
        || av_channel_layout_compare(&d->in_layout, &fr->ch_layout) != 0) {
        swr_free(&d->resampler);
        AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
        AVChannelLayout in = {0};
        if (fr->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC || fr->ch_layout.nb_channels <= 0
            || !av_channel_layout_check(&fr->ch_layout)) {
            av_channel_layout_default(&in, fr->ch_layout.nb_channels > 0 ? fr->ch_layout.nb_channels : 2);
        } else if (av_channel_layout_copy(&in, &fr->ch_layout) < 0) {
            return have;
        }
        int r = swr_alloc_set_opts2(&d->resampler, &stereo, AV_SAMPLE_FMT_FLT, SX_AUDIO_RATE,
                                    &in, fr->format, fr->sample_rate, 0, NULL);
        av_channel_layout_uninit(&in);
        if (r < 0 || swr_init(d->resampler) < 0) {
            swr_free(&d->resampler);
            return have;
        }
        av_channel_layout_uninit(&d->in_layout);
        av_channel_layout_copy(&d->in_layout, &fr->ch_layout);
        d->in_format = fr->format;
        d->in_rate = fr->sample_rate;
    }
    int room = swr_get_out_samples(d->resampler, fr->nb_samples);
    if (room <= 0) return have;
    if (have + room > d->pcm_frames) {
        int want = (have + room) * 2;
        float *grown = realloc(d->pcm, (size_t)want * SX_AUDIO_CHANNELS * sizeof(float));
        if (!grown) return have;
        d->pcm = grown;
        d->pcm_frames = want;
    }
    uint8_t *out[1] = { (uint8_t *)(d->pcm + (size_t)have * SX_AUDIO_CHANNELS) };
    int made = swr_convert(d->resampler, out, room, (const uint8_t **)fr->extended_data, fr->nb_samples);
    return made > 0 ? have + made : have;
}

int sx_read(SXDemux *d, SXPacket *out) {
    memset(out, 0, sizeof(*out));
    int failures = 0;
    for (;;) {
        av_packet_unref(d->packet);
        if (d->stop) return SX_STOPPED;
        int r = av_read_frame(d->format, d->packet);
        if (r == AVERROR_EOF) return SX_END;
        if (r == AVERROR(EAGAIN)) continue;
        if (r < 0) {
            if (d->stop) return SX_STOPPED;
            if (d->format->pb && d->format->pb->eof_reached && !d->format->pb->error) return SX_END;
            if (++failures > 8) return SX_ERROR;
            continue;
        }
        AVPacket *p = d->packet;
        AVStream *s = d->format->streams[p->stream_index];

        if (p->stream_index == d->video_index) {
            out->data = p->data;
            out->size = p->size;
            out->key = (p->flags & AV_PKT_FLAG_KEY) != 0;
            out->pts = seconds(d, p->pts != AV_NOPTS_VALUE ? p->pts : p->dts, s->time_base);
            out->dts = seconds(d, p->dts != AV_NOPTS_VALUE ? p->dts : p->pts, s->time_base);
            out->duration = p->duration > 0 ? p->duration * av_q2d(s->time_base) : 0;
            if (p->size <= 0 || isnan(out->pts)) continue;
            return SX_VIDEO;
        }

        int subtitle = -1;
        for (int i = 0; i < d->info.subtitle_tracks; i++) {
            if (d->subtitle_index[i] == p->stream_index) subtitle = i;
        }
        if (subtitle >= 0) {
            const uint8_t *text = p->data;
            int size = p->size;
            if (d->subtitle_kind[subtitle] == 2) {          // MP4 timed text: a 2-byte length, then the text
                if (size < 2) continue;
                int length = (text[0] << 8) | text[1];
                text += 2;
                size = length < size - 2 ? length : size - 2;
            }
            out->pts = seconds(d, p->pts != AV_NOPTS_VALUE ? p->pts : p->dts, s->time_base);
            if (size <= 0 || isnan(out->pts)) continue;
            out->data = text;
            out->size = size;
            out->track = subtitle;
            out->duration = p->duration > 0 ? p->duration * av_q2d(s->time_base) : 0;
            return SX_SUBTITLE;
        }

        if (p->stream_index == d->audio_index && d->audio) {
            if (avcodec_send_packet(d->audio, p) < 0) continue;
            int frames = 0;
            double first = NAN;
            while (avcodec_receive_frame(d->audio, d->frame) == 0) {
                if (isnan(first)) {
                    int64_t ts = d->frame->best_effort_timestamp != AV_NOPTS_VALUE
                        ? d->frame->best_effort_timestamp : d->frame->pts;
                    first = seconds(d, ts, s->time_base);
                }
                frames = convert(d, frames);
                av_frame_unref(d->frame);
            }
            if (frames <= 0) continue;
            if (isnan(first)) first = seconds(d, p->pts != AV_NOPTS_VALUE ? p->pts : p->dts, s->time_base);
            out->data = (const uint8_t *)d->pcm;
            out->frames = frames;
            out->size = frames * SX_AUDIO_CHANNELS * (int)sizeof(float);
            out->pts = first;                       // may be NaN: the caller continues from the last piece
            out->duration = frames / (double)SX_AUDIO_RATE;
            return SX_AUDIO;
        }
    }
}

int sx_seek(SXDemux *d, double to) {
    if (to < 0) to = 0;
    int64_t ts = (int64_t)((to + d->start) * AV_TIME_BASE);
    int r = av_seek_frame(d->format, -1, ts, AVSEEK_FLAG_BACKWARD);
    if (r < 0) r = av_seek_frame(d->format, -1, ts, AVSEEK_FLAG_ANY);
    if (d->audio) avcodec_flush_buffers(d->audio);
    swr_free(&d->resampler);
    return r < 0 ? -1 : 0;
}

void sx_stop(SXDemux *d) {
    if (d) d->stop = 1;
}

void sx_close(SXDemux *d) {
    if (!d) return;
    swr_free(&d->resampler);
    av_channel_layout_uninit(&d->in_layout);
    avcodec_free_context(&d->audio);
    av_packet_free(&d->packet);
    av_frame_free(&d->frame);
    if (d->format) avformat_close_input(&d->format);
    free(d->pcm);
    free(d);
}
