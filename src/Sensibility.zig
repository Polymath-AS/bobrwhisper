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
    // Whisper frequently emits standalone "So." over cafe/ambient noise even at
    // high token confidence (logP=-0.14, minP=0.87). Nobody dictates the
    // isolated single word "so", while real sentences starting with "So ..."
    // remain `.sensible`.
    "so",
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

/// Which ASR engine family produced the transcript.
///
/// Whisper (encoder-decoder) routinely hallucinates short English filler
/// phrases ("you", "thank you", "okay", "bye") over silence and mic hum, so
/// ambiguous phrases require decoder confidence evidence to survive.
///
/// Streaming RNN-T / Zipformer transducers (such as TinyASR) do not emit
/// Whisper-style silence-caption hallucinations and do not expose Whisper log
/// probabilities; rejecting ambiguous phrases when confidence is null would
/// falsely drop real Jarvis commands like "okay", "thank you", and "bye".
pub const EngineKind = enum {
    whisper,
    transducer,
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
/// Calibrated on ggml-large-v3-turbo against both macOS TTS voices and recorded
/// human AirPods Max audio (~/.whispy/snippets/) versus digital silence and
/// 60 Hz hum. Spoken short utterances clear -0.50; silence/hum hallucinations
/// cluster below -0.53 (worst hum "Thank you." at -0.538 with min_token 0.206).
/// Paired with `min_token_probability` (0.45), this recovers real human
/// Bluetooth/whispered "okay"/"thank you"/"bye" while still rejecting hum and
/// silence hallucinations.
pub const min_average_log_probability: f32 = -0.50;

/// Weakest single token an ambiguous phrase may contain. Required *in addition*
/// to the mean, so one very unsure token disqualifies a phrase that averages
/// out well. Hum/silence hallucinations top out at ~0.342; real spoken short
/// commands stay above 0.45 even over Bluetooth compression.
pub const min_token_probability: f32 = 0.45;

/// Sort a transcript by what its text alone establishes. Pure; no allocation.
pub fn classify(text: []const u8) Verdict {
    // Check stage-direction wrappers (*...*, [...], (...), ♪...♪) before
    // `trimAndCanonicalize` strips delimiters, so Whisper non-speech captions
    // like "*sad music*", "*Bird noise*", or "[BLANK_AUDIO]" are always caught.
    if (isWrappedStageDirection(text)) return .caption_artifact;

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

/// True when the entire trimmed transcript consists solely of one or more
/// wrapped non-speech stage-direction / music blocks (`*...*`, `[...]`,
/// `(...)`, `♪...♪`, `♫...♫`). Normal dictation containing mid-sentence
/// delimiters (e.g. `"use pointer *p here"`, `"call foo(x)"`, `"(note) open settings"`)
/// returns false so legitimate speech and code prompts are never dropped.
fn isWrappedStageDirection(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 3) return false;

    const music_eighth = "\xe2\x99\xaa"; // ♪
    const music_beamed = "\xe2\x99\xab"; // ♫

    var pos: usize = 0;
    var block_count: usize = 0;
    while (pos < trimmed.len) {
        while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) : (pos += 1) {}
        if (pos >= trimmed.len) break;

        if (trimmed[pos] == '*' or trimmed[pos] == '[' or trimmed[pos] == '(') {
            const close_ch: u8 = switch (trimmed[pos]) {
                '*' => '*',
                '[' => ']',
                '(' => ')',
                else => unreachable,
            };
            const close_idx = std.mem.indexOfScalarPos(u8, trimmed, pos + 1, close_ch) orelse return false;
            const inner = std.mem.trim(u8, trimmed[pos + 1 .. close_idx], " \t\r\n");
            if (inner.len == 0) return false;
            pos = close_idx + 1;
            // Allow a single trailing sentence punctuation mark attached to a
            // stage direction like "*sighs*." or "[Music].".
            if (pos < trimmed.len and (trimmed[pos] == '.' or trimmed[pos] == '!')) {
                pos += 1;
            }
            block_count += 1;
        } else if (std.mem.startsWith(u8, trimmed[pos..], music_eighth)) {
            const close_idx = std.mem.indexOfPos(u8, trimmed, pos + music_eighth.len, music_eighth) orelse return false;
            const inner = std.mem.trim(u8, trimmed[pos + music_eighth.len .. close_idx], " \t\r\n");
            if (inner.len == 0) return false;
            pos = close_idx + music_eighth.len;
            block_count += 1;
        } else if (std.mem.startsWith(u8, trimmed[pos..], music_beamed)) {
            const close_idx = std.mem.indexOfPos(u8, trimmed, pos + music_beamed.len, music_beamed) orelse return false;
            const inner = std.mem.trim(u8, trimmed[pos + music_beamed.len .. close_idx], " \t\r\n");
            if (inner.len == 0) return false;
            pos = close_idx + music_beamed.len;
            block_count += 1;
        } else {
            // Unwrapped text outside a stage-direction block -> normal speech.
            return false;
        }
    }
    return block_count > 0;
}

/// Whether to drop a transcript instead of delivering it (Whisper default).
///
/// `confidence` is the decoder's evidence for this exact text, or null when
/// there is none covering the whole of it. Null reproduces the text-only
/// verdict, so a caller that cannot supply evidence keeps the old behaviour.
pub fn shouldDrop(text: []const u8, confidence: ?Confidence) bool {
    return shouldDropForEngine(text, confidence, .whisper);
}

/// Engine-aware drop policy. Degenerate loops and captioned-video artifacts are
/// always dropped regardless of engine. Ambiguous short phrases ("okay",
/// "thank you", "bye") require confidence evidence for Whisper, while
/// streaming transducers (TinyASR / Zipformer) keep them so short Jarvis
/// utterances are never lost when Whisper-scale logprobs are absent.
pub fn shouldDropForEngine(text: []const u8, confidence: ?Confidence, engine: EngineKind) bool {
    return switch (classify(text)) {
        .sensible => false,
        .degenerate, .caption_artifact => true,
        .ambiguous_phrase => switch (engine) {
            .whisper => !spokenConfidently(confidence),
            .transducer => false,
        },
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

test "short Jarvis commands are never dropped on either engine" {
    const commands = [_][]const u8{
        "yes",
        "no",
        "stop",
        "cancel",
        "pause",
        "yes please",
        "no thanks",
        "open settings",
        "stop recording",
        "what time is it",
        "who is calling me",
    };
    for (commands) |cmd| {
        try std.testing.expectEqual(Verdict.sensible, classify(cmd));
        try std.testing.expect(!shouldDropForEngine(cmd, null, .whisper));
        try std.testing.expect(!shouldDropForEngine(cmd, null, .transducer));
    }
}

test "transducer engine keeps ambiguous short phrases without Whisper logprobs" {
    const phrases = [_][]const u8{ "Okay.", "Thank you.", "Bye." };
    for (phrases) |phrase| {
        // Whisper without confidence drops ambiguous silence-fillers.
        try std.testing.expect(shouldDropForEngine(phrase, null, .whisper));
        // RNN-T / Zipformer engines (TinyASR) keep them.
        try std.testing.expect(!shouldDropForEngine(phrase, null, .transducer));
    }
    // Transducer still drops degenerate loops and caption artifacts.
    try std.testing.expect(shouldDropForEngine("Thanks for watching!", null, .transducer));
    try std.testing.expect(shouldDropForEngine("okay okay okay okay okay", null, .transducer));
    try std.testing.expect(shouldDropForEngine("   ", null, .transducer));
}

test "wrapped stage-direction captions are dropped regardless of confidence" {
    const artifacts = [_][]const u8{
        "*sad music*",
        "*Bird noise*",
        "*Continues to make a difference*",
        "*sighs*.",
        "[BLANK_AUDIO]",
        "[Music] [Applause]",
        "(upbeat music)",
        "(footsteps)",
        "\xe2\x99\xaa La la la \xe2\x99\xaa",
        "\xe2\x99\xab Instrumental \xe2\x99\xab",
    };
    const high_conf: Confidence = .{
        .average_log_probability = -0.05,
        .minimum_token_probability = 0.95,
    };
    for (artifacts) |text| {
        try std.testing.expectEqual(Verdict.caption_artifact, classify(text));
        try std.testing.expect(shouldDropForEngine(text, high_conf, .whisper));
        try std.testing.expect(shouldDropForEngine(text, null, .transducer));
    }
}

test "mid-sentence asterisks, brackets, and parentheses are never falsely dropped" {
    const legitimate = [_][]const u8{
        "use pointer *p here",
        "call foo(x)",
        "array[0] equals one",
        "(note) please open settings",
        "*a* and *b*",
        "multiply 2 * 3 * 4",
        "check (bar) in src/App.zig",
    };
    for (legitimate) |text| {
        try std.testing.expectEqual(Verdict.sensible, classify(text));
        try std.testing.expect(!shouldDropForEngine(text, null, .whisper));
        try std.testing.expect(!shouldDropForEngine(text, null, .transducer));
    }
}

test "standalone 'so' pure-noise leak is dropped even at high confidence while real sentences survive" {
    const cafe_leak_conf: Confidence = .{
        .average_log_probability = -0.14,
        .minimum_token_probability = 0.87,
    };
    try std.testing.expectEqual(Verdict.caption_artifact, classify("So."));
    try std.testing.expect(shouldDrop("So.", cafe_leak_conf));
    try std.testing.expect(shouldDrop("so", cafe_leak_conf));
    try std.testing.expect(shouldDropForEngine("So.", cafe_leak_conf, .whisper));

    // Real utterances containing "so" remain sensible.
    const real = [_][]const u8{
        "So let's get started.",
        "So what do you think?",
        "That is so helpful.",
        "So far so good.",
    };
    for (real) |text| {
        try std.testing.expectEqual(Verdict.sensible, classify(text));
        try std.testing.expect(!shouldDrop(text, cafe_leak_conf));
        try std.testing.expect(!shouldDropForEngine(text, null, .transducer));
    }
}
