// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#import "SkydiveAudio.h"
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

char *SkyProfiles(const void *bytes, int32_t count);
int32_t SkyCheckBegin(uint64_t job);
void SkyCheckCancel(uint64_t job);
char *SkyCheckRun(uint64_t job, const void *bytes, int32_t count);

// Served by the current paired screenshot loop.
uint64_t skydive_apps_begin(void);
size_t skydive_apps_read(uint64_t request, uint8_t *destination, size_t capacity);
uint64_t skydive_launch_begin(uint32_t target);
uint64_t skydive_launch_begin_named(const uint8_t *name, size_t length);
int32_t skydive_launch_poll(uint64_t request, bool clear);
bool skydive_launch_available(void);
int32_t skydive_launch_ms(uint64_t request, bool service);
void skydive_watch_launch(uint64_t request, void (*callback)(uint64_t));
bool skydive_track_key(uint64_t request, void (*callback)(uint64_t, bool));
void skydive_cancel_key(uint64_t request);
uint64_t skyphone_stage_text(const uint8_t *bytes, size_t length);

// Authenticated phone transport only. 0 identify, 1 suspend services,
// 2 check suspension, 3 reopen services on the same transport.
uint64_t skyphone_cellular_link(uint64_t token, uint32_t operation);
