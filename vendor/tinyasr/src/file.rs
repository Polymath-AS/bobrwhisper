//! A finished recording: only the full-context pass, piece by piece, fed in chunks.
//!
//! Audio is fed via [`Transcription::push`] in arbitrary chunks (and ended with [`Transcription::finish`]). Silero VAD
//! runs incrementally as audio arrives, and already-decoded audio is drained behind a sliding window so long
//! recordings (tens of minutes or hours) use constant RAM (~2–3 MiB). Each piece runs from the end of the last one to
//! the end of the sentence: a pause where the end-of-turn head says the speaker has finished (asked at 0.24 s into
//! each pause, as live), or 3 s of silence; at most 20 s. It is decoded with the live session's pause compression and
//! left context (a piece the head ended: from the encoder output the head read, `next_here`); a piece cut at 20 s
//! keeps its words up to the last . ? ! (else up to its longest pause) and the rest is decoded again with the next
//! piece, as the live session does.

use alloc::string::String;
use alloc::vec::Vec;

#[cfg(not(feature = "std"))]
use crate::compat::F32Ext;
use crate::model::Token;

use crate::session::{CAP, FR, PAD, SR, TAIL, close, compress, longest_pause, open_end};
use crate::text::{W, balance_quotes, cap, end_mark, heard_until, is_end, show_quotes, spans, trim_trail, units, words};
use crate::vad::{CHUNK, PRE_PAD_SAMPLES, VadState};
use crate::{Models, Word};

/// Frames of silence that end a sentence.
const LONG: usize = 75;
/// Maximum left context frames a subsequent piece may request (4 s).
const MAX_CTX: usize = (4 * SR / FR) as usize;
/// Minimum chunk length (3 s = 75 frames) below which an empty decode is no longer subdivided.
const MIN_SUBDIV_FRAMES: usize = 75;
/// Speech onset pre-pad in 40 ms frames (~320 ms = 10 x 32 ms VAD chunks = 8 x 40 ms frames).
const VAD_PRE_PAD_FRAMES: usize = PRE_PAD_SAMPLES / FR as usize;

/// Recognition of a recording fed in chunks; pull decoded pieces with [`Self::next`] (or `Iterator`).
pub struct Transcription<'m> {
    m: &'m Models,
    audio: Vec<f32>, // sliding window from `base_frame * FR` onward (may end with a partial frame before `finish`)
    vf: Vec<bool>,   // speech flags per frame from `base_frame` onward (as far as needed; see `heard_to`)
    base_frame: usize,
    total_samples: usize, // total samples pushed so far (excluding final zero-padding)
    audio_eof: bool,      // true after `finish()`
    vad: VadState,        // where the VAD is: its state, whether it's in speech, the global samples it has heard
    vad_on: f32,
    vad_off: f32,
    vad_in: bool,
    vad_done: usize,
    lang: usize, // its place among the model's languages
    beam: usize,
    open0: usize,        // global frame where the next piece starts
    ctx: usize,          // frames of left context for it
    eou_tried_to: usize, // global frame up to which EOU was already checked for the current `open0`
    ended: bool,
    last_end: f64, // end of the last word given out (s)
    para: crate::tinypar::ParaState,
    pending: alloc::collections::VecDeque<Vec<Word>>, // multi-piece lookahead (~4 pieces) when tinypar is bound
    ctx_graph: Option<crate::context::ContextGraph>, // context biasing
    emitted_any: bool,        // true once at least one non-empty piece has been emitted
    eof_fallback_tried: bool, // ensures EOF VAD-bypass fallback runs at most once
    eof: bool,
}

impl<'m> Transcription<'m> {
    /// Start a chunked full-context transcription. Feed 16 kHz mono audio with [`Self::push`], call [`Self::finish`]
    /// at end-of-audio, and pull decoded pieces via [`Iterator::next`].
    /// `lang`: the one language to recognize in, as for [`crate::Session::new`] (a list is an error: choose with
    /// [`crate::lid::Model::detect`] first).
    /// `beam`: beam width of the decoding ([`crate::DEFAULT_BEAM`]; 1: greedy, fastest).
    pub fn new(m: &'m Models, lang: &str, beam: usize) -> Result<Transcription<'m>, String> {
        let lang = m.one_lang(lang)?;
        Ok(Transcription {
            m, audio: Vec::new(), vf: Vec::new(), base_frame: 0, total_samples: 0, audio_eof: false,
            vad: VadState::new(), vad_on: m.asr.vad_on, vad_off: m.asr.vad_off, vad_in: false, vad_done: 0,
            lang, beam: beam.max(1), open0: 0, ctx: 0, eou_tried_to: 0, ended: true, last_end: 0.0,
            para: crate::tinypar::ParaState::new(), pending: alloc::collections::VecDeque::new(),
            ctx_graph: None, emitted_any: false, eof_fallback_tried: false, eof: false,
        })
    }

    /// Bias beam search toward rare / OOV words automatically extracted from prioritized raw text sources
    /// `(text, weight)` (e.g. chat title = 2.0, video caption = 1.3, chat description/bio = 1.0).
    /// Common words that the model already knows as a single BPE token are filtered out automatically.
    /// Pass `score <= 0.0` for [`crate::DEFAULT_CONTEXT_SCORE`], or empty `sources` to clear biasing.
    pub fn set_context(&mut self, sources: &[(&str, f32)], score: f32) {
        if sources.is_empty() || sources.iter().all(|(s, w)| s.trim().is_empty() || *w <= 0.0) {
            self.ctx_graph = None;
            return;
        }
        self.ctx_graph = self.m.asr.build_context(self.lang, sources, score);
    }

    /// Bias beam search toward explicit hotword phrases. Pass empty `phrases` to clear biasing.
    pub fn set_context_phrases(&mut self, phrases: &[&str], score: f32) {
        if phrases.is_empty() {
            self.ctx_graph = None;
            return;
        }
        self.ctx_graph = self.m.asr.build_context_phrases(self.lang, phrases, score);
    }

    /// Override Silero VAD hysteresis thresholds for this transcription.
    /// Non-finite or `<= 0.0` `vad_on` restores the model's built-in thresholds.
    pub fn set_vad(&mut self, vad_on: f32, vad_off: f32) {
        let (on, off) = crate::clamp_vad_thresholds(self.m.asr.vad_on, self.m.asr.vad_off, vad_on, vad_off);
        self.vad_on = on;
        self.vad_off = off;
    }

    /// Append a chunk of 16 kHz mono f32 samples. Ignored after [`Self::finish`].
    pub fn push(&mut self, pcm: &[f32]) {
        if self.audio_eof || pcm.is_empty() {
            return;
        }
        self.audio.extend_from_slice(pcm);
        self.total_samples += pcm.len();
    }

    /// Mark end-of-audio: pads any trailing partial 40 ms frame with zeros and allows remaining pieces to flush.
    pub fn finish(&mut self) {
        if self.audio_eof {
            return;
        }
        self.audio_eof = true;
        let rem = self.audio.len() % FR as usize;
        if rem != 0 {
            self.audio.resize(self.audio.len() + (FR as usize - rem), 0.0);
        }
    }

    /// Global count of complete 40 ms frames available so far.
    #[inline]
    fn total_frames(&self) -> usize {
        self.base_frame + self.audio.len() / FR as usize
    }

    #[inline]
    fn audio_slice(&self, f0: usize, f1: usize) -> &[f32] {
        let s = f0.saturating_sub(self.base_frame) * FR as usize;
        let e = (f1.saturating_sub(self.base_frame) * FR as usize).min(self.audio.len());
        &self.audio[s.min(e)..e]
    }

    #[inline]
    fn vf_slice(&self, f0: usize, f1: usize) -> &[bool] {
        let s = f0.saturating_sub(self.base_frame);
        let e = f1.saturating_sub(self.base_frame).min(self.vf.len());
        &self.vf[s.min(e)..e]
    }

    #[inline]
    fn vf_at(&self, f: usize) -> bool {
        f.checked_sub(self.base_frame).and_then(|i| self.vf.get(i).copied()).unwrap_or(false)
    }

    /// Drop audio and VAD flags behind the active sliding window, always keeping at least
    /// `MAX_CTX` (4 s) before `open0` so a subsequent cut requesting 4 s of left context never underflows.
    fn drain_old(&mut self) {
        let keep = self.open0.saturating_sub(self.ctx.max(MAX_CTX)).min(self.vad_done / FR as usize);
        if keep > self.base_frame {
            let drop_f = (keep - self.base_frame).min(self.vf.len()).min(self.audio.len() / FR as usize);
            if drop_f > 0 {
                self.audio.drain(..drop_f * FR as usize);
                self.vf.drain(..drop_f);
                self.base_frame += drop_f;
            }
        }
    }

    /// The speech flags (per 40 ms frame, from p > vad_on until p <= vad_off, as live) up to global frame `to`:
    /// the VAD goes on from where it stopped, so they are the same as heard all at once, and a long recording's first
    /// piece doesn't wait for all of it to be heard.
    fn heard_to(&mut self, to: usize) {
        let to = to.min(self.total_frames());
        let (vad_on, vad_off) = (self.vad_on, self.vad_off);
        let base_samp = self.base_frame * FR as usize;
        for f in self.base_frame + self.vf.len()..to {
            let end = (f + 1) * FR as usize;
            while self.vad_done + CHUNK <= end {
                let off = self.vad_done.saturating_sub(base_samp);
                let Some(chunk) = self.audio.get(off..off + CHUNK) else {
                    break;
                };
                let p = self.m.vad.chunk(&mut self.vad, chunk);
                self.vad_in = p > vad_on || (self.vad_in && p > vad_off);
                self.vad_done += CHUNK;
            }
            self.vf.push(self.vad_in);
        }
    }

    /// Walk back up to `VAD_PRE_PAD_FRAMES` (~320 ms) before `first` through unvoiced lead-in
    /// frames before `open0`, stopping clear of any earlier voiced tail so soft initial words get
    /// 320 ms of acoustic pre-pad without bleeding words from the preceding sentence.
    fn onset_pre_pad(&self, open0: usize, first: usize) -> usize {
        let target = first.saturating_sub(VAD_PRE_PAD_FRAMES).max(self.base_frame);
        if target >= open0 {
            return open0;
        }
        let mut a = open0;
        while a > target && !self.vf_at(a - 1) {
            if a >= self.base_frame + 5 && (a - 5..a - 1).any(|f| self.vf_at(f)) {
                break;
            }
            a -= 1;
        }
        a
    }

    /// The first global frame of speech from `from` on, if any (heard as far as available).
    fn speech_from(&mut self, from: usize) -> Option<usize> {
        const STEP: usize = 250; // 10 s heard at a time
        let n = self.total_frames();
        let mut i = from;
        while i < n {
            self.heard_to(i + STEP);
            let end = self.base_frame + self.vf.len();
            if let Some(f) = (i..end).find(|&f| self.vf_at(f)) {
                return Some(f);
            }
            i = end;
        }
        None
    }

    /// The transcription's language: the model's own code for the one given.
    pub fn lang(&self) -> &str {
        self.m.code(self.lang)
    }

    /// Audio length fed so far (s).
    pub fn duration(&self) -> f32 {
        let padded = self.total_samples.div_ceil(FR as usize) * FR as usize;
        padded as f32 / SR as f32
    }

    /// Where the next piece starts (s): progress.
    pub fn position(&self) -> f32 {
        (self.open0 as i64 * FR) as f32 / SR as f32
    }

    /// The words out, timed by [`spans`] from the last word given out.
    fn out(&mut self, ws: &[W]) -> Vec<Word> {
        let vf = &self.vf;
        let base = self.base_frame;
        let ws = units(ws.to_vec(), self.m.asr.langs[self.lang].units); // Khmer syllables, Chinese characters
        let sp = spans(&ws, self.last_end, |f| usize::try_from(f).ok().and_then(|i| i.checked_sub(base)).and_then(|i| vf.get(i).copied()));
        if let Some(&(_, e)) = sp.last() {
            self.last_end = e as f64;
        }
        ws.into_iter().zip(sp).map(|(w, (start, end))| Word { text: show_quotes(w.w, &self.m.asr.langs[self.lang]), start, end, join: w.join }).collect()
    }
}

impl Iterator for Transcription<'_> {
    type Item = Vec<Word>;

    fn next(&mut self) -> Option<Vec<Word>> {
        let m = self.m;
        if let Some(ref para) = m.para {
            if self.pending.is_empty() && !self.eof {
                match m.with_threads(|| self.next_here()) {
                    Some(w) => self.pending.push_back(w),
                    None => {
                        if self.audio_eof {
                            self.eof = true;
                        } else {
                            return None;
                        }
                    }
                }
            }
            // a piece tinypar asks nothing about (a recording's first ~300 characters…) reads no lookahead: it's out
            // at once, the same as after the pieces below are decoded
            let ready = self.pending.front().is_some_and(|w| !self.para.reads_lookahead(w));
            // Buffer up to 4 upcoming pieces (~10-16 sentences) so tinypar has rich bidirectional future context!
            while !ready && !self.eof && self.pending.len() < 5 {
                match m.with_threads(|| self.next_here()) {
                    Some(w) => self.pending.push_back(w),
                    None => {
                        if self.audio_eof {
                            self.eof = true;
                        } else {
                            return None;
                        }
                    }
                }
            }
            let cur_w = self.pending.pop_front()?;
            let mut la_words = Vec::new();
            for pw in &self.pending {
                la_words.extend_from_slice(pw);
            }
            let la_sents = crate::tinypar::ParaState::split_texts(&la_words);
            return Some(self.para.format_piece(para, cur_w, &la_sents, m.code(self.lang)));
        }
        m.with_threads(|| self.next_here())
    }
}

impl Transcription<'_> {
    fn next_here(&mut self) -> Option<Vec<Word>> {
        let n = self.total_frames();
        let tail_pad = (SR / FR) as usize;
        // when the end-of-turn head ends the sentence, the piece is decoded from the encoder output the
        // head has just read: one encoder pass, not two. That audio ends 0.24 s into the pause, with no silence added
        // (the head needs it so: with 0.8 s more silence heard, its P falls from ~0.95 to ~0.4); the words come out
        // the same or better (FLEURS, LibriSpeech, Golos, VOA: WER within +-0.3 of decoding the piece again with the
        // silence added, no last words lost)
        let share = self.m.asr.has_head();
        loop {
            let Some(first) = self.speech_from(self.open0) else {
                if !self.audio_eof && self.ctx == 0 {
                    // Discard pure silence behind `open0` so long silent stretches don't grow the buffer,
                    // while retaining up to one CAP (20 s) window when nothing has been emitted yet so
                    // an EOF VAD-bypass fallback can still rescue quiet whispered speech.
                    if self.emitted_any || n > (CAP / FR) as usize {
                        // Retain `VAD_PRE_PAD_FRAMES` (~320 ms) so soft speech starting right
                        // at the next chunk boundary isn't dropped before VAD triggers.
                        self.open0 = n.saturating_sub(VAD_PRE_PAD_FRAMES).max(self.open0);
                        self.eou_tried_to = 0;
                        self.drain_old();
                    }
                    return None;
                }
                if self.audio_eof && !self.emitted_any && !self.eof_fallback_tried {
                    self.eof_fallback_tried = true;
                    if let Some(ws) = self.eof_vad_bypass(n) {
                        let ended = is_end(&ws[ws.len() - 1].w, &self.m.asr.langs[self.lang]);
                        let out = self.out(&balance_quotes(ws));
                        self.open0 = n;
                        self.ctx = 0;
                        self.eou_tried_to = 0;
                        self.drain_old();
                        self.ended = ended;
                        self.emitted_any = true;
                        return Some(out);
                    }
                }
                return None;
            };
            // the piece: up to 3 s of silence, at most CAP of audio from its first speech
            let cap_end = first + (CAP / FR) as usize;
            // its flags, the 0.24 s looked into after it, and some for the words' times (see `out`)
            self.heard_to(cap_end + 6 + tail_pad);
            let (mut b, mut quiet, mut eou) = (first, 0, false);
            let mut pre = None; // the frame map and encoder output the head read
            let mut heard = None; // and where its audio stops (s)
            while b < n && b < cap_end && quiet < LONG {
                quiet = if self.vf_at(b) { 0 } else { quiet + 1 };
                b += 1;
                // 0.24 s into a pause: has the speaker finished? (the turn so far, <= 30 s; ended at 0.48 s of silence)
                if quiet == 6 && self.m.asr.has_head() {
                    if !self.audio_eof && b + 6 + tail_pad > n {
                        // Need 0.24 s to confirm the pause + 1.0 s lookahead for `spans` before running EOU.
                        return None;
                    }
                    if b > self.eou_tried_to && self.vf_slice(b, (b + 6).min(n)).iter().all(|v| !v) {
                        self.eou_tried_to = b;
                        let p = if share && self.ctx == 0 {
                            // Keep up to `VAD_PRE_PAD_FRAMES` (~320 ms) of unvoiced lead-in before `first`
                            // when speech begins right near `open0`, so soft initial words aren't clipped.
                            let pre_a = self.onset_pre_pad(self.open0, first);
                            // the turn as a decoding hears it (long silences cut), up to this point of the pause
                            let (mut x, map) = compress(self.audio_slice(pre_a, b), self.vf_slice(pre_a, b), pre_a as i64);
                            x.truncate(map.len() * FR as usize);
                            let e = self.m.asr.encode_audio(&x, self.lang);
                            let p = e.as_ref().and_then(|(enc, te)| self.m.asr.head_on(enc, *te, self.lang).1);
                            if p.is_some_and(|p| p > 0.5) {
                                pre = e.map(|e| (map, e));
                                heard = Some((b as i64 * FR) as f64 / SR as f64);
                            }
                            p
                        } else {
                            let from = self.open0.max(b.saturating_sub(750));
                            self.m.eou(self.audio_slice(from, b), self.lang)
                        };
                        if p.is_some_and(|p| p > 0.5) {
                            b = (b + 6).min(n);
                            eou = true;
                            break;
                        }
                    }
                }
            }
            let mut end = eou || quiet >= LONG; // the sentence is over: a dot if the model wrote none
            if !self.audio_eof {
                // Before EOF, wait until the piece reaches a boundary (EOU, 3 s silence, or 20 s cap)
                // plus 1 s of VAD lookahead for `spans`.
                if (!end && b < cap_end) || b + tail_pad > n {
                    return None;
                }
            }
            let orig_b = b;
            let mut full = !end && b >= cap_end && (b < n || !self.audio_eof); // cut short: more speech may follow
            let mut last = !end && self.audio_eof && b >= n; // the audio ends inside the sentence
            // Keep explicit left context when set; otherwise retain up to `VAD_PRE_PAD_FRAMES`
            // (~320 ms) of unvoiced lead-in before `first` so soft initial words aren't clipped.
            let a = if self.ctx > 0 {
                self.open0.saturating_sub(self.ctx).max(self.base_frame)
            } else {
                self.onset_pre_pad(self.open0, first)
            };
            let cg = self.ctx_graph.as_ref();
            let o0 = (self.open0 as i64 * FR) as f64 / SR as f64 - 0.02;
            let used_pre = pre.is_some();
            let decode_compressed = |end_f: usize| -> Vec<W> {
                let (x, map) = compress(self.audio_slice(a, end_f), self.vf_slice(a, end_f), a as i64);
                if map.is_empty() {
                    return Vec::new();
                }
                let tk = self.m.asr.full(&x, self.lang, self.beam, false, cg);
                let tk: Vec<Token> = tk
                    .iter()
                    .map(|t| Token { frame: map[(t.frame as usize).min(map.len() - 1)] as u32, ..*t })
                    .collect();
                words(&self.m.asr.pieces, &tk, 0.0).into_iter().filter(|w| w.t >= o0).collect()
            };
            let mut ws: Vec<W> = match pre {
                Some((map, (enc, te))) => {
                    let tk = self.m.asr.search(&enc, te, self.lang, self.beam, false, cg);
                    crate::pool::give(enc);
                    if map.is_empty() {
                        Vec::new()
                    } else {
                        let tk: Vec<Token> = tk
                            .iter()
                            .map(|t| Token { frame: map[(t.frame as usize).min(map.len() - 1)] as u32, ..*t })
                            .collect();
                        words(&self.m.asr.pieces, &tk, 0.0).into_iter().filter(|w| w.t >= o0).collect()
                    }
                }
                None => decode_compressed(b),
            };
            // If reusing the TAIL-truncated EOU encoder returned empty, retry once with full TAIL silence.
            if ws.is_empty() && used_pre {
                heard = None;
                ws = decode_compressed(b);
            }
            // If a long (>3 s, e.g. CAP = 20 s) chunk decoded empty, subdivide at the best pause/energy dip
            // instead of advancing `open0 = b` and silently discarding up to 20 s of speech!
            let mut subdivided = false;
            while ws.is_empty() && b.saturating_sub(first) > MIN_SUBDIV_FRAMES {
                let split = pick_split_frame(self.audio_slice(first, b), self.vf_slice(first, b), first, b);
                if split <= first || split >= b {
                    break;
                }
                b = split;
                subdivided = true;
                heard = None;
                ws = decode_compressed(b);
            }
            if subdivided {
                end = false;
                full = b < n || !self.audio_eof;
                last = false;
            }
            if let (Some(t), Some(w)) = (heard, ws.last_mut()) {
                heard_until(w, t);
            }
            let (keep, next, ctx) = if !full || ws.len() < 2 {
                // a sentence end or the end of the audio (or single-word / empty subdivided prefix)
                if end {
                    if let Some(last) = ws.last_mut() {
                        if !is_end(&last.w, &self.m.asr.langs[self.lang]) {
                            last.w = crate::compat::cat_char(trim_trail(&last.w, &self.m.asr.langs[self.lang]), end_mark(&self.m.asr.langs[self.lang]));
                        }
                    }
                } else if last && ws.last().is_some_and(|w| open_end(&w.w, &self.m.asr.langs[self.lang])) {
                    // the audio ends inside the sentence, with no mark or a plain full stop: the end-of-turn head (as
                    // live, on the turn with at least 0.24 s of silence after it) gives a full stop if the speaker had
                    // finished, "..." if not
                    let from = self.open0.max(b.saturating_sub(750));
                    let mut turn = self.audio_slice(from, b).to_vec();
                    turn.resize(turn.len() + (PAD as usize - quiet.min(PAD as usize)) * FR as usize, 0.0);
                    if let (Some(p), Some(w)) = (self.m.eou(&turn, self.lang), ws.last_mut()) {
                        w.w = close(&w.w, p > 0.5, &self.m.asr.langs[self.lang]);
                    }
                }
                let next_ctx = if subdivided && b < orig_b && !ws.is_empty() { (SR / FR) as usize } else { 0 };
                (ws.len(), b, next_ctx)
            } else if let Some(j) = (0..ws.len() - 1).rev().find(|&j| is_end(&ws[j].w, &self.m.asr.langs[self.lang])) {
                (j + 1, cut(&ws, j), (SR / FR) as usize)
            } else {
                let j = longest_pause(&ws).unwrap_or(ws.len() - 2);
                (j + 1, cut(&ws, j), (4 * SR / FR) as usize)
            };
            let next = next.max(self.open0 + 1);
            ws.truncate(keep);
            if ws.is_empty() {
                self.open0 = next;
                self.ctx = ctx;
                self.eou_tried_to = 0;
                if self.emitted_any || n > (CAP / FR) as usize {
                    self.drain_old();
                }
                continue;
            }
            let ended = is_end(&ws[ws.len() - 1].w, &self.m.asr.langs[self.lang]);
            if self.ended {
                ws[0].w = cap(&ws[0].w);
            }
            let out = self.out(&balance_quotes(ws));
            self.open0 = next;
            self.ctx = ctx;
            self.eou_tried_to = 0;
            self.drain_old();
            self.ended = ended;
            self.emitted_any = true;
            return Some(out);
        }
    }

    /// Single-pass VAD-bypass fallback at EOF when Silero VAD produced zero segments (or every VAD-gated piece
    /// decoded empty) across the whole clip, but the audio has real speech-level energy (e.g. quiet whispered speech).
    fn eof_vad_bypass(&mut self, n: usize) -> Option<Vec<W>> {
        let base = self.base_frame;
        if n <= base {
            return None;
        }
        let max_frames = (CAP / FR) as usize;
        let (start_f, end_f) = if n - base <= max_frames {
            (base, n)
        } else {
            // Pick a CAP-sized (20 s) window centered around the highest-energy 40 ms frame.
            let full_aud = self.audio_slice(base, n);
            let mut best_f = 0usize;
            let mut best_e = 0.0f32;
            for (i, fr) in full_aud.chunks_exact(FR as usize).enumerate() {
                let e: f32 = fr.iter().map(|&v| v * v).sum();
                if e > best_e {
                    best_e = e;
                    best_f = i;
                }
            }
            let center = base + best_f;
            let start = center.saturating_sub(max_frames / 2).max(base);
            let end = (start + max_frames).min(n);
            (end.saturating_sub(max_frames).max(base), end)
        };
        let aud = self.audio_slice(start_f, end_f);
        let Some((first_act, last_act)) = adaptive_speech_bounds(aud) else {
            return None;
        };
        let fr = FR as usize;
        let trim_start_f = start_f + first_act;
        let trim_end_f = start_f + last_act;
        let trimmed = &aud[first_act * fr..last_act * fr];
        if trimmed.len() < 4 * fr {
            return None;
        }
        let mut sum_sq = 0.0f64;
        let mut peak = 0.0f32;
        for &v in trimmed {
            let a = v.abs();
            if a > peak {
                peak = a;
            }
            sum_sq += (v as f64) * (v as f64);
        }
        let rms = ((sum_sq / trimmed.len() as f64) as f32).sqrt();
        let gain = if rms > 1e-5 && rms < 0.05 {
            (0.08 / rms).min(0.85 / peak.max(1e-6)).min(8.0).max(1.0)
        } else {
            1.0
        };
        let mut x = Vec::with_capacity(trimmed.len() + TAIL);
        if gain > 1.01 {
            x.extend(trimmed.iter().map(|&v| (v * gain).clamp(-1.0, 1.0)));
        } else {
            x.extend_from_slice(trimmed);
        }
        x.resize(x.len() + TAIL, 0.0);
        let tk = self.m.asr.full(&x, self.lang, self.beam, false, self.ctx_graph.as_ref());
        if tk.is_empty() {
            return None;
        }
        let span = (trim_end_f - trim_start_f).saturating_sub(1) as u32;
        let tk: Vec<Token> = tk
            .iter()
            .map(|t| Token { frame: trim_start_f as u32 + t.frame.min(span), ..*t })
            .collect();
        let mut ws = words(&self.m.asr.pieces, &tk, 0.0);
        if ws.is_empty() {
            return None;
        }
        if self.ended {
            ws[0].w = cap(&ws[0].w);
        }
        if ws.last().is_some_and(|w| open_end(&w.w, &self.m.asr.langs[self.lang])) {
            let mut turn = x[..trimmed.len()].to_vec();
            turn.resize(turn.len() + PAD as usize * fr, 0.0);
            if let (Some(p), Some(w)) = (self.m.eou(&turn, self.lang), ws.last_mut()) {
                w.w = close(&w.w, p > 0.5, &self.m.asr.langs[self.lang]);
            }
        }
        Some(ws)
    }
}

/// Frame halfway between word j and j + 1.
fn cut(ws: &[W], j: usize) -> usize {
    ((ws[j].te + ws[j + 1].t) / 2.0 / 0.04 + 0.5) as usize
}

/// Pick a split frame strictly inside `(start, end)` for subdividing a chunk that decoded empty.
/// Searches the middle 50% `[len/4 .. len - len/4]` for the midpoint of the longest unvoiced run,
/// falling back to the lowest-energy 40 ms frame (3-frame smoothed RMS) when VAD stayed continuously voiced.
pub(crate) fn pick_split_frame(audio_from_start: &[f32], vf_from_start: &[bool], start: usize, end: usize) -> usize {
    let len = end.saturating_sub(start);
    if len < 4 {
        return start + len / 2;
    }
    let lo = (len / 4).max(1);
    let hi = (len - len / 4).min(len - 1);
    if lo >= hi {
        return start + len / 2;
    }
    // 1. Prefer the midpoint of the longest unvoiced run in `[lo..hi]`.
    let vf_len = vf_from_start.len();
    let (mut best_run_start, mut best_run_len) = (0usize, 0usize);
    let (mut cur_start, mut cur_len) = (0usize, 0usize);
    for i in lo..hi {
        let voiced = i < vf_len && vf_from_start[i];
        if !voiced {
            if cur_len == 0 {
                cur_start = i;
            }
            cur_len += 1;
            if cur_len > best_run_len {
                best_run_start = cur_start;
                best_run_len = cur_len;
            }
        } else {
            cur_len = 0;
        }
    }
    if best_run_len > 0 {
        return start + best_run_start + best_run_len / 2;
    }
    // 2. VAD stayed voiced across the middle region: pick the lowest-energy dip (3-frame smoothed energy).
    let fr = FR as usize;
    let avail_frames = audio_from_start.len() / fr;
    if avail_frames >= hi {
        let frame_energy = |idx: usize| -> f32 {
            let s = &audio_from_start[idx * fr..(idx + 1) * fr];
            s.iter().map(|&v| v * v).sum()
        };
        let mut best_i = (lo + hi) / 2;
        let mut best_e = f32::INFINITY;
        for i in lo..hi {
            let mut e = frame_energy(i);
            if i > 0 {
                e += frame_energy(i - 1);
            }
            if i + 1 < avail_frames {
                e += frame_energy(i + 1);
            }
            if e < best_e {
                best_e = e;
                best_i = i;
            }
        }
        return start + best_i;
    }
    start + len / 2
}

/// Compute adaptive noise-floor active 40 ms frame bounds `(first_act, last_act)` for EOF VAD-bypass.
///
/// Uses 32 ms (`CHUNK`) frame RMS to estimate the 15th-percentile ambient noise floor (`p15_rms`)
/// and sets `threshold = f32::max(0.004, p15_rms * 2.5)`. Requires sustained active frames above
/// `threshold` plus peak / 90th-percentile SNR margin so stationary noise, hum, clicks, and silence
/// return `None` (0 leaks) while normalized or noisy speech still trims cleanly around speech.
pub(crate) fn adaptive_speech_bounds(samples: &[f32]) -> Option<(usize, usize)> {
    let fr = FR as usize;
    let n_fr = samples.len() / fr;
    if n_fr < 4 {
        return None;
    }
    let n_chunks = samples.len() / CHUNK;
    if n_chunks < 5 {
        return None;
    }
    let mut sum_sq = 0.0f64;
    let mut peak = 0.0f32;
    let mut chunk_rms = Vec::with_capacity(n_chunks);
    let mut nz_rms = Vec::with_capacity(n_chunks);
    for chunk in samples.chunks_exact(CHUNK) {
        let mut c_sq = 0.0f64;
        for &v in chunk {
            let a = v.abs();
            if a > peak {
                peak = a;
            }
            c_sq += (v as f64) * (v as f64);
        }
        sum_sq += c_sq;
        let rms = ((c_sq / CHUNK as f64) as f32).sqrt();
        chunk_rms.push(rms);
        if rms > 1e-5 {
            nz_rms.push(rms);
        }
    }
    let rms_sq = sum_sq / (n_chunks * CHUNK) as f64;
    if peak < 0.015 || rms_sq < (0.003f64 * 0.003f64) || nz_rms.is_empty() {
        return None;
    }

    // When at least half of the frames have non-zero ambient energy (e.g. normal / normalized audio
    // with brief Bluetooth warmup digital zeros), estimate the noise floor over non-zero frames so
    // leading exact zeros don't collapse `p15_rms` to 0. Otherwise the clip is mostly digital silence.
    let (p15_rms, p90_rms) = if nz_rms.len() * 2 >= n_chunks {
        nz_rms.sort_unstable_by(|a, b| a.total_cmp(b));
        let p15 = nz_rms[(nz_rms.len() - 1) * 15 / 100];
        let p90 = nz_rms[(nz_rms.len() - 1) * 90 / 100];
        (p15, p90)
    } else {
        let mut all = chunk_rms.clone();
        all.sort_unstable_by(|a, b| a.total_cmp(b));
        let p90 = all[(all.len() - 1) * 90 / 100];
        (0.0f32, p90)
    };

    // Require clear dynamic-range SNR margin above any elevated ambient noise floor so stationary
    // hum, white noise, and steady background noise (cafe/train/wind/car) never trigger bypass.
    if p15_rms > 0.001 && (p90_rms < p15_rms * 1.8 || peak < p15_rms * 4.0) {
        return None;
    }

    let threshold = f32::max(0.004, p15_rms * 2.5);
    let mut first_c = None;
    let mut last_c = 0usize;
    let mut active_chunks = 0usize;
    for (i, &r) in chunk_rms.iter().enumerate() {
        if r >= threshold {
            if first_c.is_none() {
                first_c = Some(i);
            }
            last_c = i;
            active_chunks += 1;
        }
    }
    if active_chunks < 5 {
        return None;
    }
    let c0 = first_c?;
    let f0 = (c0 * CHUNK) / fr;
    let f1 = ((last_c + 1) * CHUNK).div_ceil(fr).min(n_fr);
    // Keep 0.4 s (10 frames) of pre/post pad around the active speech island.
    let first_act = f0.saturating_sub(10);
    let last_act = (f1 + 10).min(n_fr);
    if last_act.saturating_sub(first_act) < 4 {
        return None;
    }
    Some((first_act, last_act))
}

/// Whether `samples` (16 kHz mono) contains enough sustained acoustic energy above the adaptive
/// noise floor to warrant an EOF VAD-bypass decode when Silero VAD produced zero speech segments.
#[cfg(test)]
pub(crate) fn has_speech_energy(samples: &[f32]) -> bool {
    adaptive_speech_bounds(samples).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pick_split_frame_prefers_unvoiced_gap_and_energy_dip() {
        let fr = FR as usize;
        // 1. Unvoiced pause inside middle 50% of a 20 s (500-frame) chunk.
        let mut vf = vec![true; 500];
        for f in 210..230 {
            vf[f] = false;
        }
        let audio = vec![0.1f32; 500 * fr];
        let split = pick_split_frame(&audio, &vf, 100, 600);
        // Midpoint of unvoiced run [210..230) is 220 -> global frame 100 + 220 = 320.
        assert_eq!(split, 320);

        // 2. Continuously voiced chunk (low VAD): splits at lowest-energy dip in middle 50%.
        let vf_all = vec![true; 500];
        let mut audio_dip = vec![0.2f32; 500 * fr];
        for f in 298..303 {
            audio_dip[f * fr..(f + 1) * fr].fill(0.001);
        }
        let split_dip = pick_split_frame(&audio_dip, &vf_all, 100, 600);
        assert!((398..=402).contains(&split_dip), "expected split near dip 400, got {split_dip}");

        // 3. Always strictly narrows a chunk > MIN_SUBDIV_FRAMES so subdivision always terminates.
        let mut b = 600usize;
        let mut steps = 0usize;
        while b.saturating_sub(100) > MIN_SUBDIV_FRAMES {
            let s = pick_split_frame(&audio[..(b - 100) * fr], &vf_all[..b - 100], 100, b);
            assert!(s > 100 && s < b, "split {s} not strictly inside (100, {b})");
            b = s;
            steps += 1;
            assert!(steps <= 10, "subdivision did not converge quickly");
        }
    }

    #[test]
    fn has_speech_energy_distinguishes_silence_clicks_and_whisper() {
        let fr = FR as usize;
        // Pure silence -> false
        assert!(!has_speech_energy(&vec![0.0; 50 * fr]));
        // Very quiet noise floor -> false
        assert!(!has_speech_energy(&vec![0.001; 50 * fr]));
        // Short impulsive click (1 frame spike, rest silent) -> false
        let mut click = vec![0.0f32; 50 * fr];
        click[10 * fr..10 * fr + 20].fill(0.5);
        assert!(!has_speech_energy(&click));
        // Too short (< 160 ms) -> false
        assert!(!has_speech_energy(&vec![0.1; 3 * fr]));
        // Whispered speech (~083402267Z profile: ~2.7s, rms ~0.010, peak ~0.17, active frames >= 4) -> true
        let mut whisper = vec![0.001f32; 68 * fr];
        for f in 15..35 {
            for i in 0..fr {
                whisper[f * fr + i] = if i % 2 == 0 { 0.02 } else { -0.02 };
            }
        }
        whisper[20 * fr] = 0.17;
        assert!(has_speech_energy(&whisper));
    }

    #[test]
    fn adaptive_speech_bounds_handles_lifted_floor_and_rejects_pure_noise() {
        let fr = FR as usize;

        // 1. Lifted-floor whispered speech (8x-normalized 083402267Z profile):
        //    10 frames exact digital zeros (Bluetooth warmup), 25 frames ambient noise at 0.0136 RMS
        //    (well above the old 0.004 threshold!), 20 frames whispered speech at 0.16 RMS (peak 0.85),
        //    25 frames trailing ambient noise at 0.0136 RMS.
        let mut lifted = vec![0.0f32; 80 * fr];
        for f in 10..80 {
            let amp = if (35..55).contains(&f) { 0.16f32 } else { 0.0136f32 };
            for i in 0..fr {
                lifted[f * fr + i] = if i % 2 == 0 { amp } else { -amp };
            }
        }
        lifted[40 * fr] = 0.85;
        let bounds = adaptive_speech_bounds(&lifted).expect("lifted-floor whispered speech must pass");
        // Must trim past the leading ambient noise floor (not start at frame 0!).
        assert!(bounds.0 >= 20 && bounds.0 <= 30, "expected trimmed start near 25, got {:?}", bounds);
        assert!(bounds.1 >= 55 && bounds.1 <= 70, "expected trimmed end near 65, got {:?}", bounds);

        // 2. Noisy speech (+0 dB SNR profile: ambient floor 0.04, speech burst 0.14, peak 0.35).
        let mut noisy = vec![0.0f32; 80 * fr];
        for f in 0..80 {
            let amp = if (30..50).contains(&f) { 0.14f32 } else { 0.04f32 };
            for i in 0..fr {
                noisy[f * fr + i] = if i % 2 == 0 { amp } else { -amp };
            }
        }
        noisy[35 * fr] = 0.35;
        let nbounds = adaptive_speech_bounds(&noisy).expect("0 dB noisy speech must pass");
        assert!(nbounds.0 >= 15 && nbounds.0 <= 25, "expected trimmed noisy start near 20, got {:?}", nbounds);

        // 3. Stationary 60 Hz hum (3 s at 0.05 amplitude) -> 0 leaks (None).
        let mut hum = vec![0.0f32; 75 * fr];
        for (i, s) in hum.iter_mut().enumerate() {
            *s = 0.05 * (2.0 * core::f32::consts::PI * 60.0 * i as f32 / 16000.0).sin();
        }
        assert!(adaptive_speech_bounds(&hum).is_none(), "60 Hz hum must not trigger EOF bypass");

        // 4. Stationary white noise (3 s at 0.05 and 0.15 amplitude) -> 0 leaks (None).
        for amp in [0.05f32, 0.15f32] {
            let mut rng = 0x1234_5678u32;
            let mut white = vec![0.0f32; 75 * fr];
            for s in &mut white {
                rng = rng.wrapping_mul(1664525).wrapping_add(1013904223);
                *s = ((rng as i32) as f32 / 2_147_483_648.0) * amp;
            }
            assert!(adaptive_speech_bounds(&white).is_none(), "white noise (amp={amp}) must not trigger EOF bypass");
        }

        // 5. Mildly modulated ambient noise (p90/p15 < 1.8, like cafe/train/wind) -> 0 leaks (None).
        let mut ambient = vec![0.0f32; 100 * fr];
        for f in 0..100 {
            let amp = 0.05 + 0.025 * ((f % 7) as f32 / 6.0);
            for i in 0..fr {
                ambient[f * fr + i] = if i % 2 == 0 { amp } else { -amp };
            }
        }
        assert!(adaptive_speech_bounds(&ambient).is_none(), "ambient noise must not trigger EOF bypass");
    }
}
