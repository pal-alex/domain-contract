defmodule Domain.CompileTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "the compiler checks implementation references and exports across incremental builds", %{
    tmp_dir: dir
  } do
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Fixture.MixProject do
      use Mix.Project

      def project do
        [
          app: :action_fixture,
          version: "0.1.0",
          compilers: [:boundary] ++ Mix.compilers() ++ [:domain_contract],
          elixirc_options: [tracers: [Mix.Tasks.Compile.DomainContract]]
        ]
      end
    end
    """)

    impl = Path.join(dir, "lib/posting.ex")

    posting = """
    defmodule Ledger.Posting do
      use Domain.Action
      def submit(input, context, %{on_success: callback}), do: callback.(input, context)
      def credit(amount, balance), do: amount + balance
    end
    """

    File.write!(impl, posting)

    File.write!(Path.join(dir, "lib/ledger.ex"), """
    defmodule Ledger do
      use Domain
      alias Ledger.Posting
      async_action(:deposit, start: &Posting.submit/3, on_success: &Posting.credit/2)
    end
    """)

    neighbor = Path.join(dir, "lib/neighbor.ex")

    caller = fn extra ->
      File.write!(neighbor, """
      defmodule Ledger.Neighbor do
        use Boundary, deps: [Ledger, Ledger.Posting]
        require Domain
        def handler, do: Domain.fetch_on_success(Ledger, "deposit")
        #{extra}
      end
      """)
    end

    mix = fn args ->
      System.cmd("mix", args,
        cd: dir,
        stderr_to_stdout: true,
        env: [{"ERL_LIBS", Path.join(Mix.Project.build_path(), "lib")}, {"ERL_FLAGS", "+S 2:2"}]
      )
    end

    build = fn ->
      mix.(["compile", "--warnings-as-errors", "--no-prune-code-paths", "--no-deps-check"])
    end

    emitted = fn expression ->
      File.write!(Path.join(dir, "lib/emitter.ex"), """
      defmodule Ledger.Emitter do
        Module.create(Ledger.Emitted, quote(do: def(result(), do: #{expression})),
          file: __ENV__.file, line: __ENV__.line)
      end
      """)
    end

    emitted.(":ok")
    caller.("")
    assert {_, 0} = build.()

    emitted.("Ledger.Posting.credit(1, 2)")
    assert {error, 1} = build.()
    assert error =~ "call to Ledger.Posting.credit/2 from Ledger.Emitted bypasses"
    emitted.(":ok")

    for body <- [
          "def bypass(a, b), do: Ledger.Posting.credit(a, b)",
          "def bypass, do: &Ledger.Posting.credit/2",
          "def bypass(a, b), do: apply(Ledger.Posting, :credit, [a, b])",
          "@cached Ledger.Posting.credit(1, 2)\ndef cached, do: @cached",
          "def bypass(a, b) do\n {:ok, _} = Domain.fetch_on_success(Ledger, \"deposit\")\n Ledger.Posting.credit(a,b)\n end"
        ] do
      caller.(body)
      assert {error, 1} = build.()
      assert error =~ "call to Ledger.Posting.credit/2 from Ledger.Neighbor bypasses"
    end

    assert {_, 1} = build.()
    caller.("def run(a, b), do: Ledger.deposit(a, b)")

    File.write!(
      impl,
      String.replace(
        posting,
        "  def credit",
        "  def after_refresh(a, b), do: {a,b}\n  def credit"
      )
    )

    assert {error, 1} = build.()
    assert error =~ "undeclared public function Ledger.Posting.after_refresh/2"
    # The durable lookup must follow a renamed callback even when its caller did not change.
    ledger = Path.join(dir, "lib/ledger.ex")
    source = File.read!(ledger)
    File.write!(impl, String.replace(posting, "def credit(", "def apply_credit("))
    File.write!(ledger, String.replace(source, "&Posting.credit/2", "&Posting.apply_credit/2"))
    assert {_, 0} = build.()

    assert {_, 0} =
             mix.([
               "run",
               "--no-compile",
               "--no-deps-check",
               "--no-start",
               "-e",
               "{:ok, cb} = Ledger.Neighbor.handler(); 17 = cb.(7, 10)"
             ])

    caller.("")
    File.write!(ledger, "defmodule Ledger do\n use Domain\nend")
    assert {error, 1} = build.()
    assert error =~ "undeclared public function Ledger.Posting."

    File.write!(impl, """
    defmodule Ledger.Posting do
      use Domain.Action
      Code.ensure_compiled!(Ledger)
      def credit(amount, balance), do: {:ok, amount + balance}
    end
    """)

    File.write!(ledger, """
    defmodule Ledger do
      use Boundary
      use DomainContract
      alias Ledger.Posting
      contract do
        version(1)
        responsibility("Owns the typed ledger entry.")
        operation(:credit, action: &Posting.credit/2, input_type: :integer, output_type: :integer)
      end
    end
    """)

    File.write!(neighbor, "defmodule Ledger.Neighbor do
end")
    assert {output, code} = build.()
    assert code == 0, output
    File.write!(neighbor, "defmodule Ledger.Neighbor do
 def bypass, do: Ledger.Posting.credit(1, 2)
end")
    assert {error, 1} = build.()
    assert error =~ "call to Ledger.Posting.credit/2 from Ledger.Neighbor bypasses"
    File.write!(neighbor, "defmodule Ledger.Neighbor do
end")
    File.write!(impl, "defmodule Ledger.Posting do
use Domain.Action
Code.ensure_compiled!(Ledger)
end")
    assert {error, 1} = mix.(["compile", "--no-prune-code-paths", "--no-deps-check"])
    assert error =~ "undefined action target Ledger.Posting.credit/2"
  end
end
