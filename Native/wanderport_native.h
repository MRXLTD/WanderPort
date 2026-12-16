// WanderPort signing refresh (Native/src/lib.rs).
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef bool (*WpCodeCallback)(void *ctx, bool sms, const char *last_error, char *buf, size_t buf_len);

int32_t wp_fetch_profile(const char *apple_id, const char *password, const char *bundle_id,
                         const char *app_name, const char *storage_dir,
                         WpCodeCallback code_cb, void *ctx,
                         uint8_t **out_profile, size_t *out_len, double *out_expires,
                         char **out_error);
void wp_free_bytes(uint8_t *p, size_t len);
void wp_free_string(char *p);
