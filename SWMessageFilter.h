#ifndef SW_MESSAGE_FILTER_H
#define SW_MESSAGE_FILTER_H

#include <string.h>

/* Conservative candidate filter for the observed WeChat 8.0.81 XML shape.
 * A match is not proof that an envelope is claimable or that a request is valid.
 */
static inline int sw_message_is_observed_candidate(long long type, const char *content) {
    if (type != 49 || content == NULL) return 0;

    const char *info = strstr(content, "<wcpayinfo>");
    if (info == NULL) return 0;
    const char *info_end = strstr(info, "</wcpayinfo>");
    if (info_end == NULL) return 0;
    const char *native = strstr(info, "<nativeurl>");
    if (native == NULL || native >= info_end) return 0;
    const char *native_end = strstr(native, "</nativeurl>");
    if (native_end == NULL || native_end >= info_end) return 0;
    const char *prefix = strstr(native, "wxpay://c2cbizmessagehandler/hongbao/receivehongbao?");
    return prefix != NULL && prefix < native_end;
}

#endif
