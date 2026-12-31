const std = @import("std");
const Config = @import("Config.zig");
const WhispyXCFramework = @import("WhispyXCFramework.zig");

pub const WhispyXcodebuild = @This();

pub const Target = enum { macos, ios };

step: *std.Build.Step,

const VAD_MODEL_URL = "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin";
const VAD_MODEL_PATH = "resources/silero-v6.2.0.bin";

pub fn init(
    b: *std.Build,
    config: *const Config,
    xcframework: *const WhispyXCFramework,
    target: Target,
) WhispyXcodebuild {
    const configuration = config.xcodebuildConfiguration();
    const team_id = if (config.xcode_sign) config.requireAppleTeamId() else config.apple_team_id;
    const development_team_arg = if (team_id) |apple_team_id| b.fmt("DEVELOPMENT_TEAM={s}", .{apple_team_id}) else null;
    const code_sign_identity_arg = if (config.code_sign_identity) |identity| b.fmt("CODE_SIGN_IDENTITY={s}", .{identity}) else null;

    const xcodebuild = switch (target) {
        .macos => if (team_id != null)
            if (config.code_sign_identity != null)
                b.addSystemCommand(&.{
                    "xcodebuild",
                    "-project",
                    "macos/Whispy.xcodeproj",
                    "-scheme",
                    "Whispy",
                    "-configuration",
                    configuration,
                    development_team_arg.?,
                    code_sign_identity_arg.?,
                    "build",
                    "ARCHS=arm64",
                })
            else
                b.addSystemCommand(&.{
                    "xcodebuild",
                    "-project",
                    "macos/Whispy.xcodeproj",
                    "-scheme",
                    "Whispy",
                    "-configuration",
                    configuration,
                    development_team_arg.?,
                    "build",
                    "ARCHS=arm64",
                })
        else
            // Ad-hoc self-signing for local dev (no Apple Developer Team).
            // Keeps a stable signature so TCC permissions (microphone) persist
            // across rebuilds, while not requiring a paid signing identity.
            b.addSystemCommand(&.{
                "xcodebuild",
                "-project",
                "macos/Whispy.xcodeproj",
                "-scheme",
                "Whispy",
                "-configuration",
                configuration,
                "CODE_SIGN_STYLE=Manual",
                "CODE_SIGN_IDENTITY=-",
                "CODE_SIGNING_REQUIRED=YES",
                "CODE_SIGNING_ALLOWED=YES",
                "DEVELOPMENT_TEAM=",
                "build",
                "ARCHS=arm64",
            }),
        .ios => if (config.xcode_sign)
            if (config.code_sign_identity != null)
                b.addSystemCommand(&.{
                    "xcodebuild",
                    "-project",
                    "ios/Whispy.xcodeproj",
                    "-scheme",
                    "Whispy",
                    "-configuration",
                    configuration,
                    "-sdk",
                    "iphoneos",
                    development_team_arg.?,
                    code_sign_identity_arg.?,
                    "build",
                })
            else
                b.addSystemCommand(&.{
                    "xcodebuild",
                    "-project",
                    "ios/Whispy.xcodeproj",
                    "-scheme",
                    "Whispy",
                    "-configuration",
                    configuration,
                    "-sdk",
                    "iphoneos",
                    development_team_arg.?,
                    "build",
                })
        else
            b.addSystemCommand(&.{
                "xcodebuild",
                "-project",
                "ios/Whispy.xcodeproj",
                "-scheme",
                "Whispy",
                "-configuration",
                configuration,
                "-sdk",
                "iphoneos",
                "CODE_SIGN_IDENTITY=-",
                "CODE_SIGNING_REQUIRED=NO",
                "CODE_SIGNING_ALLOWED=NO",
                "build",
            }),
    };

    xcodebuild.step.dependOn(xcframework.step);

    const vad_download = b.addSystemCommand(&.{
        "sh",
        "-c",
        "mkdir -p resources && [ -f " ++ VAD_MODEL_PATH ++ " ] || curl -fsSL -o " ++ VAD_MODEL_PATH ++ " " ++ VAD_MODEL_URL,
    });
    xcodebuild.step.dependOn(&vad_download.step);

    return .{ .step = &xcodebuild.step };
}

pub fn addRunStep(b: *std.Build, xcodebuild: *const WhispyXcodebuild) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\APP_PATH=$(find ~/Library/Developer/Xcode/DerivedData -name "Whispy.app" -path "*/Debug/*" -not -path "*/Index.noindex/*" 2>/dev/null | head -1)
        \\if [ -z "$APP_PATH" ]; then
        \\    echo "Error: Whispy.app not found in DerivedData"
        \\    exit 1
        \\fi
        \\exec "$APP_PATH/Contents/MacOS/Whispy"
        ,
    });
    run.step.dependOn(xcodebuild.step);
    return run;
}
