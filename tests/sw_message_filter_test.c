#include <assert.h>
#include <stdio.h>
#include "../SWMessageFilter.h"

int main(void) {
    const char *sample = "sender:\n<msg><appmsg><type><![CDATA[2001]]></type>"
        "<wcpayinfo><nativeurl><![CDATA[wxpay://c2cbizmessagehandler/"
        "hongbao/receivehongbao?msgtype=1&channelid=1&sendid=example]]>"
        "</nativeurl><paymsgid><![CDATA[example]]></paymsgid></wcpayinfo>"
        "</appmsg></msg>";
    const char *receipt = "<img src=\"SystemMessages_HongbaoIcon.png\"/> "
        "you received <link href=\"weixin://weixinhongbao/opendetail?sendid=example\">";
    assert(sw_message_is_observed_candidate(49, sample) == 1);
    assert(sw_message_is_observed_candidate(10000, receipt) == 0);
    assert(sw_message_is_observed_candidate(10000, sample) == 0);
    assert(sw_message_is_observed_candidate(1, "红包") == 0);
    assert(sw_message_is_observed_candidate(49, "红包") == 0);
    assert(sw_message_is_observed_candidate(49, NULL) == 0);
    assert(sw_message_is_observed_candidate(49, "") == 0);
    assert(sw_message_is_observed_candidate(49,
        "<wcpayinfo><nativeurl>wxpay://c2cbizmessagehandler/hongbao/receivehongbao?x</nativeurl>") == 0);
    assert(sw_message_is_observed_candidate(49,
        "<wcpayinfo><nativeurl>https://example.invalid/</nativeurl></wcpayinfo>"
        "wxpay://c2cbizmessagehandler/hongbao/receivehongbao?x") == 0);
    assert(sw_message_is_observed_candidate(49,
        "<wcpayinfo></wcpayinfo><nativeurl>wxpay://c2cbizmessagehandler/hongbao/receivehongbao?x</nativeurl>") == 0);
    puts("sw_message_filter: 10 cases passed");
    return 0;
}
