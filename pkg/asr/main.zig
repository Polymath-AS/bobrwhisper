pub const types = @import("types.zig");
pub const ModelRuntime = types.ModelRuntime;
pub const ModelCapability = types.ModelCapability;
pub const ModelCapabilities = types.ModelCapabilities;
pub const ModelDescriptor = types.ModelDescriptor;
pub const capabilityBit = types.capabilityBit;

pub const ModelRegistry = @import("ModelRegistry.zig");
const runtime_adapter = @import("RuntimeAdapter.zig");
pub const RuntimeAdapter = runtime_adapter.RuntimeAdapter;
pub const RuntimeLoadConfig = runtime_adapter.LoadConfig;
pub const WhisperCppAdapter = @import("WhisperCppAdapter.zig");
pub const TinyAsrAdapter = @import("TinyAsrAdapter.zig");
/// Owned, runtime-neutral recognition evidence. Produced by an adapter's
/// `transcribeDetailed`; independent of the decoder context it came from.
pub const Recognition = @import("Recognition.zig");

test {
    _ = Recognition;
    _ = WhisperCppAdapter;
    _ = TinyAsrAdapter;
    _ = ModelRegistry;
}
