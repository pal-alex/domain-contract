defmodule DomainContract.CompileTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
    project(dir, :action_fixture)
    :ok
  end

  test "a local action must be implemented and cannot expose unrelated functions", %{tmp_dir: dir} do
    source = Path.join(dir, "lib/ledger.ex")

    write = fn definition ->
      File.write!(source, """
      defmodule Ledger do
        use Boundary
      end

      defmodule Ledger.Account do
        use DomainContract, boundary: :inherit
        contract do
          action :balance, &balance/1
        end
        #{definition}
      end
      """)
    end

    write.("def balance(amount), do: amount")
    assert {_, 0} = build(dir)
    write.("def balance(amount), do: amount\n  def bypass, do: :ok")
    assert {error, 1} = build(dir)
    assert error =~ "declare Ledger.Account.bypass/0"
    write.("defp balance(amount), do: amount")
    assert {error, 1} = build(dir)
    assert error =~ "missing local action Ledger.Account.balance/1"
  end

  test "the compiler checks implementation references and exports across incremental builds", %{
    tmp_dir: dir
  } do
    impl = Path.join(dir, "lib/posting.ex")

    posting = """
    defmodule Ledger.Posting do
      use DomainContract.Action
      def credit(amount, balance), do: amount + balance
    end
    """

    File.write!(impl, posting)

    File.write!(Path.join(dir, "lib/ledger.ex"), """
    defmodule Ledger do
      use DomainContract
      alias Ledger.Posting
      action(:deposit, &Posting.credit/2)
    end
    """)

    neighbor = Path.join(dir, "lib/neighbor.ex")

    caller = fn extra ->
      File.write!(neighbor, """
      defmodule Ledger.Neighbor do
        use Boundary, deps: [Ledger, Ledger.Posting]
        #{extra}
      end
      """)
    end

    caller.("")
    assert {_, 0} = build(dir)

    for body <- [
          "def bypass(a, b), do: Ledger.Posting.credit(a, b)",
          "def bypass, do: &Ledger.Posting.credit/2",
          "def bypass(a, b), do: apply(Ledger.Posting, :credit, [a, b])",
          "@cached Ledger.Posting.credit(1, 2)\ndef cached, do: @cached"
        ] do
      caller.(body)
      assert {error, 1} = build(dir)
      assert error =~ "call to Ledger.Posting.credit/2 from Ledger.Neighbor bypasses"
    end

    assert {_, 1} = build(dir)
    caller.("def run(a, b), do: Ledger.deposit(a, b)")

    File.write!(
      impl,
      String.replace(
        posting,
        "  def credit",
        "  def after_refresh(a, b), do: {a,b}\n  def credit"
      )
    )

    assert {error, 1} = build(dir)
    assert error =~ "undeclared public function Ledger.Posting.after_refresh/2"
    # A caller of the public action keeps working when the implementation is renamed.
    ledger = Path.join(dir, "lib/ledger.ex")
    source = File.read!(ledger)
    File.write!(impl, String.replace(posting, "def credit(", "def apply_credit("))
    File.write!(ledger, String.replace(source, "&Posting.credit/2", "&Posting.apply_credit/2"))
    assert {_, 0} = build(dir)

    assert {_, 0} =
             mix(dir, [
               "run",
               "--no-compile",
               "-e",
               "17 = Ledger.Neighbor.run(7, 10)"
             ])

    caller.("")
    File.write!(ledger, "defmodule Ledger do\n use DomainContract\nend")
    assert {error, 1} = build(dir)
    assert error =~ "undeclared public function Ledger.Posting."
  end

  test "a framework callback covers only its declared signatures", %{tmp_dir: dir} do
    project(dir, :action_fixture, [], require_contracts: true, callbacks: [Mix.Task])
    task = Path.join(dir, "lib/task.ex")

    source = """
    defmodule Mix.Tasks.Fixture do
      use Boundary
      use Mix.Task
      def run(_args), do: :ok
    end
    """

    File.write!(task, source)
    assert {_, 0} = build(dir)

    File.write!(task, String.replace(source, "def run(_args)", ~S|def run(_args \\ [])|))
    assert {error, 1} = build(dir)
    assert error =~ "Mix.Tasks.Fixture.run/0 needs a domain contract"

    domain = String.replace(source, "use Boundary", "use DomainContract, callbacks: Mix.Task")

    File.write!(task, domain)
    assert {_, 0} = build(dir)

    File.write!(task, String.replace(domain, "  def run", "  def unrelated, do: :ok\n  def run"))
    assert {error, 1} = build(dir)
    assert error =~ "declare Mix.Tasks.Fixture.unrelated/0 with action/2"
  end

  test "a checked domain exposes working compile-time macros alongside local actions", %{
    tmp_dir: dir
  } do
    project(dir, :action_fixture, [], require_contracts: true, strict: false)

    File.write!(Path.join(dir, "lib/schema.ex"), ~S"""
    defmodule Ledger do
      use Boundary
    end

    defmodule Ledger.Schema do
      use DomainContract, boundary: :inherit

      contract do
        macro __using__/1
        macro field/2
        macro field/3
        macro field/4
        macro __before_compile__/1
        action :version, &version/0
      end
      def version, do: 4
      defmacro __using__(_) do
        quote do
          import Ledger.Schema, only: [field: 2]
          @before_compile Ledger.Schema
        end
      end
      defmacro field(key, type, _opts \\ [], _extra \\ []), do: {key, type}
      defmacro __before_compile__(_), do: quote(do: def(schema, do: @field))
    end

    defmodule Ledger.Account do
      use DomainContract, boundary: :inherit
      use Ledger.Schema
      @field field(:count, :integer)
      action :schema, &schema/0
    end
    """)

    {output, status} = build(dir)
    assert status == 0, output

    assert {_, 0} =
             mix(dir, [
               "run",
               "--no-compile",
               "-e",
               "{:count, :integer} = Ledger.Account.schema(); 4 = Ledger.Schema.version()"
             ])
  end

  test "only configured external generator sources cover the root and its emitted children", %{
    tmp_dir: dir
  } do
    deps =
      for app <- [:ex_cldr, :cldr_utils, :decimal],
          do: {app, path: Map.fetch!(Mix.Project.deps_paths(), app), override: true}

    configure = fn roots ->
      project(dir, :action_fixture, deps,
        require_contracts: true,
        callbacks: [String.Chars],
        generated_modules: roots
      )
    end

    configure.([Ledger.Cldr])

    File.write!(Path.join(dir, "lib/ledger.ex"), """
    defmodule Ledger do
      use Boundary
      defstruct []
    end
    defimpl String.Chars, for: Ledger do
      def to_string(_), do: "ledger"
    end
    """)

    file = Path.join(dir, "lib/cldr.ex")

    source = """
    defmodule Ledger.Cldr do
      @moduledoc false
      use Cldr, locales: ["en"], providers: [], default_locale: "en"
    end
    """

    File.write!(file, source)
    {output, status} = build(dir)
    assert status == 0, output

    assert [_] =
             Path.wildcard(
               Path.join(dir, "_build/*/lib/action_fixture/ebin/Elixir.Ledger.Cldr.Locale.beam")
             )

    configure.([])
    assert {error, 1} = build(dir)
    assert error =~ "Ledger.Cldr."
    assert error =~ "needs a domain contract"

    configure.([Ledger.Missing])
    assert {error, 1} = build(dir)
    assert error =~ "missing configured generated module Ledger.Missing"

    configure.([Ledger.Cldr])

    for extra <- [
          "def unrelated, do: :oops",
          "defmodule Handwritten do\n def run, do: :oops\nend"
        ] do
      File.write!(file, String.replace(source, "\nend", "\n  #{extra}\nend"))
      assert {error, 1} = build(dir)
      assert error =~ "generated module Ledger.Cldr requires a dedicated lib file"
    end

    File.write!(file, source <> "defmodule Ledger.Sibling do\n def run, do: :oops\nend")
    assert {error, 1} = build(dir)
    assert error =~ "requires a dedicated lib file"

    File.write!(file, String.replace(source, ~s|["en"]|, ~s|List.wrap("en")|))
    assert {error, 1} = build(dir)
    assert error =~ "requires a dedicated lib file"

    File.write!(file, source)
    neighbor = Path.join(dir, "lib/neighbor.ex")

    for module <- ["Ledger.Cldr.Handwritten", "Ledger.CldrHelper", "Ledger.Other"] do
      File.write!(neighbor, "defmodule #{module} do\n def run, do: :oops\nend")
      assert {error, 1} = build(dir)
      assert error =~ "#{module}.run/0 needs a domain contract"
    end

    File.rm!(neighbor)
    File.write!(file, "defmodule Ledger.Cldr do\n def run, do: :oops\nend")
    assert {error, 1} = build(dir)
    assert error =~ "requires a dedicated lib file"

    File.write!(file, source)
    worker = Path.join(dir, "lib/worker.ex")
    File.write!(worker, "defmodule Ledger.Worker do\n use Task, restart: :transient\nend")
    configure.([Ledger.Cldr, Ledger.Worker])
    assert {output, status} = build(dir)
    assert status == 0, output

    File.write!(Path.join(dir, "lib/generator.ex"), """
    defmodule Ledger.Generator do
      use DomainContract, boundary: :inherit
      contract do
        macro __using__/1
      end
      defmacro __using__(_), do: quote(do: def(local, do: :ok))
    end
    """)

    File.write!(worker, "defmodule Ledger.Worker do\n use Ledger.Generator\nend")
    assert {error, 1} = build(dir)
    assert error =~ "generated module Ledger.Worker requires a dedicated lib file"

    project(dir, :action_fixture, deps,
      require_contracts: false,
      generated_modules: [Ledger.Missing]
    )

    assert {output, status} = build(dir)
    assert status == 0, output
  end

  test "internal functions are justified by static calls from their declared callers", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "lib/ledger.ex"), """
    defmodule Ledger do
      use Boundary, exports: [Posting, Rows]
    end
    """)

    impl = Path.join(dir, "lib/posting.ex")
    neighbor = Path.join(dir, "lib/neighbor.ex")
    posting = fn body -> File.write!(impl, "defmodule Ledger.Posting do\n #{body}\nend") end
    posting.("def run(n), do: Ledger.Rows.fetch(n)")

    caller = fn extra ->
      File.write!(neighbor, "defmodule Ledger.Neighbor do\n #{extra}\nend")
    end

    helper = Path.join(dir, "lib/rows.ex")

    rows = """
    defmodule Ledger.Rows do
      use DomainContract.Internal, callers: [Ledger.Posting]
      def fetch(n), do: normalize(n)
      defp normalize(n), do: n + 1
    end
    """

    File.write!(helper, rows)
    caller.("")
    assert {_, 0} = build(dir)

    for body <- [
          "def bypass(n), do: Ledger.Rows.fetch(n)",
          "def run(n), do: resume(n)\ndefp resume(n), do: Ledger.Rows.fetch(n)",
          "def bypass, do: &Ledger.Rows.fetch/1",
          "def bypass, do: Function.capture(Ledger.Rows, :fetch, 1)",
          "def bypass(n), do: apply(Ledger.Rows, :fetch, [n])",
          "@cached Ledger.Rows.fetch(1)\ndef cached, do: @cached"
        ] do
      caller.(body)
      assert {error, 1} = build(dir)
      assert error =~ "Ledger.Neighbor is not a declared caller of Ledger.Rows.fetch/1"
    end

    for body <- [
          "def bypass(args), do: apply(Ledger.Rows, :fetch, args)",
          "def bypass(name), do: Function.capture(Ledger.Rows, name, 1)"
        ] do
      caller.(body)
      assert {error, 1} = build(dir)
      assert error =~ "Ledger.Neighbor is not a declared caller of Ledger.Rows"
    end

    caller.("")
    File.write!(helper, String.replace(rows, "defp normalize", "def normalize"))
    assert {error, 1} = build(dir)
    assert error =~ "no declared caller uses Ledger.Rows.normalize/1"

    File.write!(helper, rows)
    posting.("def run, do: :done")
    assert {error, 1} = build(dir)
    assert error =~ "no declared caller uses Ledger.Rows.fetch/1"

    posting.("def lookup, do: &Ledger.Rows.fetch/1")
    assert {_, 0} = build(dir)

    client = Path.join(dir, "client")
    project(client, :client, [{:action_fixture, path: dir}])
    consumer = Path.join(client, "lib/consumer.ex")

    File.write!(
      consumer,
      "defmodule Client do\n use Boundary, deps: [Ledger]\n def run, do: Ledger.Rows.fetch(3)\nend"
    )

    assert {error, 1} = build(client)
    assert error =~ "Client is not a declared caller of Ledger.Rows.fetch/1"

    File.write!(
      consumer,
      "defmodule Client do\n use Boundary, deps: [Ledger]\n def run, do: Ledger.Posting.lookup().(3)\nend"
    )

    assert {_, 0} = build(client)
  end

  defp build(dir), do: mix(dir, ["compile", "--warnings-as-errors"])

  defp mix(dir, args) do
    System.cmd("mix", args, cd: dir, stderr_to_stdout: true, env: [{"ERL_FLAGS", "+S 2:2"}])
  end

  defp project(dir, app, deps \\ [], options \\ []) do
    File.mkdir_p!(Path.join(dir, "lib"))

    deps =
      deps ++
        [
          {:domain_contract, path: Path.expand("..", __DIR__), runtime: false},
          {:boundary, path: Map.fetch!(Mix.Project.deps_paths(), :boundary), override: true}
        ]

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule #{Macro.camelize(Atom.to_string(app))}.MixProject do
      use Mix.Project

      def project do
        [
          app: #{inspect(app)},
          version: "0.1.0",
          domain_contract: #{inspect(options)},
          compilers: [:boundary] ++ Mix.compilers() ++ [:domain_contract],
          elixirc_options: [tracers: [Mix.Tasks.Compile.DomainContract]],
          deps: #{inspect(deps)}
        ]
      end
    end
    """)
  end
end
