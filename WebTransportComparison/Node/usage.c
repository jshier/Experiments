// usage(pid): CPU seconds, instructions, cycles, and the peak footprint of a process, for Node, which can't ask.
#include <libproc.h>
#include <mach/mach_time.h>
#include <node_api.h>
#include <sys/resource.h>

static napi_value usage(napi_env env, napi_callback_info info) {
    size_t count = 1;
    napi_value argument, result, number;
    int32_t pid = 0;
    napi_get_cb_info(env, info, &count, &argument, NULL, NULL);
    napi_get_value_int32(env, argument, &pid);
    struct rusage_info_v4 r = {0};
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    // (A process that's gone has used nothing.)
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&r) != 0) r = (struct rusage_info_v4){0};
    double values[] = {(double)(r.ri_user_time + r.ri_system_time) * base.numer / base.denom / 1e9, r.ri_instructions, r.ri_cycles, r.ri_lifetime_max_phys_footprint};
    napi_create_array_with_length(env, 4, &result);
    for (uint32_t i = 0; i < 4; i++) {
        napi_create_double(env, values[i], &number);
        napi_set_element(env, result, i, number);
    }
    return result;
}

NAPI_MODULE_INIT() {
    napi_value function;
    napi_create_function(env, "usage", NAPI_AUTO_LENGTH, usage, NULL, &function);
    return function;
}
