#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include "../SWTransaction.h"

#define BEGIN(s,id,t) sw_tx_begin((s),(id),sizeof(id),(t),10)
#define CALLBACK(s,id,g,t,p,ok) sw_tx_callback((s),(id),sizeof(id),(g),(t),10,(p),(ok))

int main(void) {
    const unsigned char a[] = {'a',0,'x'}, b[] = {'b',0,'x'}, missing[] = {'z'};
    SWTxState s = sw_tx_init(), original;
    SWTxResult r;
    uint64_t ga, gb, retry;
    unsigned i;

    r = BEGIN(s,a,0); assert(r.status == SW_TX_OK); ga = r.generation; s = r.state;
    r = BEGIN(s,b,1); assert(r.status == SW_TX_OK); gb = r.generation; s = r.state;
    r = BEGIN(s,a,2); assert(r.status == SW_TX_DUPLICATE); s = r.state;
    r = CALLBACK(s,missing,ga,2,SW_TX_QUERYING,1); assert(r.status == SW_TX_IGNORED); s = r.state;
    /* Reverse-order replies preserve their own identities. */
    r = CALLBACK(s,b,gb,3,SW_TX_QUERYING,1); assert(r.status == SW_TX_OK); s = r.state;
    r = CALLBACK(s,b,gb,3,SW_TX_QUERYING,1); assert(r.status == SW_TX_IGNORED); s = r.state;
    r = CALLBACK(s,a,ga,4,SW_TX_QUERYING,1); assert(r.status == SW_TX_OK); s = r.state;
    r = CALLBACK(s,a,ga,5,SW_TX_CLAIMING,0); assert(r.status == SW_TX_OK); s = r.state;
    r = BEGIN(s,a,5); assert(r.status == SW_TX_OK); retry = r.generation; s = r.state;
    assert(retry != ga);
    r = CALLBACK(s,a,ga,5,SW_TX_QUERYING,1); assert(r.status == SW_TX_IGNORED); s = r.state;
    r = CALLBACK(s,a,retry,5,SW_TX_QUERYING,0); assert(r.status == SW_TX_OK); s = r.state;
    r = BEGIN(s,a,6); assert(r.status == SW_TX_OK); retry = r.generation; s = r.state;
    r = CALLBACK(s,a,retry,6,SW_TX_QUERYING,1); assert(r.status == SW_TX_OK); s = r.state;
    r = CALLBACK(s,a,retry,7,SW_TX_CLAIMING,1); assert(r.status == SW_TX_OK); s = r.state;
    r = CALLBACK(s,a,retry,7,SW_TX_CLAIMING,1); assert(r.status == SW_TX_IGNORED); s = r.state;
    /* Claim phase expires at 3+10, query phase at its own boundary. */
    r = CALLBACK(s,b,gb,13,SW_TX_CLAIMING,1); assert(r.status == SW_TX_IGNORED); s = r.state;
    r = BEGIN(s,a,14); assert(r.status == SW_TX_OK); retry = r.generation; s = r.state;
    r = CALLBACK(s,a,retry,24,SW_TX_QUERYING,1); assert(r.status == SW_TX_IGNORED); s = r.state;
    r = BEGIN(s,a,24); assert(r.status == SW_TX_OK); s = r.state;
    original = s;
    r = BEGIN(s,b,23); assert(r.status == SW_TX_TIME_REVERSED);
    assert(memcmp(&r.state,&original,sizeof(s)) == 0);
    r = sw_tx_begin(s,NULL,1,24,10); assert(r.status == SW_TX_INVALID);
    r = sw_tx_begin(s,b,sizeof(b),24,0); assert(r.status == SW_TX_INVALID);

    s = sw_tx_init();
    for (i = 0; i < SW_TX_CAPACITY; ++i) {
        unsigned char id = (unsigned char)i;
        r = sw_tx_begin(s,&id,1,0,10); assert(r.status == SW_TX_OK); s = r.state;
    }
    { unsigned char id = 100;
      r = sw_tx_begin(s,&id,1,9,10); assert(r.status == SW_TX_FULL); s = r.state;
      r = sw_tx_begin(s,&id,1,10,10); assert(r.status == SW_TX_OK); }
    s = sw_tx_init(); s.last_generation = UINT64_MAX;
    r = BEGIN(s,a,0); assert(r.status == SW_TX_GENERATION_EXHAUSTED);
    puts("sw_transaction: all cases passed");
    return 0;
}
