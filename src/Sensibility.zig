//! Local "should this transcript be dropped?" policy.
//!
//! Whisper has well-known failure modes on silence, breath noise, music, and
//! short out-of-distribution input. The model is overconfident: it produces
//! grammatically clean but semantically empty strings ("Thanks for watching!",
//! "Subtitles by Amara.org community", looping single tokens, ...). We don't
//! want to spend a local LLM call (or interrupt the user) on text we can detect
//! as garbage.
//!
//! `classify` sorts a transcript by what the *text alone* can establish:
//!
//!   1. `.degenerate` — empty, or the same word/trigram looping. Nobody says
//!      this, at any confidence.
//!   2. `.caption_artifact` — exact match against a phrase that only ever comes
//!      from captioned video ("thanks for watching", "[Music]"). Nobody dictates
//!      these either.
//!   3. `.ambiguous_phrase` — exact match against a short phrase Whisper emits
//!      over silence that a user might equally have said on purpose ("okay",
//!      "thank you"). Text alone genuinely cannot tell these apart, and the
//!      old behaviour of dropping them unconditionally ate real dictation.
//!   4. `.sensible` — nothing matched.
//!
//! Only `.ambiguous_phrase` can be overturned, and only by evidence from the
//! decoder: `shouldDrop` keeps one when the model was confident about it. That
//! split is the point. A looping hallucination is often decoded *confidently*,
//! so confidence must not rescue it; and "thanks for watching" is not something
//! a dictation user says however clearly it was decoded.
//!
//! Measured on large-v3-turbo, three synthetic voices against synthetic silence
//! and mic hum (see `min_average_log_probability`), the two distributions
//! separate for the phrases that matter and overlap for the rest — which is why
//! the gate is deliberately conservative: failing it reproduces the old
//! unconditional drop, so this can only ever recover text, never lose more.
//!
//! Everything here is pure and allocation-free.

const std = @import("std");

/// Same single token repeated this many times in a row → loop.
const max_token_repeat: usize = 5;
/// Same trigram repeated this many times anywhere in the transcript → loop.
const max_trigram_repeat: usize = 3;

/// Phrases that only ever come from captioned video, compared case- and
/// punctuation-insensitively. No dictation user utters these, so no amount of
/// decoder confidence redeems one.
const caption_artifacts: []const []const u8 = &.{
    "thanks for watching",
    "thank you for watching",
    "thanks for watching the video",
    "thank you so much for watching",
    "please subscribe",
    "subtitles by the amara org community",
    "subtitles by",
    "transcribed by",
    "music",
    "applause",
    "silence",
};

/// Phrases Whisper emits over silence that are also plausible things to dictate.
/// Matching one is not evidence of a hallucination by itself — measured, spoken
/// "okay" and a silence-filled "you" are the same four characters and only the
/// decoder's confidence separates them.
const ambiguous_phrases: []const []const u8 = &.{
    "you",
    "thank you",
    "bye",
    "okay",
    "hmm",
    "uh",
    "um",
};

/// What the text alone establishes. Ordered by how firmly: only the last can be
/// overturned by decoder evidence.
pub const Verdict = enum {
    sensible,
    /// Empty, or a repeated word/trigram loop.
    degenerate,
    /// A captioned-video phrase.
    caption_artifact,
    /// A short phrase that is both a known Whisper filler and a plausible
    /// utterance. The only verdict `shouldDrop` will reconsider.
    ambiguous_phrase,
};

/// Decoder evidence for one transcript. Fields are optional because a model may
/// not produce them and because a transcript stitched from several decodes has
/// no single value; absent evidence leaves the text-only verdict standing.
pub const Confidence = struct {
    average_log_probability: ?f32 = null,
    minimum_token_probability: ?f32 = null,
};

/// Mean token log probability an ambiguous phrase must beat to be treated as
/// really spoken.
///
/// Calibrated on ggml-large-v3-turbo. Spoken "okay"/"thank you"/"bye" across
/// three macOS voices at two rates landed in [-0.354, -0.012]; the worst was
/// -0.354. Hallucinations over synthetic silence and 60 Hz hum landed in
/// [-1.704, -0.538]; the best was -0.538, a hum decoded as "Thank you.". This
/// sits between them.
///
/// The margin is roughly 0.09 either side and the positives are synthetic
/// speech, which is cleaner than a real microphone, so treat this as a starting
/// point that wants re-calibrating against recorded human audio.
pub const min_average_log_probability: f32 = -0.45;

/// Weakest single token an ambiguous phrase may contain. Same corpus: 0.590 was
/// the worst among spoken "okay"/"thank you"/"bye", 0.342 the best among the
/// hallucinations. Required *in addition* to the mean, so one very unsure word
/// disqualifies a phrase that averages out well.
pub const min_token_probability: f32 = 0.5;

/// Spoken "you", "um" and "hmm" measured below both gates, so they stay dropped
/// exactly as before. This gate recovers "okay", "thank you" and "bye"; widening
/// it to the rest needs data this corpus does not have.
/// Sort a transcript by what its text alone establishes. Pure; no allocation.
pub fn classify(text: []const u8) Verdict {
    var trim_buf: [512]u8 = undefined;
    const trimmed = trimAndCanonicalize(text, &trim_buf);
    if (trimmed.len == 0) return .degenerate;

    // Loops before the phrase lists: "okay okay okay okay okay" is a loop, not
    // an ambiguous phrase, and must not become rescuable by matching one.
    //
    // Token-level loop checks operate on the canonicalized text so we keep word
    // boundaries intact (the canonicalizer collapsed punctuation but tokens
    // are easier to reason about by splitting on whitespace).
    if (hasTokenLoop(trimmed, max_token_repeat)) return .degenerate;
    if (hasTrigramLoop(trimmed, max_trigram_repeat)) return .degenerate;

    if (matchesAny(caption_artifacts, trimmed)) return .caption_artifact;
    if (matchesAny(ambiguous_phrases, trimmed)) return .ambiguous_phrase;

    return .sensible;
}

/// Whether to drop a transcript instead of delivering it.
///
/// `confidence` is the decoder's evidence for this exact text, or null when
/// there is none covering the whole of it. Null reproduces the text-only
/// verdict, so a caller that cannot supply evidence keeps the old behaviour.
pub fn shouldDrop(text: []const u8, confidence: ?Confidence) bool {
    return switch (classify(text)) {
        .sensible => false,
        .degenerate, .caption_artifact => true,
        .ambiguous_phrase => !spokenConfidently(confidence),
    };
}

/// Both gates, spelled so anything missing or NaN falls through to `false`: an
/// absent metric must never clear a threshold. Zero would be worse than absent
/// here — it is a perfectly confident log probability.
fn spokenConfidently(confidence: ?Confidence) bool {
    const evidence = confidence orelse return false;
    const average = evidence.average_log_probability orelse return false;
    const minimum = evidence.minimum_token_probability orelse return false;
    return average > min_average_log_probability and minimum > min_token_probability;
}

/// Lowercase, strip ASCII punctuation, collapse internal whitespace into
/// single spaces, trim leading/trailing whitespace. Writes into `buf` and
/// returns a slice of the prefix actually used. Truncates silently when the
/// input would overflow the buffer — fine because all subsequent checks
/// operate on the canonicalized prefix.
fn trimAndCanonicalize(text: []const u8, buf: []u8) []const u8 {
    std.debug.assert(buf.len > 0);
    var out_len: usize = 0;
    var prev_space = true; // suppress leading whitespace
    for (text) |raw| {
        if (out_len == buf.len) break;
        const lower = std.ascii.toLower(raw);
        const is_alnum = std.ascii.isAlphanumeric(lower);
        if (is_alnum) {
            buf[out_len] = lower;
            out_len += 1;
            prev_space = false;
        } else if (!prev_space) {
            buf[out_len] = ' ';
            out_len += 1;
            prev_space = true;
        }
    }
    // strip trailing space introduced by canonicalization
    while (out_len > 0 and buf[out_len - 1] == ' ') : (out_len -= 1) {}
    return buf[0..out_len];
}

fn matchesAny(phrases: []const []const u8, canonical: []const u8) bool {
    for (phrases) |needle| {
        if (std.mem.eql(u8, canonical, needle)) return true;
    }
    return false;
}

fn hasTokenLoop(canonical: []const u8, threshold: usize) bool {
    std.debug.assert(threshold >= 2);
    var iter = std.mem.splitScalar(u8, canonical, ' ');
    var prev: ?[]const u8 = null;
    var run: usize = 1;
    while (iter.next()) |tok| {
        if (tok.len == 0) continue;
        if (prev) |p| {
            if (std.mem.eql(u8, tok, p)) {
                run += 1;
                if (run >= threshold) return true;
            } else {
                run = 1;
            }
        }
        prev = tok;
    }
    return false;
}

fn hasTrigramLoop(canonical: []const u8, threshold: usize) bool {
    std.debug.assert(threshold >= 2);

    // Cap analyzed token count to bound work on pathologically long input.
    const max_tokens: usize = 512;
    var tokens: [max_tokens][]const u8 = undefined;
    var n: usize = 0;

    var iter = std.mem.splitScalar(u8, canonical, ' ');
    while (iter.next()) |tok| {
        if (tok.len == 0) continue;
        if (n == max_tokens) break;
        tokens[n] = tok;
        n += 1;
    }

    if (n < 3 * threshold) return false;

    // Fixed-size O(n^2 / 9) comparison: for each starting position i, count
    // how many times the trigram (tokens[i], tokens[i+1], tokens[i+2])
    // appears at later non-overlapping positions. With n capped at 512 this
    // is at most ~30k comparisons.
    var i: usize = 0;
    while (i + 2 < n) : (i += 1) {
        const t0 = tokens[i];
        const t1 = tokens[i + 1];
        const t2 = tokens[i + 2];
        var count: usize = 1;
        var j: usize = i + 3;
        while (j + 2 < n) : (j += 1) {
            if (std.mem.eql(u8, tokens[j], t0) and
                std.mem.eql(u8, tokens[j + 1], t1) and
                std.mem.eql(u8, tokens[j + 2], t2))
            {
                count += 1;
                if (count >= threshold) return true;
                j += 2; // skip past the matched window
            }
        }
    }
    return false;
}

test "blank and whitespace are degenerate" {
    try std.testing.expectEqual(Verdict.degenerate, classify(""));
    try std.testing.expectEqual(Verdict.degenerate, classify("   "));
    try std.testing.expectEqual(Verdict.degenerate, classify("\n\t .. "));
}

test "caption artifacts are never rescuable" {
    try std.testing.expectEqual(Verdict.caption_artifact, classify("Thanks for watching!"));
    try std.testing.expectEqual(Verdict.caption_artifact, classify("THANKS FOR WATCHING."));
    try std.testing.expectEqual(Verdict.caption_artifact, classify(" thanks   for   watching "));
    try std.testing.expectEqual(Verdict.caption_artifact, classify("Subtitles by the Amara.org community"));
    try std.testing.expectEqual(Verdict.caption_artifact, classify("[Music]"));

    // Measured: spoken "thanks for watching" reached -0.546 with a 0.250 weakest
    // token, which is inside the range hallucinations occupy. Even perfect
    // confidence must not deliver it, because nobody dictates it.
    try std.testing.expect(shouldDrop("Thanks for watching!", .{
        .average_log_probability = 0.0,
        .minimum_token_probability = 1.0,
    }));
}

test "ambiguous phrases survive when the decoder was confident" {
    try std.testing.expectEqual(Verdict.ambiguous_phrase, classify("Okay."));
    try std.testing.expectEqual(Verdict.ambiguous_phrase, classify("you"));
    try std.testing.expectEqual(Verdict.ambiguous_phrase, classify("Thank you"));

    // Spoken "Okay." at its worst measured values.
    try std.testing.expect(!shouldDrop("Okay.", .{
        .average_log_probability = -0.354,
        .minimum_token_probability = 0.590,
    }));
    // A 60 Hz hum decoded as "Thank you." — the closest hallucination measured.
    try std.testing.expect(shouldDrop("Thank you.", .{
        .average_log_probability = -0.538,
        .minimum_token_probability = 0.206,
    }));
    // Silence decoded as "you".
    try std.testing.expect(shouldDrop("you", .{
        .average_log_probability = -1.072,
        .minimum_token_probability = 0.342,
    }));
}

test "both gates are required, and neither is cleared by an absent metric" {
    // Confident on average, but one token the model was unsure of.
    try std.testing.expect(shouldDrop("Okay.", .{
        .average_log_probability = -0.1,
        .minimum_token_probability = 0.2,
    }));
    // Every token individually plausible, but weak overall.
    try std.testing.expect(shouldDrop("Okay.", .{
        .average_log_probability = -0.9,
        .minimum_token_probability = 0.9,
    }));
    // Missing evidence must not pass as good evidence.
    try std.testing.expect(shouldDrop("Okay.", null));
    try std.testing.expect(shouldDrop("Okay.", .{ .minimum_token_probability = 0.9 }));
    try std.testing.expect(shouldDrop("Okay.", .{ .average_log_probability = -0.1 }));
    // NaN is what the C ABI reports for an absent metric; it must not clear a
    // threshold by comparing false against it.
    try std.testing.expect(shouldDrop("Okay.", .{
        .average_log_probability = std.math.nan(f32),
        .minimum_token_probability = std.math.nan(f32),
    }));
}

test "real sentences are delivered regardless of confidence" {
    try std.testing.expectEqual(Verdict.sensible, classify("Hello, please open the file in the editor."));
    try std.testing.expectEqual(Verdict.sensible, classify("The quick brown fox jumps over the lazy dog."));
    try std.testing.expectEqual(Verdict.sensible, classify("Let me think about this for a second."));

    // A weakly decoded real sentence is still delivered: this policy exists to
    // catch known filler, not to second-guess the model on ordinary text.
    try std.testing.expect(!shouldDrop("Let me think about this for a second.", .{
        .average_log_probability = -2.0,
        .minimum_token_probability = 0.01,
    }));
    try std.testing.expect(!shouldDrop("Let me think about this for a second.", null));
}

test "token loop is degenerate even when it is made of ambiguous phrases" {
    // Checked before the phrase lists, so a loop of "okay" cannot be rescued.
    try std.testing.expectEqual(Verdict.degenerate, classify("okay okay okay okay okay"));
    try std.testing.expect(shouldDrop("okay okay okay okay okay", .{
        .average_log_probability = 0.0,
        .minimum_token_probability = 1.0,
    }));
    try std.testing.expectEqual(Verdict.degenerate, classify("yes yes yes yes yes please"));
    try std.testing.expectEqual(Verdict.sensible, classify("yes yes please"));
}

test "trigram loop is degenerate" {
    try std.testing.expectEqual(
        Verdict.degenerate,
        classify("thanks for watching thanks for watching thanks for watching"),
    );
    try std.testing.expectEqual(Verdict.sensible, classify("thanks for watching this short clip"));
}
