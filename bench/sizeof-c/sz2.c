#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
/* packed to exactly one cacheline: enqueued_ns -> u32 ms-since-run-start */
typedef struct {
  uint32_t gen;
  uint8_t  state, lane, attempt, turn;
  uint32_t wq_next, wq_prev, tw_next;
  uint32_t hist_off, hist_len, hist_tokens;
  uint32_t conn, stream_id, cwd_id, rng;
  uint32_t enqueued_ms;
  uint64_t vtime;
  uint64_t deadline_ns;
} agent64_t;
/* hot/cold split: what the scheduler touches every tick */
typedef struct { uint32_t wq_next, wq_prev; uint8_t state, lane, attempt, turn; uint64_t vtime; } hot_t;
int main(void){
  printf("agent64_t  %2zu B   x10000 = %3zu KB\n", sizeof(agent64_t), sizeof(agent64_t)*10000/1024);
  printf("hot_t      %2zu B   x10000 = %3zu KB  (%zu per 64B line)\n",
     sizeof(hot_t), sizeof(hot_t)*10000/1024, 64/sizeof(hot_t));
  return 0;
}
