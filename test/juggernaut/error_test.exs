defmodule Juggernaut.ErrorTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error

  test "builds each error type with a message and details" do
    assert %Error{type: :usage, message: "bad", details: %{flag: "--x"}} =
             Error.usage("bad", %{flag: "--x"})

    assert %Error{type: :config, message: "bad", details: %{}} = Error.config("bad")

    assert %Error{type: :infrastructure, message: "down", details: %{}} =
             Error.infrastructure("down")
  end

  # HOL-177: the hint a flaky baseline or a failed control gives with more than one worker.
  test "shared_files_hint/0 names the cause and both ways out" do
    assert Error.shared_files_hint() ==
             "with more than one worker, tests that write the same files (such as " <>
               "@tag :tmp_dir tests, whose tmp/ every worker shares) can fail each other: " <>
               "run with --workers 1, or give each partition its own directory " <>
               "(MIX_TEST_PARTITION; see \"Tests that write files\" in the configuration guide)"
  end

  test "is an exception whose message is its message" do
    error = Error.config("invalid")
    assert Exception.message(error) == "invalid"
    assert_raise Error, "invalid", fn -> raise error end
  end

  test "to_map/1 gives the agent error object with string keys" do
    map = Error.to_map(Error.config("nope", %{file: ".juggernaut.exs"}))

    assert map == %{
             "type" => "config",
             "message" => "nope",
             "category" => "config",
             "retry" => false,
             "file" => ".juggernaut.exs"
           }
  end

  describe "category and retry" do
    test "a usage or configuration error is its own category, and a retry cannot help" do
      assert %Error{category: "usage", retry: false} = Error.usage("bad")
      assert %Error{category: "config", retry: false} = Error.config("bad")
    end

    test "an infrastructure error takes them from its details, out of the details" do
      error = Error.infrastructure("held", %{category: "lock", retry: true, lock: "p"})
      assert %Error{category: "lock", retry: true, details: %{lock: "p"}} = error
    end

    test "an infrastructure error with no category is internal, and a retry cannot help" do
      assert %Error{category: "internal", retry: false} = Error.infrastructure("boom")
    end

    test "a database out of connections is category database, which a retry can help" do
      for text <- [
            "FATAL 53300 (too_many_connections) sorry, too many clients already",
            "remaining connection slots are reserved for non-replication superuser connections",
            "too many connections for role \"postgres\""
          ] do
        details = %{category: "pool", retry: false}

        assert %Error{category: "database", retry: true} =
                 Error.infrastructure("worker 1 failed to boot (app): " <> text, details)

        assert %Error{category: "database", retry: true} =
                 Error.infrastructure("worker 1 failed to boot", Map.put(details, :output, text))
      end

      assert %Error{category: "pool"} =
               Error.infrastructure("worker 1 failed to boot", %{category: "pool", retry: false})
    end

    test "the category of a mutant's harness-error reason" do
      assert Error.reason_category("no worker left to run it") == {"pool", true}

      assert Error.reason_category("worker 2 failed to boot (peer): the peer did not start") ==
               {"pool", true}

      assert Error.reason_category("test fails without the mutant: test/a_test.exs:3 (x)") ==
               {"control", false}

      assert Error.reason_category("the tests fail without the mutant: boom") ==
               {"control", false}

      assert Error.reason_category("the boot lane's control failed: boom") == {"control", false}

      # The pool and sandbox reasons are the harness's own, so they count only at the start:
      # a failing control that quotes them is still a failing control.
      assert Error.reason_category("test fails without the mutant: no worker left to run it") ==
               {"control", false}

      assert Error.reason_category("test fails without the mutant: the sandbox lost 2 files") ==
               {"control", false}

      # A signal with no name is still a signal.
      assert Error.reason_category(
               "the tests fail without the mutant: the control's worker died by signal 40: x"
             ) == {"control", true}

      # A control whose worker was killed by a signal (the OOM killer, CI, pkill): a retry
      # can help, as with a worker lost at boot or in the probe.
      assert Error.reason_category(
               "test fails without the mutant: the job's tests; the control's worker died " <>
                 "by SIGKILL: {{:exit_status, 137}, ...}"
             ) == {"control", true}

      assert Error.reason_category(
               "the boot lane's control failed: the tests fail without the mutant: the " <>
                 "worker died by SIGTERM: {:exit_status, 143}"
             ) == {"control", true}

      assert Error.reason_category("x (too_many_connections) y") == {"database", true}

      assert Error.reason_category("selected 2 tests, ExUnit reported 1") ==
               {"harness_error", false}

      assert Error.reason_category(nil) == {"harness_error", false}
    end
  end
end
