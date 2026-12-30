// Fixed-target quick launch from the paired screenshot session
// (Vendor/skydive-ios/Patches/quick-launch.rs). Targets are hardcoded
// in Rust: 1=Douyin, 2=X, 3=Xiaohongshu. No bundle id crosses this API.
#include <stdbool.h>
#include <stdint.h>
uint64_t skydive_launch_begin(uint32_t target);
int32_t skydive_launch_poll(uint64_t request, bool clear);
bool skydive_launch_available(void);
int32_t skydive_launch_ms(uint64_t request, bool service);
