pub const Models = opaque {};
pub const Session = opaque {};
pub const File = opaque {};

pub extern fn whispy_tinyasr_version() u32;
pub extern fn whispy_tinyasr_load_file(
    asr_path: [*:0]const u8,
    vad_path: [*:0]const u8,
    err: ?[*]u8,
    err_len: usize,
) ?*Models;
pub extern fn whispy_tinyasr_set_para_file(
    m: *Models,
    para_path: ?[*:0]const u8,
    err: ?[*]u8,
    err_len: usize,
) c_int;
pub extern fn whispy_tinyasr_free(m: *Models) void;
pub extern fn whispy_tinyasr_chunk_ms(m: *const Models) u32;
pub extern fn whispy_tinyasr_lang_count(m: *const Models) u32;
pub extern fn whispy_tinyasr_lang(m: *const Models, index: u32) ?[*:0]const u8;
pub extern fn whispy_tinyasr_configure_parallelism(m: *Models, requested_threads: u32) u32;

pub extern fn whispy_tinyasr_session_new(
    m: *const Models,
    lang: [*:0]const u8,
    beam: u32,
    low_cpu: c_int,
    err: ?[*]u8,
    err_len: usize,
) ?*Session;
pub extern fn whispy_tinyasr_session_set_context(
    s: *Session,
    title: ?[*:0]const u8,
    description: ?[*:0]const u8,
    caption: ?[*:0]const u8,
    score: f32,
) void;
pub extern fn whispy_tinyasr_session_set_context_phrases(
    s: *Session,
    phrases: ?[*]const ?[*:0]const u8,
    phrase_count: usize,
    score: f32,
) void;
pub extern fn whispy_tinyasr_session_set_vad(s: *Session, vad_on: f32, vad_off: f32) void;
pub extern fn whispy_tinyasr_session_push(s: *Session, pcm: [*]const f32, n: usize) ?[*:0]const u8;
pub extern fn whispy_tinyasr_session_finish(s: *Session) ?[*:0]const u8;
pub extern fn whispy_tinyasr_session_lang(s: *const Session) ?[*:0]const u8;
pub extern fn whispy_tinyasr_session_free(s: *Session) void;

pub extern fn whispy_tinyasr_file_new(
    m: *const Models,
    lang: [*:0]const u8,
    beam: u32,
    err: ?[*]u8,
    err_len: usize,
) ?*File;
pub extern fn whispy_tinyasr_file_set_context(
    f: *File,
    title: ?[*:0]const u8,
    description: ?[*:0]const u8,
    caption: ?[*:0]const u8,
    score: f32,
) void;
pub extern fn whispy_tinyasr_file_set_context_phrases(
    f: *File,
    phrases: ?[*]const ?[*:0]const u8,
    phrase_count: usize,
    score: f32,
) void;
pub extern fn whispy_tinyasr_file_set_vad(f: *File, vad_on: f32, vad_off: f32) void;
pub extern fn whispy_tinyasr_file_push(f: *File, pcm: [*]const f32, n: usize) void;
pub extern fn whispy_tinyasr_file_finish(f: *File) void;
pub extern fn whispy_tinyasr_file_next(f: *File) ?[*:0]const u8;
pub extern fn whispy_tinyasr_file_lang(f: *const File) ?[*:0]const u8;
pub extern fn whispy_tinyasr_file_progress(f: *const File) f32;
pub extern fn whispy_tinyasr_file_position(f: *const File) f32;
pub extern fn whispy_tinyasr_file_free(f: *File) void;
