/* 接口和分工见 include/CuvenVx/CuvenVx.h。这是 Cuven 自己写的，不属于 FFmpeg */
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "libavcodec/avcodec.h"
#include "libavfilter/avfilter.h"
#include "libavfilter/buffersink.h"
#include "libavfilter/buffersrc.h"
#include "libavformat/avformat.h"
#include "libavutil/dovi_meta.h"
#include "libavutil/intreadwrite.h"
#include "libavutil/opt.h"
#include "libavutil/pixdesc.h"

_Static_assert(VX_NONE == AV_NOPTS_VALUE, "时间没写：两边用同一个数");

struct VX {
    VXSource source;
    int64_t pos;
    AVIOContext *io;
    AVFormatContext *fc;
    AVPacket *packet;
    /* 杜比配置：每条流一份，25 个字节够了 */
    uint8_t (*dolby)[24];
    /* FLV 写的是毫秒：换成 90 kHz，和 TS、VOB 一样，没有索引时好按位置推时刻（EngineClock） */
    int scale;
};

static int stopped(VX *v) { return v->source.stop && v->source.stop(v->source.opaque); }
static int interrupt(void *o) { return stopped(o); }

static int io_read(void *o, uint8_t *to, int len) {
    VX *v = o;
    if (v->pos >= v->source.size) return AVERROR_EOF;
    if (len > v->source.size - v->pos) len = (int)(v->source.size - v->pos);
    int n = v->source.read(v->source.opaque, v->pos, to, len);
    if (n < 0) return AVERROR_EXIT;
    if (n == 0) return AVERROR_EOF;
    v->pos += n;
    return n;
}

static int64_t io_seek(void *o, int64_t to, int whence) {
    VX *v = o;
    if (whence == AVSEEK_SIZE) return v->source.size;
    whence &= ~AVSEEK_FORCE;
    if (whence == SEEK_CUR) to += v->pos;
    else if (whence == SEEK_END) to += v->source.size;
    else if (whence != SEEK_SET) return AVERROR(EINVAL);
    if (to < 0) return AVERROR(EINVAL);
    return v->pos = to;
}

static void quiet(void) { av_log_set_level(getenv("CUVENVX_LOG") ? AV_LOG_INFO : AV_LOG_QUIET); }

VX *vx_open(const VXSource *source, const char *name, int probe, int *error) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, quiet);
    int ignored;
    if (!error) error = &ignored;
    *error = 3;
    VX *v = calloc(1, sizeof *v);
    if (!v) return NULL;
    v->source = *source;
    v->packet = av_packet_alloc();
    v->fc = avformat_alloc_context();
    uint8_t *buffer = av_malloc(64 << 10);
    if (buffer) v->io = avio_alloc_context(buffer, 64 << 10, 0, v, io_read, NULL, io_seek);
    if (!v->packet || !v->fc || !v->io) {
        if (!v->io) av_free(buffer);
        vx_close(v);
        return NULL;
    }
    v->scale = 1;
    AVFormatContext *fc = v->fc;
    fc->pb = v->io;
    fc->flags |= AVFMT_FLAG_CUSTOM_IO;
    fc->interrupt_callback = (AVIOInterruptCB){interrupt, v};
    /* 33 位的时间绕回来、断档、片长，都由 Swift 那边按位置算（EngineClock）：这里原样给 */
    fc->correct_ts_overflow = 0;
    fc->skip_estimate_duration_from_pts = 1;
    fc->probesize = 6 << 20;
    fc->max_analyze_duration = 4 * AV_TIME_BASE;
    fc->max_streams = 256;
    int r = avformat_open_input(&v->fc, name, NULL, NULL);
    if (r < 0) {
        /* 打开失败时 fc 已经被放掉了 */
        v->fc = NULL;
        *error = stopped(v) || r == AVERROR_EXIT || r == AVERROR(EIO) ? 2 : r == AVERROR(ENOMEM) ? 3 : 1;
        vx_close(v);
        return NULL;
    }
    if (strstr(v->fc->iformat->name, "flv")) v->scale = 90;
    if (probe && avformat_find_stream_info(v->fc, NULL) < 0 && stopped(v)) {
        *error = 2;
        vx_close(v);
        return NULL;
    }
    *error = 0;
    return v;
}

void vx_close(VX *v) {
    if (!v) return;
    av_packet_free(&v->packet);
    avformat_close_input(&v->fc);
    if (v->io) av_freep(&v->io->buffer);
    avio_context_free(&v->io);
    free(v->dolby);
    free(v);
}

const char *vx_format(VX *v) { return v->fc->iformat->name; }
int64_t vx_duration(VX *v) { return v->fc->duration == AV_NOPTS_VALUE || v->fc->duration <= 0 ? VX_NONE : v->fc->duration; }

int vx_duration_sure(VX *v) {
    if (v->fc->duration_estimation_method == AVFMT_DURATION_FROM_BITRATE) return 0;
    if (strcmp(v->fc->iformat->name, "rm")) return 1;
    /* RMVB 的索引在末尾：没下完的只有刚才读过的那几条 */
    for (unsigned i = 0; i < v->fc->nb_streams; i++) {
        AVStream *st = v->fc->streams[i];
        int n = avformat_index_get_entries_count(st);
        const AVIndexEntry *e = n > 0 ? avformat_index_get_entry(st, n - 1) : NULL;
        if (e && av_rescale_q(e->timestamp, st->time_base, AV_TIME_BASE_Q) > v->fc->duration / 2) return 1;
    }
    return 0;
}

int vx_count(VX *v) { return (int)v->fc->nb_streams; }

static const char *tag(AVDictionary *d, const char *key) {
    AVDictionaryEntry *e = av_dict_get(d, key, NULL, 0);
    return e && e->value ? e->value : "";
}

static int64_t whole(VX *v, int64_t t) { return t == AV_NOPTS_VALUE ? VX_NONE : t * v->scale; }

/* 杜比视界的配置盒（dvcC），照 MP4 里的样子排好 */
static const uint8_t *dolby(VX *v, int i, const AVCodecParameters *p) {
    const AVPacketSideData *s = av_packet_side_data_get(p->coded_side_data, p->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (!s || s->size < sizeof(AVDOVIDecoderConfigurationRecord)) return NULL;
    if (!v->dolby && !(v->dolby = calloc(v->fc->nb_streams, sizeof *v->dolby))) return NULL;
    const AVDOVIDecoderConfigurationRecord *c = (const void *)s->data;
    uint8_t *b = v->dolby[i];
    b[0] = c->dv_version_major;
    b[1] = c->dv_version_minor;
    b[2] = c->dv_profile << 1 | c->dv_level >> 5;
    b[3] = (c->dv_level & 31) << 3 | (c->rpu_present_flag & 1) << 2 | (c->el_present_flag & 1) << 1 | (c->bl_present_flag & 1);
    b[4] = c->dv_bl_signal_compatibility_id << 4;
    return b;
}

void vx_stream(VX *v, int i, VXStream *o) {
    memset(o, 0, sizeof *o);
    if (i < 0 || i >= (int)v->fc->nb_streams) return;
    AVStream *st = v->fc->streams[i];
    const AVCodecParameters *p = st->codecpar;
    o->kind = p->codec_type == AVMEDIA_TYPE_VIDEO ? VX_VIDEO : p->codec_type == AVMEDIA_TYPE_AUDIO ? VX_AUDIO
            : p->codec_type == AVMEDIA_TYPE_SUBTITLE ? VX_TEXT : VX_OTHER;
    o->codec = avcodec_get_name(p->codec_id);
    o->id = v->fc->iformat->flags & AVFMT_SHOW_IDS ? st->id : -1;
    AVProgram *program = av_find_program_from_stream(v->fc, NULL, i);
    o->program = program ? program->id : -1;
    o->tb_num = st->time_base.num;
    o->tb_den = st->time_base.den * v->scale;
    o->start = whole(v, st->start_time);
    int entries = avformat_index_get_entries_count(st);
    const AVIndexEntry *last = entries > 0 ? avformat_index_get_entry(st, entries - 1) : NULL;
    o->indexed = last ? whole(v, last->timestamp) : VX_NONE;
    o->extra = p->extradata;
    o->extra_len = p->extradata_size;
    o->lang = tag(st->metadata, "language");
    o->title = tag(st->metadata, "title");
    o->is_default = !!(st->disposition & AV_DISPOSITION_DEFAULT);
    o->forced = !!(st->disposition & AV_DISPOSITION_FORCED);
    o->commentary = !!(st->disposition & AV_DISPOSITION_COMMENT);
    o->hearing = !!(st->disposition & AV_DISPOSITION_HEARING_IMPAIRED);
    o->still = !!(st->disposition & (AV_DISPOSITION_ATTACHED_PIC | AV_DISPOSITION_TIMED_THUMBNAILS));
    o->bitrate = p->bit_rate;

    if (o->kind == VX_VIDEO) {
        o->width = p->width;
        o->height = p->height;
        AVRational sar = av_guess_sample_aspect_ratio(v->fc, st, NULL), fps = av_guess_frame_rate(v->fc, st, NULL);
        o->sar_num = sar.num > 0 && sar.den > 0 ? sar.num : 1;
        o->sar_den = sar.num > 0 && sar.den > 0 ? sar.den : 1;
        if (fps.num > 0 && fps.den > 0) { o->fps_num = fps.num; o->fps_den = fps.den; }
        o->profile = p->profile;
        const AVPixFmtDescriptor *d = av_pix_fmt_desc_get(p->format);
        if (d) {
            o->depth = d->comp[0].depth;
            o->odd_chroma = d->nb_components >= 3 && (d->log2_chroma_w != 1 || d->log2_chroma_h != 1);
        }
        o->interlaced = p->field_order != AV_FIELD_UNKNOWN && p->field_order != AV_FIELD_PROGRESSIVE;
        o->primaries = p->color_primaries;
        o->transfer = p->color_trc;
        o->matrix = p->color_space;
        o->full_range = p->color_range == AVCOL_RANGE_JPEG;
        o->dolby = dolby(v, i, p);
        o->dolby_len = o->dolby ? 24 : 0;
    } else if (o->kind == VX_AUDIO) {
        o->rate = p->sample_rate;
        o->channels = p->ch_layout.nb_channels;
        o->bits = p->bits_per_raw_sample > 0 ? p->bits_per_raw_sample : p->bits_per_coded_sample;
        o->frame_samples = p->frame_size;
        o->block_align = p->block_align;
    }
}

void vx_select(VX *v, const int *streams, int n) {
    for (unsigned i = 0; i < v->fc->nb_streams; i++) {
        int want = 0;
        for (int j = 0; j < n; j++) want |= streams[j] == (int)i;
        v->fc->streams[i]->discard = want ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    }
}

int vx_read(VX *v, VXPacket *o) {
    AVPacket *p = v->packet;
    /* 坏的地方跳过去接着读；一直坏就当到头了 */
    for (int bad = 0; bad < 200;) {
        av_packet_unref(p);
        int r = av_read_frame(v->fc, p);
        if (stopped(v)) return -1;
        if (r < 0) {
            if (r == AVERROR_EOF) return 0;
            /* 真读不到字节的，上面 stopped 已经知道了；RM 碰到残缺的一块回的也是 EIO */
            if (r == AVERROR_EXIT || r == AVERROR(ENOMEM)) return -1;
            if (avio_feof(v->io)) return 0;
            bad++;
            continue;
        }
        if (p->size <= 0) { bad++; continue; }
        *o = (VXPacket){.stream = p->stream_index, .key = !!(p->flags & AV_PKT_FLAG_KEY), .pts = whole(v, p->pts), .dts = whole(v, p->dts),
                        .duration = p->duration * v->scale, .pos = p->pos, .data = p->data, .size = p->size, .raw = p};
        return 1;
    }
    return 0;
}

/* 上一次是取消了、读到头了：不清掉的话后面一个字节都读不到 */
static void refresh(VX *v) {
    av_packet_unref(v->packet);
    v->io->error = 0;
    v->io->eof_reached = 0;
}

int vx_seek_time(VX *v, int stream, int64_t t) {
    refresh(v);
    t /= v->scale;
    if (avformat_seek_file(v->fc, stream, INT64_MIN, t, t, 0) >= 0) return 0;
    if (stopped(v)) return -1;
    refresh(v);
    return av_seek_frame(v->fc, stream, t, AVSEEK_FLAG_BACKWARD) >= 0 ? 0 : -1;
}

/* FLV 没有同步字：从 pos 起找一个头尾对得上的标签（类型、流号是 0、末尾又写了一遍长度）。
 * 不找的话 FFmpeg 拿半截的字节当长度，一跳十几 MB */
static int64_t align(VX *v, int64_t pos) {
    for (int size = 256 << 10; size <= 4 << 20; size *= 16) {
        refresh(v);
        uint8_t *b = av_malloc(size);
        int n = b && avio_seek(v->io, pos, SEEK_SET) >= 0 ? avio_read(v->io, b, size) : 0;
        for (int i = 0; i + 15 <= n; i++) {
            if ((b[i] != 8 && b[i] != 9 && b[i] != 18) || b[i + 8] || b[i + 9] || b[i + 10]) continue;
            int len = b[i + 1] << 16 | b[i + 2] << 8 | b[i + 3], end = i + 11 + len;
            if (len > 0 && end + 4 <= n && AV_RB32(b + end) == (uint32_t)len + 11) { av_free(b); return pos + i; }
        }
        av_free(b);
        if (n < size) break;
    }
    return pos;
}

int vx_seek_byte(VX *v, int64_t pos) {
    if (v->scale > 1 && pos > 0) pos = align(v, pos);
    refresh(v);
    return av_seek_frame(v->fc, -1, pos, AVSEEK_FLAG_BYTE) >= 0 ? 0 : -1;
}

/* ---- 画面 ---- */

/* 画面这头的时间都是微秒 */
static const AVRational us = {1, 1000000};

struct VXVideo {
    AVCodecContext *cc;
    AVFrame *in, *out;
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    int depth;
    /* 出的画面多大：头一幅定下来，半路变了尺寸的缩放成一样大 */
    int width, height;
    /* 现在这张图是照什么画面搭的 */
    int in_width, in_height, in_format, in_range, in_space;
    int interlaced, flags;
    int ended;
};

VXVideo *vx_video_open(VX *v, int stream, int depth, int threads, int flags) {
    if (stream < 0 || stream >= (int)v->fc->nb_streams) return NULL;
    AVStream *st = v->fc->streams[stream];
    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    VXVideo *d = codec ? calloc(1, sizeof *d) : NULL;
    if (!d) return NULL;
    d->cc = avcodec_alloc_context3(codec);
    d->in = av_frame_alloc();
    d->out = av_frame_alloc();
    d->depth = depth;
    d->flags = flags;
    if (!d->cc || !d->in || !d->out || avcodec_parameters_to_context(d->cc, st->codecpar) < 0) goto fail;
    d->cc->pkt_timebase = us;
    d->cc->thread_count = threads > 0 ? threads : 1;
    d->cc->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
    if (flags & VX_HURRY) { d->cc->skip_loop_filter = AVDISCARD_NONREF; d->cc->flags2 |= AV_CODEC_FLAG2_FAST; }
    if (avcodec_open2(d->cc, codec, NULL) < 0) goto fail;
    return d;
fail:
    vx_video_close(d);
    return NULL;
}

void vx_video_close(VXVideo *d) {
    if (!d) return;
    avfilter_graph_free(&d->graph);
    av_frame_free(&d->in);
    av_frame_free(&d->out);
    avcodec_free_context(&d->cc);
    free(d);
}

int vx_video_send(VXVideo *d, const VXPacket *p, int passing) {
    AVPacket *raw = p ? p->raw : NULL;
    if (raw) { raw->pts = p->pts; raw->dts = p->dts; }
    d->cc->skip_frame = passing ? AVDISCARD_NONREF : AVDISCARD_DEFAULT;
    int r = avcodec_send_packet(d->cc, raw);
    if (r == AVERROR(EAGAIN)) return 1;
    /* 这一包坏了：跳过它，后面的照解 */
    return r == AVERROR(ENOMEM) ? -1 : 0;
}

/* 照这幅画面搭一张图：去隔行（遇到过隔行的才加）→ 尺寸、色彩范围 → NV12 / P010 */
static int build(VXVideo *d, const AVFrame *f) {
    avfilter_graph_free(&d->graph);
    d->graph = avfilter_graph_alloc();
    if (!d->graph) return -1;
    d->graph->nb_threads = 2;
    const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(f->format);
    if (!desc) return -1;
    if (!d->depth) d->depth = desc->comp[0].depth > 8 ? 10 : 8;
    if (!d->width) {
        d->width = (f->width + 1) & ~1;
        d->height = (f->height + 1) & ~1;
    }
    AVBufferSrcParameters *par = av_buffersrc_parameters_alloc();
    d->source = avfilter_graph_alloc_filter(d->graph, avfilter_get_by_name("buffer"), "in");
    if (!par || !d->source) { av_free(par); return -1; }
    par->format = f->format;
    par->width = f->width;
    par->height = f->height;
    par->time_base = us;
    par->sample_aspect_ratio = f->sample_aspect_ratio;
    par->color_space = f->colorspace;
    par->color_range = f->color_range;
    int r = av_buffersrc_parameters_set(d->source, par);
    av_free(par);
    if (r < 0 || avfilter_init_str(d->source, NULL) < 0) return -1;

    char chain[256], weave[64] = "";
    if (d->interlaced) snprintf(weave, sizeof weave, "bwdif=mode=%s:deint=interlaced,", d->flags & VX_FIELDS ? "send_field" : "send_frame");
    snprintf(chain, sizeof chain, "%sscale=w=%d:h=%d:out_range=tv:flags=bicubic,format=%s,buffersink@out",
             weave, d->width, d->height, d->depth > 8 ? "p010le" : "nv12");
    AVFilterInOut *in = NULL, *out = NULL;
    r = avfilter_graph_parse2(d->graph, chain, &in, &out);
    if (r >= 0 && in && !in->next && !out) r = avfilter_link(d->source, 0, in->filter_ctx, in->pad_idx);
    else r = -1;
    avfilter_inout_free(&in);
    avfilter_inout_free(&out);
    if (r < 0 || avfilter_graph_config(d->graph, NULL) < 0) return -1;
    d->sink = avfilter_graph_get_filter(d->graph, "buffersink@out");
    d->in_width = f->width;
    d->in_height = f->height;
    d->in_format = f->format;
    d->in_range = f->color_range;
    d->in_space = f->colorspace;
    return d->sink ? 0 : -1;
}

static int fits(const VXVideo *d, const AVFrame *f) {
    return d->graph && d->in_width == f->width && d->in_height == f->height && d->in_format == f->format
        && d->in_range == f->color_range && d->in_space == f->colorspace;
}

int vx_video_receive(VXVideo *d, VXPicture *o) {
    int bad = 0;
    av_frame_unref(d->out);
    for (;;) {
        if (d->graph) {
            int r = av_buffersink_get_frame(d->sink, d->out);
            if (r >= 0) {
                AVFrame *f = d->out;
                *o = (VXPicture){.pts = f->pts == AV_NOPTS_VALUE ? VX_NONE : av_rescale_q(f->pts, av_buffersink_get_time_base(d->sink), us),
                                 .width = f->width, .height = f->height, .depth = d->depth, .y = f->data[0], .uv = f->data[1],
                                 .y_stride = f->linesize[0], .uv_stride = f->linesize[1],
                                 .sar_num = f->sample_aspect_ratio.num > 0 ? f->sample_aspect_ratio.num : 1,
                                 .sar_den = f->sample_aspect_ratio.num > 0 && f->sample_aspect_ratio.den > 0 ? f->sample_aspect_ratio.den : 1,
                                 .primaries = f->color_primaries, .transfer = f->color_trc, .matrix = f->colorspace, .delay = d->cc->has_b_frames};
                return 1;
            }
            if (d->ended || r != AVERROR(EAGAIN)) return -1;
        }
        int r = avcodec_receive_frame(d->cc, d->in);
        if (r == AVERROR(EAGAIN)) return 0;
        /* 这一幅坏了：跳过它，后面的照解 */
        if (r < 0 && r != AVERROR_EOF && r != AVERROR(ENOMEM) && bad++ < 64) continue;
        if (r < 0) {
            /* 解码器出完了：图里还压着的（去隔行要看后一幅）也都要出来 */
            if (r != AVERROR_EOF || d->ended || !d->graph) return -1;
            d->ended = 1;
            if (av_buffersrc_add_frame(d->source, NULL) < 0) return -1;
            continue;
        }
        AVFrame *f = d->in;
        f->pts = f->best_effort_timestamp;
        if (f->width < 2 || f->height < 2) { av_frame_unref(f); continue; }
        if (f->flags & AV_FRAME_FLAG_INTERLACED && !d->interlaced) {
            d->interlaced = 1;
            avfilter_graph_free(&d->graph);
        }
        if (!fits(d, f) && build(d, f) < 0) { av_frame_unref(f); return -1; }
        if (av_buffersrc_add_frame(d->source, f) < 0) { av_frame_unref(f); return -1; }
    }
}

void vx_video_flush(VXVideo *d) {
    avcodec_flush_buffers(d->cc);
    avfilter_graph_free(&d->graph);
    av_frame_unref(d->in);
    av_frame_unref(d->out);
    d->ended = 0;
}

/* ---- 声音 ---- */

struct VXAudio {
    AVCodecContext *cc;
    AVFrame *frame;
    float *pcm;
    int room, samples, channels, rate;
};

VXAudio *vx_audio_open(VX *v, int stream) {
    if (stream < 0 || stream >= (int)v->fc->nb_streams) return NULL;
    AVStream *st = v->fc->streams[stream];
    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    VXAudio *d = codec ? calloc(1, sizeof *d) : NULL;
    if (!d) return NULL;
    d->cc = avcodec_alloc_context3(codec);
    d->frame = av_frame_alloc();
    if (!d->cc || !d->frame || avcodec_parameters_to_context(d->cc, st->codecpar) < 0) goto fail;
    d->cc->pkt_timebase = st->time_base;
    d->cc->thread_count = 1;
    if (avcodec_open2(d->cc, codec, NULL) < 0) goto fail;
    return d;
fail:
    vx_audio_close(d);
    return NULL;
}

void vx_audio_close(VXAudio *d) {
    if (!d) return;
    av_frame_free(&d->frame);
    avcodec_free_context(&d->cc);
    free(d->pcm);
    free(d);
}

void vx_audio_flush(VXAudio *d) { avcodec_flush_buffers(d->cc); }

static float sample(const uint8_t *b, enum AVSampleFormat f, int i) {
    switch (f) {
    case AV_SAMPLE_FMT_U8: return (b[i] - 128) / 128.0f;
    case AV_SAMPLE_FMT_S16: return ((const int16_t *)b)[i] / 32768.0f;
    case AV_SAMPLE_FMT_S32: return ((const int32_t *)b)[i] / 2147483648.0f;
    case AV_SAMPLE_FMT_FLT: return ((const float *)b)[i];
    case AV_SAMPLE_FMT_DBL: return (float)((const double *)b)[i];
    case AV_SAMPLE_FMT_S64: return (float)(((const int64_t *)b)[i] / 9223372036854775808.0);
    default: return 0;
    }
}

/* 解出来的一帧接在后面，摆成交错的 float */
static int append(VXAudio *d, const AVFrame *f) {
    int channels = f->ch_layout.nb_channels, n = f->nb_samples;
    if (channels < 1 || channels > 32 || n < 1) return 0;
    /* 半路换了声道数、采样率：前面攒的不要了 */
    if (d->samples && (channels != d->channels || f->sample_rate != d->rate)) d->samples = 0;
    d->channels = channels;
    d->rate = f->sample_rate;
    int need = (d->samples + n) * channels;
    if (need > 48000 * 32 * 8) return 0;
    if (need > d->room) {
        float *p = realloc(d->pcm, need * 2 * sizeof *p);
        if (!p) return -1;
        d->pcm = p;
        d->room = need * 2;
    }
    enum AVSampleFormat packed = av_get_packed_sample_fmt(f->format);
    int planar = av_sample_fmt_is_planar(f->format);
    float *to = d->pcm + d->samples * channels;
    for (int c = 0; c < channels; c++) {
        const uint8_t *from = planar ? f->extended_data[c] : f->extended_data[0];
        for (int i = 0; i < n; i++) to[i * channels + c] = sample(from, packed, planar ? i : i * channels + c);
    }
    d->samples += n;
    return 0;
}

int vx_audio_decode(VXAudio *d, const VXPacket *p, const float **pcm, int *channels, int *rate) {
    d->samples = 0;
    int r = avcodec_send_packet(d->cc, p ? p->raw : NULL);
    if (r < 0 && r != AVERROR(EAGAIN)) return r == AVERROR(ENOMEM) ? -1 : 0;
    while (avcodec_receive_frame(d->cc, d->frame) >= 0) {
        if (append(d, d->frame) < 0) return -1;
        av_frame_unref(d->frame);
    }
    *pcm = d->pcm;
    *channels = d->channels;
    *rate = d->rate;
    return d->samples;
}

/* ---- 图形字幕 ---- */

struct VXCaption {
    AVCodecContext *cc;
    AVPacket *pkt;
    AVSubtitle sub;
    int have;
    /* 每张图画好的灰度 */
    uint8_t **gray;
    int count;
};

VXCaption *vx_caption_open(const char *codec, const uint8_t *extra, int extra_len) {
    quiet();
    const AVCodecDescriptor *desc = avcodec_descriptor_get_by_name(codec);
    if (!desc || desc->type != AVMEDIA_TYPE_SUBTITLE || !(desc->props & AV_CODEC_PROP_BITMAP_SUB)) return NULL;
    const AVCodec *dec = avcodec_find_decoder(desc->id);
    VXCaption *c = dec ? calloc(1, sizeof *c) : NULL;
    if (!c) return NULL;
    c->cc = avcodec_alloc_context3(dec);
    c->pkt = av_packet_alloc();
    if (!c->cc || !c->pkt) goto fail;
    c->cc->pkt_timebase = (AVRational){1, 1000};
    if (extra_len > 0 && extra_len < 1 << 20) {
        c->cc->extradata = av_mallocz(extra_len + AV_INPUT_BUFFER_PADDING_SIZE);
        if (!c->cc->extradata) goto fail;
        memcpy(c->cc->extradata, extra, extra_len);
        c->cc->extradata_size = extra_len;
    }
    if (avcodec_open2(c->cc, dec, NULL) < 0) goto fail;
    return c;
fail:
    vx_caption_close(c);
    return NULL;
}

static void wipe(VXCaption *c) {
    for (int i = 0; i < c->count; i++) av_free(c->gray[i]);
    av_freep(&c->gray);
    c->count = 0;
    if (c->have) avsubtitle_free(&c->sub);
    c->have = 0;
}

void vx_caption_close(VXCaption *c) {
    if (!c) return;
    wipe(c);
    av_packet_free(&c->pkt);
    avcodec_free_context(&c->cc);
    free(c);
}

void vx_caption_flush(VXCaption *c) {
    wipe(c);
    avcodec_flush_buffers(c->cc);
}

/* 亮的地方画黑、透明的和黑的（描边、阴影）画白：字的边干净，描边并进底色里 */
static uint8_t *ink(const AVSubtitleRect *r) {
    if (r->w <= 0 || r->h <= 0 || r->w > 8192 || r->h > 8192 || !r->data[0] || !r->data[1]) return NULL;
    uint8_t *to = av_malloc((size_t)r->w * r->h), tone[256];
    if (!to) return NULL;
    const uint32_t *colours = (const uint32_t *)r->data[1];
    for (int i = 0; i < 256; i++) {
        uint32_t v = i < r->nb_colors ? colours[i] : 0;
        int a = v >> 24, y = ((v >> 16 & 255) * 77 + (v >> 8 & 255) * 150 + (v & 255) * 29) >> 8;
        tone[i] = 255 - y * a / 255;
    }
    for (int i = 0; i < r->h; i++) {
        const uint8_t *from = r->data[0] + (ptrdiff_t)i * r->linesize[0];
        for (int j = 0; j < r->w; j++) to[(size_t)i * r->w + j] = tone[from[j]];
    }
    return to;
}

int vx_caption_decode(VXCaption *c, const uint8_t *data, int size, int *from, int *until) {
    wipe(c);
    if (size <= 0 || size > 16 << 20 || av_new_packet(c->pkt, size) < 0) return -1;
    memcpy(c->pkt->data, data, size);
    int got = 0, r = avcodec_decode_subtitle2(c->cc, &c->sub, &got, c->pkt);
    av_packet_unref(c->pkt);
    if (got) c->have = 1;
    if (r < 0 || !got) { wipe(c); return -1; }
    *from = (int)FFMIN(c->sub.start_display_time, INT32_MAX);
    *until = c->sub.end_display_time == 0 || c->sub.end_display_time > INT32_MAX ? -1 : (int)c->sub.end_display_time;
    if (!c->sub.num_rects) return 0;
    c->gray = av_calloc(c->sub.num_rects, sizeof *c->gray);
    if (!c->gray) return -1;
    c->count = (int)c->sub.num_rects;
    int n = 0;
    for (int i = 0; i < c->count; i++) if (c->sub.rects[i]->type == SUBTITLE_BITMAP && (c->gray[i] = ink(c->sub.rects[i]))) n++;
    return n ? c->count : 0;
}

void vx_caption_image(VXCaption *c, int i, VXCaptionImage *o) {
    memset(o, 0, sizeof *o);
    if (i < 0 || i >= c->count || !c->gray[i]) return;
    const AVSubtitleRect *r = c->sub.rects[i];
    *o = (VXCaptionImage){.x = r->x, .y = r->y, .width = r->w, .height = r->h, .canvas_width = c->cc->width, .canvas_height = c->cc->height,
                          .forced = (r->flags & AV_SUBTITLE_FLAG_FORCED) != 0, .gray = c->gray[i]};
}
