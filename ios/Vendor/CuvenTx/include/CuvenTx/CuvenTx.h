/*
 * audio-tx/tx.c 的接口：tx.c 自己没有头文件（云端是按导出名直接调 WASM 的），Swift 要靠这一份才认得。
 * build.sh 编 tx.c 时会把它一起带上：两边的参数对不上就编不过。
 * 露在外面的函数也按这里的名单来：tx.c 加了新的，要在这里补一行。
 *
 * 一个 TX 只能在一个线程上用；几个 TX 同时各干各的没问题。
 */
#ifndef CUVENTX_H
#define CUVENTX_H

#include <stdint.h>

typedef struct TX TX;

/* 只有 WASM 那边要（往它的内存里放数据），本机直接传指针 */
void *tx_alloc(int n);
void tx_dealloc(void *p);

/* 编码器或解码器起不来是 NULL。kind 见 tx.c 的 pick_decoder */
TX *tx_open(int kind, int rate, int ch, int bits, const uint8_t *extra, int extralen, int out_ch, int bitrate);
void tx_close(TX *t);

int tx_out_rate(TX *t);
int tx_frame_size(TX *t);
int tx_errors(TX *t);

/* 送一个压缩帧，回解出了多少个采样；坏数据回 0，内存不够回 -1。数据会拷一份再解，不用在后面留空 */
int tx_decode(TX *t, const uint8_t *data, int len);

/* 队列（解出来、还没编的采样）：丢头、头上补静音、尾上补静音、有多少 */
int tx_skip(TX *t, int n);
int tx_pad(TX *t, int n);
int tx_tail(TX *t, int n);
int tx_pcm_len(TX *t);

/* 编队列里完整的帧，最多 max 帧，回编了几帧 */
int tx_encode(TX *t, int max);

/* 编好的：首尾相接的数据、每帧多长、一共几帧。指针到下一次 tx_encode 为止有效 */
uint8_t *tx_out(TX *t);
int tx_out_len(TX *t);
int *tx_sizes(TX *t);
int tx_nframes(TX *t);
void tx_out_reset(TX *t);

#endif
