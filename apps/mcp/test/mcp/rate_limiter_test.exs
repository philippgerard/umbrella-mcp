defmodule Mcp.Security.RateLimiterTest do
  use ExUnit.Case, async: true

  alias Mcp.Security.RateLimiter

  # Unique keys per test so the shared (app-started) ETS table doesn't cross-talk.
  defp uniq, do: "ip-#{System.unique_integer([:positive])}"

  describe "hit/4 fixed-window cap" do
    test "allows up to the limit, then rejects with a positive retry-after" do
      key = uniq()
      assert RateLimiter.hit(:test, key, 3, 60_000) == :ok
      assert RateLimiter.hit(:test, key, 3, 60_000) == :ok
      assert RateLimiter.hit(:test, key, 3, 60_000) == :ok
      assert {:error, retry} = RateLimiter.hit(:test, key, 3, 60_000)
      assert retry > 0
    end

    test "different keys have independent windows" do
      a = uniq()
      b = uniq()
      assert RateLimiter.hit(:test, a, 1, 60_000) == :ok
      assert {:error, _} = RateLimiter.hit(:test, a, 1, 60_000)
      # b is untouched
      assert RateLimiter.hit(:test, b, 1, 60_000) == :ok
    end
  end

  describe "lockout" do
    test "is unlocked until the threshold, then locks, then clears on success" do
      key = uniq()
      assert RateLimiter.locked?(:owner_password, key) == :ok

      # below threshold (5): still open
      for _ <- 1..4, do: RateLimiter.record_failure(:owner_password, key)
      assert RateLimiter.locked?(:owner_password, key) == :ok

      # the 5th failure trips the lockout
      RateLimiter.record_failure(:owner_password, key)
      assert {:locked, secs} = RateLimiter.locked?(:owner_password, key)
      assert secs > 0

      # a successful login clears it
      RateLimiter.clear(:owner_password, key)
      assert RateLimiter.locked?(:owner_password, key) == :ok
    end
  end

  describe "global tarpit (IP-rotation defense)" do
    test "stays 0 up to the threshold, escalates with the aggregate streak, then caps" do
      # A dedicated bucket so the per-bucket global counter is deterministic even
      # though other tests share the app-started ETS table.
      bucket = :test_global_tarpit
      assert RateLimiter.global_delay_ms(bucket) == 0

      # 20 failures from DIFFERENT IPs (simulating rotation past the per-IP lock):
      # still calm at the threshold.
      for _ <- 1..20, do: RateLimiter.record_failure(bucket, uniq())
      assert RateLimiter.global_delay_ms(bucket) == 0

      # past the threshold the delay grows with each further failure...
      RateLimiter.record_failure(bucket, uniq())
      d21 = RateLimiter.global_delay_ms(bucket)
      assert d21 > 0

      RateLimiter.record_failure(bucket, uniq())
      assert RateLimiter.global_delay_ms(bucket) > d21

      # ...and is capped no matter how many more land.
      for _ <- 1..100, do: RateLimiter.record_failure(bucket, uniq())
      assert RateLimiter.global_delay_ms(bucket) == 3_000

      # tarpit/1 never actually sleeps in test (flag off), but is always safe.
      assert RateLimiter.tarpit(bucket) == :ok
    end
  end

  describe "global hard lock (distributed brute-force ceiling)" do
    test "locks the whole bucket once aggregate failures cross the ceiling, regardless of key" do
      # A dedicated bucket so this doesn't collide with the app-started table.
      bucket = :test_global_lock

      # A fresh key is open before the ceiling.
      assert RateLimiter.locked?(bucket, uniq()) == :ok

      # @global_lock_threshold (50) failures from DIFFERENT IPs — i.e. an attacker
      # rotating the key past the per-IP lockout — trip a hard lock that applies to
      # EVERY key, including ones that never failed.
      for _ <- 1..50, do: RateLimiter.record_failure(bucket, uniq())

      assert {:locked, secs} = RateLimiter.locked?(bucket, uniq())
      assert secs > 0
    end
  end
end
