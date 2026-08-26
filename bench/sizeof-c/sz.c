#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdalign.h>

/* ---- handles: index+generation, never pointers ---- */
typedef struct { uint32_t idx; uint32_t gen; } handle_t;

/* ---- message header in the per-agent history arena ---- */
typedef struct {
  uint32_t len;        /* payload bytes that follow, inline */
  uint32_t tool_id;    /* interned tool_call_id, 0 = none   */
  uint32_t tokens;     /* cached count, avoids re-tokenising */
  uint16_t role;       /* System|User|Assistant|Tool        */
  uint16_t flags;      /* compacted, elided, cache-anchor   */
} msg_hdr_t;

/* ---- the agent control block: everything EXCEPT history ---- */
typedef struct {
  uint32_t gen;             /* ABA guard for handles         */
  uint8_t  state;           /* 8-state machine, see doc      */
  uint8_t  lane;            /* provider lane index           */
  uint8_t  attempt;         /* retry counter                 */
  uint8_t  turn;            /* agent-loop turn counter       */
  uint32_t wq_next;         /* intrusive wait/run list       */
  uint32_t wq_prev;
  uint32_t tw_next;         /* intrusive timer-wheel list    */
  uint32_t hist_off;        /* offset into history arena     */
  uint32_t hist_len;
  uint32_t hist_tokens;
  uint32_t conn;            /* conn-pool index               */
  uint32_t stream_id;       /* HTTP/2 stream on that conn    */
  uint32_t cwd_id;          /* interned workdir path         */
  uint32_t rng;             /* per-agent jitter seed         */
  uint64_t vtime;           /* stride/WFQ virtual time (aging) */
  uint64_t deadline_ns;
  uint64_t enqueued_ns;
} agent_t;

/* ---- provider lane: AIMD controller + parked-agent list ---- */
typedef struct {
  double   rate;            /* AIMD estimate, req/s          */
  double   credit;          /* token bucket = SAFETY CAP     */
  uint64_t last_refill_ns;
  uint64_t cold_until_ns;   /* Retry-After honoured here     */
  uint64_t granted;         /* telemetry                     */
  uint64_t r429_pool;
  uint64_t r429_self;
  uint32_t inflight;
  uint32_t inflight_cap;
  uint32_t wq_head;         /* parked agents, FIFO           */
  uint32_t wq_tail;
  uint32_t deficit;         /* DRR quantum accumulator       */
  uint32_t ok_window;
  uint32_t err_window;
  uint32_t model_id;
} lane_t;

/* ---- Vyukov MPMC ring cell ---- */
typedef struct { uint32_t val; uint32_t seq; } cell_t;

/* ---- connection-pool entry (H2 multiplexed) ---- */
typedef struct {
  int32_t  fd;
  uint32_t lane;
  void    *tls;             /* SSL* — its own allocation     */
  uint8_t *rx; uint32_t rx_len, rx_cap;
  uint8_t *tx; uint32_t tx_len, tx_cap;
  uint32_t streams_open, streams_max;
  uint32_t hpack_ins, hpack_out;
  uint64_t last_used_ns;
} conn_t;

/* ---- verification (go test) worker-pool slot ---- */
typedef struct {
  int32_t  pid;
  uint32_t owner;           /* agent handle idx              */
  uint64_t started_ns;
  int32_t  out_fd;
  uint32_t state;
} verify_slot_t;

#define P(t) printf("%-16s %4zu B   align %2zu\n", #t, sizeof(t), alignof(t))
int main(void){
  P(handle_t); P(msg_hdr_t); P(agent_t); P(lane_t);
  P(cell_t); P(conn_t); P(verify_slot_t);
  printf("\noffsets in agent_t: state=%zu vtime=%zu deadline=%zu\n",
    offsetof(agent_t,state), offsetof(agent_t,vtime), offsetof(agent_t,deadline_ns));
  printf("agent_t x 10000 = %zu KB\n", sizeof(agent_t)*10000/1024);
  printf("cell_t  x 16384 = %zu KB\n", sizeof(cell_t)*16384/1024);
  printf("lane_t  x 64    = %zu B\n",  sizeof(lane_t)*64);
  printf("conn_t  x 128   = %zu B\n",  sizeof(conn_t)*128);
  return 0;
}
