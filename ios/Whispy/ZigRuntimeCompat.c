#include <dlfcn.h>
#include <stddef.h>

// Zig 0.16's std.debug.SelfInfo.MachO references
// _dyld_get_image_header_containing_address, which is exported on macOS but
// absent from iPhoneOS and iPhoneSimulator SDKs. Implement it using standard
// POSIX dladdr() so libwhispy.a links cleanly on both iOS device and Simulator.
const void *_dyld_get_image_header_containing_address(const void *address) {
    Dl_info info;
    if (dladdr(address, &info) != 0) {
        return info.dli_fbase;
    }
    return NULL;
}
