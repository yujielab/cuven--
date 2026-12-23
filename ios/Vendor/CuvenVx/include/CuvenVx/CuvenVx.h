/*
 * 苹果的播放器打不开的片子（TS、AVI、WMV、RMVB、FLV、VOB…）在手机上怎么拆、怎么解：FFmpeg 外面的一层薄壳（vx.c）。
 * 只管四件事：拆容器、解画面（隔行的顺手去掉，统一成 NV12 / P010）、把少见的声音解成 PCM、把图形字幕画成白底黑字的小图。
 * 分段、时间轴、重新编码、装 fMP4 都在 Swift 那边（ios/Cuven/External/Engine）。
 *
 * 一个 VX（连同从它开出来的 VXVideo、VXAudio）只能在一个线程上用；几个 VX 同时各干各的没问题。
 * 露在外面的函数按这里的名单来（build.sh）：加了新的要写在这里。
 */
#ifndef CUVENVX_H
#define CUVENVX_H

#include <stdint.h>

typedef struct VX VX;
typedef struct VXVideo VXVideo;
typedef struct VXAudio VXAudio;
typedef struct VXCaption VXCaption;

/* 时间没写 */
#define VX_NONE INT64_MIN

typedef struct {
  /* 从 pos 起读最多 len 个字节，回读到几个；0 = 到头了；负的 = 不读了（取消、断了） */
  int (*read)(void *opaque, int64_t pos, uint8_t *to, int len);
  /* 不是 0 = 别干了，尽快回来 */
  int (*stop)(void *opaque);
  void *opaque;
  int64_t size;
} VXSource;

/* VX_TEXT：字幕，文字的、图形的都是 */
enum { VX_OTHER = 0, VX_VIDEO = 1, VX_AUDIO = 2, VX_TEXT = 3 };

/* 指针在 vx_close 之前都有效 */
typedef struct {
  int kind;
  /* FFmpeg 的名字：h264、mpeg2video、vc1、wmav2… */
  const char *codec;
  /* TS 的 PID、PS 的流编号；没有是 -1 */
  int id;
  /* 在第几套节目里（TS），没有是 -1 */
  int program;
  int tb_num, tb_den;
  /* 开始的时刻（tb 为单位），不知道是 VX_NONE */
  int64_t start;
  /* 文件里的索引记到什么时候（tb 为单位），没有是 VX_NONE */
  int64_t indexed;
  const uint8_t *extra;
  int extra_len;
  const char *lang, *title;
  int is_default, forced, commentary, hearing;
  /* 封面图，不是片子 */
  int still;
  int64_t bitrate;

  int width, height, sar_num, sar_den;
  /* 平均帧率；0 = 不知道 */
  int fps_num, fps_den;
  int profile, depth;
  /* 4:2:0 以外的（4:2:2、4:4:4、RGB） */
  int odd_chroma;
  int interlaced;
  int primaries, transfer, matrix, full_range;
  /* 杜比视界的配置（dvcC 的内容），没有是 NULL */
  const uint8_t *dolby;
  int dolby_len;

  int rate, channels, bits, frame_samples, block_align;
} VXStream;

typedef struct {
  int stream;
  int key;
  /* 时间单位是那条流的 tb */
  int64_t pts, dts, duration;
  /* 在文件的哪儿，不知道是 -1 */
  int64_t pos;
  const uint8_t *data;
  int size;
  void *raw;
} VXPacket;

/* error：1 认不出是什么、2 读不到或者取消了、3 别的。probe：把头上几秒读一遍，认清每条流的参数 */
VX *vx_open(const VXSource *source, const char *name, int probe, int *error);
void vx_close(VX *v);

/* FFmpeg 的格式名：mpegts、avi、asf… */
const char *vx_format(VX *v);
/* 片长（微秒），不知道是 VX_NONE。sure 是 0 的靠不住：没下完的 RMVB 写的是整部的，没下完的 WMV 只能照码率估 */
int64_t vx_duration(VX *v);
int vx_duration_sure(VX *v);
int vx_count(VX *v);
void vx_stream(VX *v, int i, VXStream *out);

/* 只要这几条流的，别的读到就丢 */
void vx_select(VX *v, const int *streams, int n);
/* 下一包：1 有、0 到头、-1 读不了。内容到下一次 vx_read、vx_seek_* 为止有效 */
int vx_read(VX *v, VXPacket *out);
/* 跳到 t（那条流的 tb）之前最近的关键帧；0 = 成了 */
int vx_seek_time(VX *v, int stream, int64_t t);
int vx_seek_byte(VX *v, int64_t pos);

/* 一幅画面：NV12（depth 8）或者 P010（depth 10），指针到下一次 receive / flush 为止有效 */
typedef struct {
  int64_t pts;
  int width, height, depth;
  const uint8_t *y, *uv;
  int y_stride, uv_stride;
  int sar_num, sar_den;
  int primaries, transfer, matrix;
  /* 解码器攒着几幅来重排。送进去的包没写 pts 时，出来的 pts 是「送到哪一包它才出来」，就晚这么多幅 */
  int delay;
} VXPicture;

/* VX_FIELDS：隔行的一场出一幅（50i → 50 帧），动起来和电视上一样顺；不给就两场并一幅。
 * VX_HURRY：解不动时省着点：没人参考的帧不做去块滤波 */
enum { VX_FIELDS = 1, VX_HURRY = 2 };

/* depth：8 或 10，0 = 照源的来。解不了是 NULL */
VXVideo *vx_video_open(VX *v, int stream, int depth, int threads, int flags);
void vx_video_close(VXVideo *d);
/* p 是刚 vx_read 出来的那一包，送之前把 pts、dts 换成微秒（出来的画面也是微秒）；NULL = 后面没有了。
 * passing：只是路过（从关键帧解到要的地方），别的帧不参考它的就不解了。0 收下了、1 满了（先 receive）、-1 不行 */
int vx_video_send(VXVideo *d, const VXPacket *p, int passing);
/* 1 有一幅、0 要再喂、-1 全出完了 */
int vx_video_receive(VXVideo *d, VXPicture *out);
void vx_video_flush(VXVideo *d);

VXAudio *vx_audio_open(VX *v, int stream);
void vx_audio_close(VXAudio *d);
/* 解一包，回每个声道多少个采样；数据是交错的 float，到下一次为止有效。坏的回 0 */
int vx_audio_decode(VXAudio *d, const VXPacket *p, const float **pcm, int *channels, int *rate);
void vx_audio_flush(VXAudio *d);

/* 图形字幕（蓝光的 PGS、DVD 的 VobSub、电视的 DVB、DivX 的 XSUB）：画成白底黑字，给认字的用 */
typedef struct {
  /* 在整个画面（canvas）里的哪儿 */
  int x, y, width, height;
  int canvas_width, canvas_height;
  int forced;
  /* 一行挨一行，一个点一个字节；到下一次 decode、close 为止有效 */
  const uint8_t *gray;
} VXCaptionImage;

/* codec：FFmpeg 的名字；extra：VobSub 的 .idx 头、DVB 的页号。不用先开一个 VX：MKV 里的也能解。不认得是 NULL */
VXCaption *vx_caption_open(const char *codec, const uint8_t *extra, int extra_len);
void vx_caption_close(VXCaption *c);
/* 解一包：-1 = 还没凑齐一屏；0 = 从这时起屏幕上没有字；n = 有 n 张图。
 * from、until：从这一包的时刻起多久出现、多久消失（毫秒），until 没写（等下一屏来换）是 -1 */
int vx_caption_decode(VXCaption *c, const uint8_t *data, int size, int *from, int *until);
void vx_caption_image(VXCaption *c, int i, VXCaptionImage *out);
void vx_caption_flush(VXCaption *c);

#endif
