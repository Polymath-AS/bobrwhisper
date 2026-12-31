#include <stdint.h>

#ifdef __APPLE__
#include <mach/mach.h>
#include <mach/task_info.h>

uint64_t whispy_bench_rss_bytes(void) {
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t) &info, &count) == KERN_SUCCESS) {
        return (uint64_t) info.resident_size;
    }
    return 0;
}
#else
#include <sys/resource.h>

uint64_t whispy_bench_rss_bytes(void) {
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) == 0) {
        return (uint64_t) ru.ru_maxrss * 1024ULL;
    }
    return 0;
}
#endif
