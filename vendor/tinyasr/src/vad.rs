//! Silero VAD v5 / v6 (16 kHz branch of silero_vad.onnx): speech probability per 512-sample chunk.
//!
//! STFT as a convolution (256-sample window, hop 128) -> magnitude -> 4 convolutions (k=3) with ReLU -> LSTM cell
//! (128) -> ReLU -> linear -> sigmoid. The model sees 64 samples of the previous chunk before each chunk.

use alloc::vec;
use alloc::vec::Vec;

use crate::kernels::{Packed, gemm_into, sigmoid, tanh};

#[cfg(not(feature = "std"))]
use crate::compat::F32Ext;
use crate::onnx::Graph;

pub const CHUNK: usize = 512;
/// Speech onset pre-pad in 32 ms Silero VAD chunks (10 x 32 ms = 320 ms) so soft initial words
/// are not clipped when VAD triggers late on speech onset.
pub const PRE_PAD_CHUNKS: usize = 10;
/// Speech onset pre-pad in 16 kHz samples (320 ms = 5120 samples).
pub const PRE_PAD_SAMPLES: usize = PRE_PAD_CHUNKS * CHUNK;
const CTX: usize = 64;
const H: usize = 128;

struct Conv {
    w: Packed, // out x (in * 3), [in channel][tap]
    b: Vec<f32>,
    stride: usize,
}

pub struct Vad {
    basis: Packed, // 258 x 256: rows 0..129 real, 129..258 imaginary
    convs: Vec<Conv>,
    w_ih: Packed,
    w_hh: Packed,
    b: Vec<f32>, // b_ih + b_hh
    out_w: Vec<f32>,
    out_b: f32,
}

/// Reusable scratch buffers for `Vad::chunk` (eliminates ~13 heap allocations per 32 ms chunk).
#[derive(Clone, Default)]
struct VadScratch {
    a: Vec<f32>,
    frames: Vec<f32>,
    spec: Vec<f32>,
    buf0: Vec<f32>,
    buf1: Vec<f32>,
    col: Vec<f32>,
    gi: Vec<f32>,
    gh: Vec<f32>,
}

/// The running state of one audio stream.
#[derive(Clone)]
pub struct VadState {
    h: Vec<f32>,
    c: Vec<f32>,
    ctx: Vec<f32>,
    scratch: VadScratch,
}

impl VadState {
    pub fn new() -> VadState {
        VadState { h: vec![0.0; H], c: vec![0.0; H], ctx: vec![0.0; CTX], scratch: VadScratch::default() }
    }
}

impl Default for VadState {
    fn default() -> VadState {
        VadState::new()
    }
}

impl Vad {
    #[cold]
    pub fn from_onnx(b: &[u8]) -> Result<Vad, &'static str> {
        let g = Graph::parse(b)?;
        // weights of the 16 kHz branch: v6 prefixes them with "16k/", v5 with "If_0_then_branch__Inline_0__"
        let pfx = if g.tensor("16k/stft.forward_basis_buffer").is_ok() {
            "16k/"
        } else {
            "If_0_then_branch__Inline_0__"
        };
        let w = |name: &str| -> Result<Vec<f32>, &'static str> {
            let mut key = alloc::string::String::from(pfx);
            key.push_str(name);
            Ok(g.tensor(&key).map_err(|_| "silero_vad.onnx: weights not found (Silero VAD v5 or v6 expected)")?.f32s())
        };
        // a weight of exactly n values
        let wn = |name: &str, n: usize| -> Result<Vec<f32>, &'static str> {
            let v = w(name)?;
            if v.len() == n { Ok(v) } else { Err("silero_vad.onnx: a weight has an unexpected size (Silero VAD v5 or v6 expected)") }
        };
        let basis = wn("stft.forward_basis_buffer", 258 * 256)?;
        let mut convs = Vec::new();
        for (i, (cin, cout, stride)) in [(129, 128, 1), (128, 64, 2), (64, 64, 2), (64, 128, 1)].into_iter().enumerate() {
            let wt = wn(&crate::compat::cat_idx("encoder.", i, ".reparam_conv.weight"), cout * cin * 3)?;
            convs.push(Conv { w: Packed::from_rows(&wt, cout, cin * 3), b: wn(&crate::compat::cat_idx("encoder.", i, ".reparam_conv.bias"), cout)?, stride });
        }
        let (bi, bh) = (wn("decoder.rnn.bias_ih", 4 * H)?, wn("decoder.rnn.bias_hh", 4 * H)?);
        Ok(Vad {
            basis: Packed::from_rows(&basis, 258, 256),
            convs,
            w_ih: Packed::from_rows(&wn("decoder.rnn.weight_ih", 4 * H * H)?, 4 * H, H),
            w_hh: Packed::from_rows(&wn("decoder.rnn.weight_hh", 4 * H * H)?, 4 * H, H),
            b: bi.iter().zip(&bh).map(|(a, b)| a + b).collect(),
            out_w: wn("decoder.decoder.2.weight", H)?,
            out_b: wn("decoder.decoder.2.bias", 1)?[0],
        })
    }

    /// Speech probability of the next 512 samples.
    pub fn chunk(&self, st: &mut VadState, x: &[f32]) -> f32 {
        assert_eq!(x.len(), CHUNK);
        let sc = &mut st.scratch;
        // context + chunk, reflect-padded by 64 on the right
        let n = CTX + CHUNK;
        if sc.a.len() != n + 64 {
            sc.a.resize(n + 64, 0.0);
        }
        sc.a[..CTX].copy_from_slice(&st.ctx);
        sc.a[CTX..n].copy_from_slice(x);
        for i in 0..64 {
            sc.a[n + i] = sc.a[n - 2 - i];
        }
        st.ctx.copy_from_slice(&x[CHUNK - CTX..]);
        // STFT magnitudes: 4 frames x 129 bins (time-major)
        let t = (sc.a.len() - 256) / 128 + 1;
        if sc.frames.len() != t * 256 {
            sc.frames.resize(t * 256, 0.0);
        }
        for (i, f) in sc.frames.chunks_exact_mut(256).enumerate() {
            f.copy_from_slice(&sc.a[i * 128..i * 128 + 256]);
        }
        if sc.spec.len() != t * 258 {
            sc.spec.resize(t * 258, 0.0);
        }
        gemm_into(&sc.frames, t, &self.basis, None, &mut sc.spec);
        let h_len = t * 129;
        if sc.buf0.len() < h_len {
            sc.buf0.resize(h_len, 0.0);
        }
        for (fi, r) in sc.spec.chunks_exact(258).enumerate() {
            let dst = &mut sc.buf0[fi * 129..(fi + 1) * 129];
            for k in 0..129 {
                dst[k] = (r[k] * r[k] + r[129 + k] * r[129 + k]).sqrt();
            }
        }
        let (mut frames, mut ch) = (t, 129);
        for c in &self.convs {
            let out_t = (frames - 1) / c.stride + 1;
            let col_len = out_t * ch * 3;
            if sc.col.len() < col_len {
                sc.col.resize(col_len, 0.0);
            }
            im2col_into(&sc.buf0[..frames * ch], frames, ch, out_t, c.stride, &mut sc.col[..col_len]);
            let out_len = out_t * c.w.n;
            if sc.buf1.len() < out_len {
                sc.buf1.resize(out_len, 0.0);
            }
            gemm_into(&sc.col[..col_len], out_t, &c.w, Some(&c.b), &mut sc.buf1[..out_len]);
            sc.buf1[..out_len].iter_mut().for_each(|v| *v = v.max(0.0));
            core::mem::swap(&mut sc.buf0, &mut sc.buf1);
            (frames, ch) = (out_t, c.w.n);
        }
        // one frame of 128 left: LSTM cell (gates i, f, g, o)
        if sc.gi.len() != 4 * H {
            sc.gi.resize(4 * H, 0.0);
        }
        if sc.gh.len() != 4 * H {
            sc.gh.resize(4 * H, 0.0);
        }
        gemm_into(&sc.buf0[..H], 1, &self.w_ih, Some(&self.b), &mut sc.gi);
        gemm_into(&st.h, 1, &self.w_hh, None, &mut sc.gh);
        for j in 0..H {
            let g = |k: usize| sc.gi[k * H + j] + sc.gh[k * H + j];
            let (i, f, c, o) = (sigmoid(g(0)), sigmoid(g(1)), tanh(g(2)), sigmoid(g(3)));
            st.c[j] = f * st.c[j] + i * c;
            st.h[j] = o * tanh(st.c[j]);
        }
        let z: f32 = st.h.iter().zip(&self.out_w).map(|(h, w)| h.max(0.0) * w).sum::<f32>() + self.out_b;
        sigmoid(z)
    }
}

/// Rows of [channel][tap] for a k=3, pad=1 convolution over time-major input (frames x ch), written into `col`.
fn im2col_into(x: &[f32], frames: usize, ch: usize, out_frames: usize, stride: usize, col: &mut [f32]) {
    assert_eq!(col.len(), out_frames * ch * 3);
    col.fill(0.0);
    for (t, row) in col.chunks_exact_mut(ch * 3).enumerate() {
        for j in 0..3 {
            let src = (t * stride + j) as isize - 1;
            if src < 0 || src as usize >= frames {
                continue;
            }
            let s = &x[src as usize * ch..(src as usize + 1) * ch];
            for (i, v) in s.iter().enumerate() {
                row[i * 3 + j] = *v;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn im2col_into_matches_padding_and_stride() {
        // 3 frames x 2 channels: [[1, 2], [3, 4], [5, 6]]
        let x = [1.0f32, 2.0, 3.0, 4.0, 5.0, 6.0];
        let mut col = vec![99.0f32; 3 * 2 * 3];
        im2col_into(&x, 3, 2, 3, 1, &mut col);
        // Frame 0: pad, f0, f1 -> ch0: [0, 1, 3], ch1: [0, 2, 4]
        assert_eq!(&col[0..6], &[0.0, 1.0, 3.0, 0.0, 2.0, 4.0]);
        // Frame 1: f0, f1, f2 -> ch0: [1, 3, 5], ch1: [2, 4, 6]
        assert_eq!(&col[6..12], &[1.0, 3.0, 5.0, 2.0, 4.0, 6.0]);
        // Frame 2: f1, f2, pad -> ch0: [3, 5, 0], ch1: [4, 6, 0]
        assert_eq!(&col[12..18], &[3.0, 5.0, 0.0, 4.0, 6.0, 0.0]);
    }

    #[test]
    fn pre_pad_constants_cover_320ms() {
        assert_eq!(PRE_PAD_CHUNKS, 10);
        assert_eq!(PRE_PAD_SAMPLES, 5120);
        assert_eq!(PRE_PAD_SAMPLES % 640, 0); // aligns cleanly to 40 ms encoder frames (8 frames)
    }
}
