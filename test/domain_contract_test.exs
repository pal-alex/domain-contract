defmodule DomainContractTest do
  use ExUnit.Case, async: false
  alias DomainContract.Artifact
  alias DomainContract.Architecture
  alias DomainContract.Compatibility
  alias DomainContract.Context
  alias DomainContract.Info
  alias DomainContract.Runtime

  defmodule Echo do
    use DomainContract

    contract do
      version(1)
      responsibility("Owns echo and its validation.")

      operation :echo do
        action(&echo/2)
        error_type({:enum, [:unavailable]})

        input_entity :request do
          field(:text, :string)
          field(:optional, :integer, optional: true)
          field(:nullable, {:nullable, :string}, optional: true)
        end

        output_type(:string)
      end
    end

    defp echo(input, context) do
      case context do
        %{result: result} -> result
        %{source: %{user: 7, execution: "kept"}} -> {:ok, input.text <> " adapted"}
        _ -> {:ok, input[:text] || input["text"]}
      end
    end
  end

  defmodule Client do
    use DomainContract

    contract do
      version(1)
      responsibility("Owns an echo client.")
      consumes(Echo, only: [:echo])
    end

    def run(input), do: DomainContract.call(Echo, :echo, input)
    def explicit(context, input), do: DomainContract.invoke(context, Echo, :echo, input)
  end

  defmodule Relay do
    use DomainContract

    contract do
      version(1)
      responsibility("Owns a nested echo operation.")
      consumes(Echo, only: [:echo])

      operation :relay do
        action(&relay/1)
        input_type(%{text: :string})
        output_type(:string)
      end
    end

    defp relay(input), do: DomainContract.call(Echo, :echo, input)
  end

  defmodule Label do
    use DomainContract

    contract do
      version(1)
      responsibility("Labels integer values.")
      operation(:label, action: &label/1, input_type: :integer, output_type: :string)

      operation(:"label.default",
        action: &default_label/0,
        input_type: :integer,
        output_type: :string
      )
    end

    defp label(value) when value < 0, do: {:ok, "negative"}
    defp label(0), do: {:ok, "zero"}
    defp label(_), do: {:ok, "positive"}
    defp default_label(), do: {:ok, "default"}
  end

  test "operation actions dispatch guarded, literal and argument-free clauses through call/3" do
    assert :ok = DomainContract.Implementation.check(Label)
    assert {:ok, "default"} = Label.call("label.default", 1, %{})
    assert {:ok, "negative"} = Label.call("label", -1, %{})
    assert {:ok, "zero"} = Label.call("label", 0, %{})
    assert {:ok, "positive"} = Label.call("label", 1, %{})
  end

  defmodule NamedRouter do
    use DomainContract

    contract do
      version(1)
      responsibility("Exercises named routes and unknown operation fallback.")
      fallback(&unknown/3)
      operation(:echo, action: &route/3, input_type: :string, output_type: :string)
    end

    defp route(name, input, context), do: {:ok, {name, input, context}}
    defp unknown(name, _input, _context), do: {:error, {:unknown, name}}
  end

  test "operation bindings and source locations stay out of format 9 schema identities" do
    operation = %DomainContract.Operation{name: :echo, input_type: :string, output_type: :string}

    schema = fn operation ->
      DomainContract.Info.contract(%DomainContract.Domain{
        module: NamedRouter,
        version: 1,
        responsibility: "Echo",
        operations: [operation]
      })
    end

    assert schema.(operation) == schema.(%{operation | action: quote(line: 42, do: &route/3)})
    refute Map.has_key?(hd(NamedRouter.__contract__()["operations"]), "action")
  end

  test "a shared router sees the wire name and fallback receives unknown operations" do
    assert {:ok, {"echo", "request", :trusted}} = NamedRouter.call("echo", "request", :trusted)
    assert {:error, {:unknown, "missing"}} = NamedRouter.call("missing", 42, :trusted)
  end

  test "action owners reject handwritten entry points and missing bindings" do
    for {extra, message} <- [
          {"def call(_, _, _), do: :outside", "call/3 is generated"},
          {"", "declare an action for every operation"}
        ] do
      other = if extra == "", do: "operation(:other, input_type: :string, output_type: :string)"

      source = """
      defmodule ActionOwner#{System.unique_integer([:positive])} do
        use DomainContract
        contract do
          version(1)
          responsibility("Exercises provider action boundaries.")
          operation(:echo, action: &echo/1, input_type: :string, output_type: :string)
          #{other}
        end
        defp echo(input), do: {:ok, input}
        #{extra}
      end
      """

      assert_raise CompileError, ~r/#{message}/, fn -> Code.compile_string(source) end
    end
  end

  defmodule NestedClient do
    use DomainContract

    contract do
      version(1)
      responsibility("Owns a caller of the relay.")
      consumes(Relay, only: [:relay])
    end

    def run(input), do: DomainContract.call!(Relay, :relay, input)
  end

  setup do
    :ok =
      DomainContract.SchemaStore.replace(
        self(),
        DomainContract.Schemas.index(
          Enum.map(
            [
              Echo,
              Relay,
              NestedClient,
              Client,
              DomainContractTest.Stranger,
              DomainContractTest.Editor,
              DomainContractTest.Page,
              DomainContractTest.Subscriber
            ],
            &Info.canonical/1
          )
        )
      )

    :ok
  end

  test "admission validates shared definitions once and discards checks on failure" do
    owners = [Info.canonical(Echo), Info.canonical(Client)]
    mfa = {Artifact, :schema?, 1}
    :erlang.trace_pattern(mfa, true, [:local, :call_count])

    try do
      assert_raise RuntimeError, "abort admission", fn ->
        Artifact.with_validation(fn ->
          assert :ok = Compatibility.validate(owners ++ owners)
          assert :ok = Artifact.with_validation(fn -> Compatibility.validate(owners) end)
          assert {:call_count, 2} = :erlang.trace_info(mfa, :call_count)
          raise "abort admission"
        end)
      end

      assert :ok = Artifact.with_prepared(owners, fn -> Compatibility.validate(owners) end)
      assert {:call_count, 2} = :erlang.trace_info(mfa, :call_count)
      assert :ok = Compatibility.validate(owners)
      assert {:call_count, 4} = :erlang.trace_info(mfa, :call_count)
    after
      :erlang.trace_pattern(mfa, false, [:local, :call_count])
    end
  end

  test "verified IDs never authorize changed definitions, references or owner digests" do
    owner = Info.canonical(Client)
    [{id, schema}] = Enum.to_list(owner["schemas"])

    Artifact.with_prepared([owner], fn ->
      assert :ok = Artifact.validate(owner)
      forged = put_in(owner, ["schemas", id], Map.put(schema, "operations", []))
      assert {:error, :invalid_artifact} = Artifact.validate(forged)
      claimed_id = put_in(forged, ["schemas", id, "schema"], id)
      assert {:error, :invalid_artifact} = Artifact.validate(claimed_id)
      assert {:error, :invalid_artifact} = Artifact.validate(Map.put(owner, "digest", "forged"))

      bad_reference = put_in(owner, ["consumes", Access.at(0), "module"], "Elixir.Unknown")
      assert {:error, :invalid_artifact} = Artifact.validate(Map.delete(bad_reference, "digest"))
      assert :ok = Artifact.validate(owner)
    end)
  end

  defmodule Client.Helper do
    use DomainContract.Owned, owner: Client
    def run(input), do: DomainContract.call(Echo, :echo, input)
  end

  test "Owned helpers validate the compiled owner's requirements when external inputs contain declarations only" do
    path = Path.join(System.tmp_dir!(), "owned-input-#{System.unique_integer([:positive])}.json")

    declarations =
      [DomainContract.Schemas.definition(Info.canonical(Client))]
      |> DomainContract.Schemas.bundle()

    File.write!(path, Info.encode(declarations))
    previous = Application.get_env(:domain_contract, :metadata_paths, [])
    Application.put_env(:domain_contract, :metadata_paths, [path])

    try do
      Code.compile_string("""
      defmodule DomainContractTest.DeclarationInputHelper do
        use DomainContract.Owned, owner: DomainContractTest.Client
        def run(input), do: DomainContract.call(DomainContractTest.Echo, :echo, input)
      end
      """)

      assert function_exported?(DomainContractTest.DeclarationInputHelper, :run, 1)
    after
      Application.put_env(:domain_contract, :metadata_paths, previous)
      File.rm!(path)
    end
  end

  defmodule Stranger do
    use DomainContract

    contract do
      version(1)
      responsibility("Owns unrelated behavior.")
    end

    def run,
      do:
        DomainContract.invoke(
          Context.new(__MODULE__, :trusted),
          Echo,
          :echo,
          %{text: "no"}
        )
  end

  defmodule Editor do
    use Phoenix.Component

    use DomainContract.UI,
      entry: :html,
      prop_modes: [editable?: :controlled],
      prop_types: [source: %{}]

    contract do
      version(1)
      responsibility("Owns editing, but not page navigation.")
      command(:close)
      emit(:changed, payload: %{id: :integer})
    end

    attr(:source, :map, required: true)
    attr(:editable?, :boolean, default: true)
    slot(:inner_block, required: true)
    def html(assigns), do: ~H"<div>{@source}</div>"
    def handle_command("close", %{}, socket), do: Map.put(socket, :closed, true)
    def changed(socket, id), do: DomainContract.UI.emit(socket, :changed, %{id: id})
  end

  defmodule Page do
    use DomainContract.UI

    contract do
      version(1)
      responsibility("Owns the active editing page.")
      consumes(Editor, only: [:close])
    end

    def close(id), do: DomainContract.UI.command({Editor, id}, :close, %{})
  end

  defmodule Subscriber do
    use DomainContract.UI

    contract do
      version(1)
      responsibility("Owns payment projections.")
      subscribe(Editor, :changed)
    end

    def handle_notification(Editor, "changed", payload, socket),
      do: Map.put(socket, :received, payload)
  end

  test "one inline owner and module-only dependencies retain immutable requirements" do
    assert Echo.__contract__()["module"] == Atom.to_string(Echo)
    assert [%{"module" => module, "schema" => schema}] = Client.__contract__()["consumes"]

    snapshot =
      DomainContract.Reference.definition(
        hd(Client.__contract__()["consumes"]),
        Client.__contract__()
      )

    assert schema == DomainContract.Schemas.id(snapshot)
    assert module == Atom.to_string(Echo)

    assert snapshot["operations"] ==
             DomainContract.Schemas.definition(Echo.__contract__())["operations"]

    refute Map.has_key?(hd(Client.__contract__()["consumes"]), "version")
    refute function_exported?(DomainContract, :call, 4)
    assert Compatibility.check([Echo, Client]) == :ok
    assert {:error, [%{reason: :missing_provider}]} = Compatibility.check([Client])
    assert {:error, _} = Compatibility.check([Echo, Echo])
  end

  test "local calls preserve values, enforce dependencies and hook ownership" do
    assert Client.run(%{text: "hi"}) == {:ok, "hi"}
    assert Client.Helper.run(%{text: "helper"}) == {:ok, "helper"}
    assert Stranger.run() == {:error, {:invalid_contract, :undeclared_dependency}}
    assert Client.run(%{text: 2}) == {:ok, 2}
    assert Runtime.input(Echo, :absent, %{}) == {:error, {:invalid_contract, :invalid_operation}}
  end

  test "self dependencies capture their inline owner without a separate artifact" do
    module = Module.concat(__MODULE__, "SelfOwner#{System.unique_integer([:positive])}")

    Code.compile_string(
      "defmodule #{inspect(module)} do use DomainContract; contract do version 1; responsibility \"Owns a self-scoped request.\"; consumes __MODULE__, only: [:echo]; operation :echo, input_type: :string, output_type: :string end; def call(\"echo\", input, _), do: {:ok, input} end"
    )

    [reference] = module.__contract__()["consumes"]
    assert reference["schema"] == DomainContract.Schemas.id(module.__contract__())
    assert module.__contract__()["schemas"] == %{}
    assert :ok = DomainContract.Artifact.validate(module)
    :code.purge(module)
    :code.delete(module)
  end

  test "context validation cache cannot reuse changed or invalid consumer metadata" do
    owner = Info.canonical(Client)
    first = Context.new(owner, "first")
    second = Context.new(owner, "second")
    assert first.consumer == second.consumer
    assert second.caller == "second"

    assert_raise ArgumentError, fn ->
      Context.new(Map.put(owner, "consumes", []), "forged")
    end

    module = Module.concat(__MODULE__, "CachedOwner#{System.unique_integer([:positive])}")

    for version <- [1, 73] do
      :code.purge(module)
      :code.delete(module)

      Code.compile_string(
        "defmodule #{inspect(module)} do use DomainContract; contract do version #{version}; responsibility \"Owns cached context validation.\" end end"
      )

      assert Context.new(module, "caller").consumer["version"] == version
    end

    :code.purge(module)
    :code.delete(module)
  end

  test "runtime uses loaded immutable owners after build metadata changes" do
    previous = Application.get_env(:domain_contract, :metadata_paths, [])

    path =
      Path.join(System.tmp_dir!(), "runtime-contract-#{System.unique_integer([:positive])}.json")

    altered = Echo |> Info.canonical() |> Map.put("version", 73) |> Map.delete("digest")
    File.write!(path, Info.json(altered))
    Application.put_env(:domain_contract, :metadata_paths, [path])

    try do
      assert DomainContract.Reference.resolve(Echo)["version"] == 73
      File.write!(path, Info.json(Map.put(altered, "version", 74)))
      assert DomainContract.Reference.resolve(Echo)["version"] == 74
      assert Client.run(%{text: "captured"}) == {:ok, "captured"}
    after
      Application.put_env(:domain_contract, :metadata_paths, previous)
      File.rm!(path)
    end
  end

  test "scoped runtime and explicit contexts preserve trusted state and restore binding" do
    context = %{
      domain_contract: Context.new(Client, "trusted-plugin"),
      source: %{user: 7, execution: "kept"}
    }

    assert Client.explicit(context, %{text: "hi"}) == {:ok, "hi adapted"}

    assert DomainContract.with_context(context, fn -> Client.run(%{text: "bound"}) end) ==
             {:ok, "bound adapted"}

    assert Context.current() == nil

    assert_raise RuntimeError, fn ->
      DomainContract.with_context(context, fn -> raise "unwind" end)
    end

    assert Context.current() == nil

    assert DomainContract.with_context(context, fn -> Client.Helper.run(%{text: "hi"}) end) ==
             {:ok, "hi adapted"}
  end

  test "nested operations enter their owner's captured requirements and restore the caller" do
    assert NestedClient.run(%{text: "local"}) == "local"
    binding = Context.new(NestedClient, :trusted)

    for context <- [binding, %{domain_contract: binding, source: %{user: 7, execution: "kept"}}] do
      DomainContract.with_context(context, fn ->
        assert NestedClient.run(%{text: "nested"}) in ["nested", "nested adapted"]
        assert Context.current() == context

        assert {:error, {:invalid_contract, :undeclared_dependency}} =
                 DomainContract.invoke(context, Echo, :echo, %{text: "forbidden"})

        assert {:error, {:invalid_contract, :undeclared_dependency}} =
                 DomainContract.invoke_external(context, Echo, :echo, %{text: "forbidden"})
      end)

      assert Context.current() == nil
    end

    assert NestedClient.run(%{text: 42}) == 42
  end

  test "internal calls return owner values, while transport checks its envelope" do
    for result <- [{:ok, 42}, {:error, :unavailable}, {:error, :undeclared}, :bad] do
      context = %{domain_contract: Context.new(Client, :trusted), result: result}
      assert Client.explicit(context, %{text: "hi"}) == result
      external = DomainContract.invoke_external(context, Echo, :echo, %{text: "hi"})

      if result == :bad,
        do: assert(external == {:error, {:invalid_contract, :invalid_result}}),
        else: assert(external == result)
    end
  end

  test "a captured entry keeps its code generation across replacement and never derives new rights" do
    name = Module.concat(__MODULE__, "Replacement#{System.unique_integer([:positive])}")

    compile = fn output, value ->
      Code.compile_string("""
      defmodule #{inspect(name)} do
        use DomainContract
        contract do
          version(1)
          responsibility("Replacement race fixture")
          operation(:echo, input_type: :string, output_type: #{output})
        end
        def call("echo", _, _), do: {:ok, #{value}}
      end
      """)
    end

    previous = Code.compiler_options(ignore_module_conflict: true)

    try do
      compile.(":string", "\"old\"")
      old = Info.canonical(name)
      binding = Context.for_entry(DomainContract.Schemas.reference(old), :trusted)
      :ok = DomainContract.SchemaStore.retain(self(), DomainContract.Schemas.index([old]))
      {schema, pinned} = name.__contract_entry__()
      compile.(":integer", "42")
      replacement = Info.canonical(name)
      :ok = DomainContract.SchemaStore.retain(self(), DomainContract.Schemas.index([replacement]))

      assert schema == DomainContract.Schemas.id(old)
      assert pinned.("echo", "input", binding) == {:ok, "old"}

      assert {:ok, 42} = DomainContract.invoke(binding, name, "echo", "input")

      assert {:error, {:invalid_contract, :provider_mismatch}} =
               DomainContract.invoke_external(binding, name, "echo", "input")

      refute DomainContract.SchemaStore.approved?(schema, DomainContract.Schemas.id(replacement))
    after
      Code.compiler_options(previous)
      :code.purge(name)
      :code.delete(name)
      :code.purge(name)
    end
  end

  test "omitted, nullable, alternatives and closed fields remain distinct" do
    assert :ok = Runtime.input(Echo, :echo, %{text: "x"})
    assert :ok = Runtime.input(Echo, :echo, %{text: "x", nullable: nil})
    assert {:error, _} = Runtime.input(Echo, :echo, %{text: "x", optional: nil})
    assert {:error, _} = Runtime.input(Echo, :echo, %{text: "x", foreign: true})
    assert :ok = Runtime.validate_type({:union, [:string, :integer]}, 3)
    assert {:error, _} = Runtime.validate_type({:union, [:string, :integer]}, nil)
  end

  test "directional compatibility ignores versions, additions of operations and prose" do
    original = Echo.__contract__()

    new =
      original
      |> Map.delete("digest")
      |> Map.put("version", 42)
      |> Map.put("responsibility", "Expanded prose requires review")

    assert Compatibility.satisfies(new, original) == :ok
    assert Architecture.diff([original], [new]).incompatible == []

    assert Enum.any?(
             Architecture.diff([original], [new]).compatible,
             &(&1.surface == "responsibility" and &1.review)
           )

    removed = Map.put(new, "operations", [])
    assert {:error, _} = Compatibility.satisfies(removed, original)
    assert Compatibility.satisfies(original, removed) == :ok
    assert Architecture.diff([original], [removed]).incompatible != []
  end

  test "directional enums, closed inputs and outputs, unions and recursive entities" do
    assert Compatibility.subset?(["enum", ["a"]], ["enum", ["a", "b"]])
    refute Compatibility.subset?(["enum", ["a", "b"]], ["enum", ["a"]])
    assert Compatibility.subset?("integer", "float")
    refute Compatibility.subset?("float", "integer")
    assert Compatibility.subset?("integer", ["union", ["string", "integer"]])

    old = [
      %{"name" => "x", "fields" => [%{"name" => "id", "type" => "integer", "optional" => false}]}
    ]

    optional =
      put_in(
        old,
        [Access.at(0), "fields"],
        hd(old)["fields"] ++ [%{"name" => "extra", "type" => "string", "optional" => true}]
      )

    required = put_in(optional, [Access.at(0), "fields", Access.at(1), "optional"], false)
    assert Compatibility.subset?(["entity", "x"], ["entity", "x"], old, optional)
    refute Compatibility.subset?(["entity", "x"], ["entity", "x"], old, required)
    refute Compatibility.subset?(["entity", "x"], ["entity", "x"], optional, old)
  end

  test "Phoenix props have a single native declaration and independent subscriptions" do
    assert Editor.__contract__()["kind"] == "ui"
    assert Enum.find(Editor.__contract__()["props"], &(&1["name"] == "source"))["required"]

    assert Enum.find(Editor.__contract__()["props"], &(&1["name"] == "editable?"))["mode"] ==
             "controlled"

    assert Subscriber.__contract__()["consumes"] == []
    assert [%{"name" => "changed"}] = Subscriber.__contract__()["subscriptions"]
    assert :ok = DomainContract.UI.validate_props(Editor, %{source: %{}, inner_block: [%{}]})
    assert {:error, _} = DomainContract.UI.validate_props(Editor, %{})
    assert {:error, _} = DomainContract.UI.validate_props(Editor, %{source: %{}, inner_block: []})

    assert {:error, _} =
             DomainContract.UI.validate_props(Editor, %{
               :source => %{},
               "source" => %{},
               :inner_block => [%{}]
             })

    required_slot =
      Editor
      |> Info.canonical()
      |> Map.update!("slots", &(&1 ++ [%{"name" => "footer", "required" => true}]))

    assert {:error, _} = Compatibility.satisfies(required_slot, Editor)
    assert {:error, _} = DomainContract.UI.validate_props(Editor, %{source: %{}, foreign: 1})
    original = Editor.__contract__()

    optional =
      Map.update!(
        Map.delete(original, "digest"),
        "props",
        &(&1 ++ [%{"name" => "added", "type" => "string", "required" => false}])
      )

    assert Compatibility.satisfies(optional, original) == :ok

    assert {:error, _} =
             Compatibility.satisfies(
               Map.update!(optional, "props", fn props ->
                 List.update_at(props, -1, &Map.put(&1, "required", true))
               end),
               original
             )
  end

  test "commands address instances, emitters do not enumerate subscribers and cleanup removes recipients" do
    schemas = DomainContract.SchemaStore.stats()
    DomainContract.UI.mount(%{}, Editor, "a", :context)
    DomainContract.UI.mount(%{}, Editor, "b", :context)
    DomainContract.UI.mount(%{}, Subscriber, "one", :context)
    DomainContract.UI.mount(%{}, Subscriber, "two", :context)
    assert DomainContract.SchemaStore.stats() == schemas

    assert Enum.all?(Process.get({DomainContract.UI, :participants}), fn {_address, participant} ->
             is_binary(participant.contract["schema"]) and
               not Map.has_key?(participant.contract, "operations") and
               not Map.has_key?(participant.contract, "schemas")
           end)

    assert :ok = Page.close("b")
    assert_receive {DomainContract.UI, _, {Editor, "b"}, _} = message
    assert {:halt, %{closed: true}} = DomainContract.UI.relay(message, %{})
    assert {:error, :unmounted} = Page.close("absent")
    assert {:ok, %{}} = Editor.changed(%{}, 9)

    for id <- ["one", "two"] do
      assert_receive {DomainContract.UI, _, {Subscriber, ^id}, _} = event
      assert {:halt, %{received: %{id: 9}}} = DomainContract.UI.relay(event, %{})
    end

    DomainContract.UI.unmount(Subscriber, "one")
    Editor.changed(%{}, 10)
    assert_receive {DomainContract.UI, _, {Subscriber, "two"}, _}
    refute_receive {DomainContract.UI, _, {Subscriber, "one"}, _}
    assert {:ok, %{}} = Editor.changed(%{}, "trusted value")
    assert_receive {DomainContract.UI, _, {Subscriber, "two"}, _} = event
    assert {:halt, %{received: %{id: "trusted value"}}} = DomainContract.UI.relay(event, %{})

    assert_raise ArgumentError, fn ->
      DomainContract.UI.relay(
        {DomainContract.UI, make_ref(), {Editor, "a"}, {:command, "close", %{}}},
        %{}
      )
    end
  end

  test "architecture exports ignore private code and detect explicit bypass delivery" do
    assert Architecture.diff([Echo], [Echo]) == %{
             compatible: [],
             incompatible: [],
             diagnostics: []
           }

    report = Architecture.diff([Echo], [])
    assert Architecture.render(report) =~ "Incompatible changes"
    assert Info.encode(report) == Info.encode(Architecture.diff([Echo], []))

    assert [%{reason: :contract_bypassing_delivery, severity: :error}] =
             Architecture.diagnose(
               [{"x.ex", "Phoenix.LiveView.send_update(Editor, id: 1, command: :close)"}],
               [Editor]
             )

    assert Architecture.diagnose(
             [{"x.ex", "Phoenix.LiveView.send_update(Editor, id: 1, title: \"normal\")"}],
             [Editor]
           ) == []

    assert Architecture.diagnose(
             [{"x.ex", "__MODULE__.Private.save(%{})"}],
             [Editor]
           ) == []

    target = String.trim_leading(Atom.to_string(Echo), "Elixir.") <> ".Private"

    assert [%{reason: :private_owner_call, target: ^target}] =
             Architecture.diagnose([{"consumer.ex", target <> ".read()"}], [Echo])
  end

  @tag :tmp_dir
  test "diff CLI writes source boundary violations even when public metadata is unchanged", %{
    tmp_dir: directory
  } do
    architecture = Path.join(directory, "architecture.json")
    source = Path.join(directory, "view.ex")
    report = Path.join(directory, "review.json")
    File.write!(architecture, Info.encode(Architecture.export([Editor])))
    File.write!(source, "Phoenix.LiveView.send_update(Editor, id: 1, command: :close)")

    assert_raise Mix.Error, ~r/unauthorized architectural interactions/, fn ->
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Domain.Diff.run([
          architecture,
          architecture,
          "--sources",
          source,
          "--json",
          report
        ])
      end)
    end

    assert %{
             "compatible" => [],
             "incompatible" => [],
             "diagnostics" => [
               %{"reason" => "contract_bypassing_delivery", "severity" => "error"}
             ]
           } = Jason.decode!(File.read!(report))
  end

  test "compile rejects missing contracts, invalid schemas and incomplete implementations" do
    assert_raise ArgumentError, ~r/missing contract/, fn ->
      DomainContract.Reference.resolve(MissingOwner)
    end

    assert_raise CompileError, ~r/incomplete public/, fn ->
      compile("operation :absent, input_type: :string, output_type: :string")
    end

    assert_raise RuntimeError, ~r/invalid inline contract/, fn ->
      compile("operation :absent, input_type: :invalid, output_type: :string")
    end

    assert_raise ArgumentError, ~r/exactly one contract/, fn ->
      Code.compile_string("""
      defmodule Duplicate#{System.unique_integer([:positive])} do
        use DomainContract
        contract do
          version 1
          responsibility "one"
        end
        contract do
          version 2
          responsibility "two"
        end
      end
      """)
    end
  end

  test "independent metadata compiles consumers without loading or packaging provider implementations" do
    module = Module.concat(["OfflineOwner#{System.unique_integer([:positive])}"])

    [{^module, beam}] =
      Code.compile_string("""
      defmodule #{inspect(module)} do
        use DomainContract
        contract do
          version 1
          responsibility "Owns an independently compiled echo."
          operation :echo, input_type: :string, output_type: :string
        end
        def call("echo",input,_), do: {:ok,input}
      end
      """)

    assert {:ok, artifact} = Artifact.from_beam(beam)
    assert :ok = DomainContract.Implementation.check_beam(beam, [artifact])
    :code.purge(module)
    :code.delete(module)
    path = Path.join(System.tmp_dir!(), "contract-#{System.unique_integer([:positive])}.json")
    File.write!(path, Info.encode([artifact]))
    old = Application.get_env(:domain_contract, :metadata_paths, [])
    Application.put_env(:domain_contract, :metadata_paths, [path])

    on_exit(fn ->
      Application.put_env(:domain_contract, :metadata_paths, old)
      File.rm(path)
    end)

    consumer = Module.concat(["OfflineConsumer#{System.unique_integer([:positive])}"])

    compiled =
      Code.compile_string("""
      defmodule #{inspect(consumer)} do
        use DomainContract
        contract do
          version 1
          responsibility "Owns an offline consumer."
          consumes #{inspect(module)}, only: [:echo]
        end
      end
      """)

    assert [{^consumer, _}] = compiled
    assert :code.is_loaded(module) == false
    assert [%{"module" => identity}] = consumer.__contract__()["consumes"]
    assert identity == Atom.to_string(module)
    conflicting = Path.rootname(path) <> "-conflicting.json"

    File.write!(
      conflicting,
      Info.encode([artifact |> Map.delete("digest") |> Map.put("version", 2)])
    )

    on_exit(fn -> File.rm(conflicting) end)
    Application.put_env(:domain_contract, :metadata_paths, [path, conflicting])

    assert_raise ArgumentError, ~r/ambiguous contract/, fn ->
      DomainContract.Reference.resolve(module)
    end
  end

  test "compiler rejects undeclared literal calls and missing public operations" do
    for {dependencies, operation, literal, reason} <- [
          {"", ":echo", "%{text: 1}", ~r/undeclared dependency/},
          {"consumes #{inspect(Echo)}, only: [:echo]", ":missing", "%{}",
           ~r/undeclared operations/},
          {"consumes #{inspect(Echo)}, only: [:echo]", ":echo", "%{text: 1}",
           ~r/invalid literal input/}
        ] do
      assert_raise CompileError, reason, fn ->
        Code.compile_string("""
        defmodule MissingDependency#{System.unique_integer([:positive])} do
          use DomainContract
          contract do
            version 1
            responsibility "Owns a checked client."
            #{dependencies}
          end
          def run, do: DomainContract.call(#{inspect(Echo)},#{operation},#{literal})
        end
        """)
      end
    end
  end

  test "Boundary and Spark preserve their own options in both declaration orders" do
    for directives <- [
          "use Boundary, deps: [DomainContract], exports: [Child]\nuse DomainContract",
          "use DomainContract\nuse Boundary, deps: [DomainContract], exports: [Child]"
        ] do
      module = Module.concat(["FrameworkOwner#{System.unique_integer([:positive])}"])

      [{^module, beam}] =
        Code.compile_string("""
        defmodule #{inspect(module)} do
          #{directives}
          contract do
            version 1
            responsibility "Owns a Boundary checked domain."
          end
        end
        """)

      {:ok, {^module, [attributes: attributes]}} = :beam_lib.chunks(beam, [:attributes])
      [boundary] = Keyword.fetch!(attributes, Boundary)
      assert boundary.opts[:deps] == [DomainContract]
      assert boundary.opts[:exports] == [Child]
      assert module.spark_is() == DomainContract
      assert {:ok, _} = Artifact.from_beam(beam)
    end
  end

  test "atom enum values remain distinct from wire strings and duplicate field spellings fail" do
    assert :ok = Runtime.validate_type({:enum, [:updated]}, :updated)
    assert {:error, _} = Runtime.validate_type({:enum, [:updated]}, "updated")
    assert {:error, _} = Runtime.input(Echo, :echo, %{:text => "first", "text" => "second"})
    assert Compatibility.check([Subscriber]) == :ok
  end

  defp compile(body) do
    Code.compile_string("""
    defmodule Invalid#{System.unique_integer([:positive])} do
      use DomainContract
      contract do
        version 1
        responsibility "Owns validation."
        #{body}
      end
    end
    """)
  end

  test "review signals distinguish assign forwarding and growth from compatibility failures" do
    assert [%{severity: :warning, reason: :props_passthrough}] =
             Architecture.diagnose([{"view.ex", "~H\"<.child {assigns} />\""}], [Editor])

    previous =
      DomainContract.Info.canonical(Echo)
      |> Map.put(
        "operations",
        List.duplicate(hd(DomainContract.Info.canonical(Echo)["operations"]), 20)
      )

    current = Map.put(previous, "responsibility", "Owns an additional concern requiring review.")

    assert [%{severity: :warning, reason: :growing_composition}] =
             Architecture.diff([previous], [current]).diagnostics
  end

  test "public snapshots link without private dependency and subscription sections" do
    snapshot = DomainContract.Reference.snapshot(Info.canonical(Echo))
    refute Map.has_key?(snapshot, "consumes")
    refute Map.has_key?(snapshot, "subscriptions")
    assert :ok = DomainContract.Artifact.validate(snapshot)
    assert :ok = Compatibility.check([snapshot, Client])
    child = snapshot |> Map.put("module", "Elixir.DomainContractTest.Echo.PublicChild")

    assert Architecture.diagnose(
             [{"client.ex", "DomainContractTest.Echo.PublicChild.call(\"echo\", %{}, nil)"}],
             [Echo, child]
           ) == []
  end
end
