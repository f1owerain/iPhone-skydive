// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
#include <stdint.h>
uint64_t SkyProxyStart(const void *node, int32_t size, int32_t port, const char *secret, int32_t flags, const void *rules, int32_t count);
void SkyProxyStop(uint64_t id);
void SkyProxyPathChanged(uint64_t id);
void SkyProxyInput(uint64_t id, const void *data, int32_t size);
int32_t SkyProxyRead(uint64_t id, void *data, int32_t size);
