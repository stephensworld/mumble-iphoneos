/* Copyright (C) 2026 Stephan Eichmeier, DL4STE
 * SPDX-License-Identifier: BSD-3-Clause
 *
 * Nicht-variadische Hüllen für opus_encoder_ctl/opus_decoder_ctl, die Swift
 * nicht direkt aufrufen kann. Rückgabe: OPUS_OK oder Opus-Fehlercode.
 */
#ifndef COPUS_SHIM_H
#define COPUS_SHIM_H

#include "opus.h"

int copus_encoder_set_bitrate(OpusEncoder *st, opus_int32 bitrate);
int copus_encoder_set_vbr(OpusEncoder *st, opus_int32 enabled);
int copus_encoder_set_complexity(OpusEncoder *st, opus_int32 complexity);
int copus_encoder_set_signal(OpusEncoder *st, opus_int32 signal);
int copus_encoder_set_inband_fec(OpusEncoder *st, opus_int32 enabled);
int copus_encoder_set_packet_loss_perc(OpusEncoder *st, opus_int32 percent);
int copus_encoder_set_dtx(OpusEncoder *st, opus_int32 enabled);
int copus_encoder_get_bitrate(OpusEncoder *st, opus_int32 *bitrate);
int copus_encoder_reset_state(OpusEncoder *st);
int copus_decoder_reset_state(OpusDecoder *st);

#endif
