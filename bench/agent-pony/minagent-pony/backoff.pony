use "random"

primitive Backoff
  """
  R7.3: full-jitter exponential backoff. The base delay doubles per
  attempt (1s, 2s, 4s, ...) and caps at 30s; the actual delay is
  base/2 + rand(0..=base/2), so a fleet of agents that fail together
  does not retry in lockstep. Pure given the caller's generator, so the
  bounds are testable offline; the `Agent` seeds one generator per actor.
  """

  fun base_secs(attempt: USize): U64 =>
    """
    The undithered delay for a retry attempt, in seconds.
    """
    (U64(1) << attempt.min(63).u64()).min(30)

  fun delay_ms(attempt: USize, rand: Rand): U64 =>
    """
    The jittered delay for a retry attempt, in milliseconds: never zero,
    never above the base.
    """
    let half = (base_secs(attempt) * 1000) / 2
    half + rand.int[U64](half + 1)
