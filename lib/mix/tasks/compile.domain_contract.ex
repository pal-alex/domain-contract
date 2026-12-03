defmodule Mix.Tasks.Compile.DomainContract do
  @moduledoc "Checks static references to action implementations in the compiled application."
  use Mix.Task.Compiler
  use Boundary

  @recursive true

  @impl true
  def run(_args) do
    modules =
      for path <- Path.wildcard(Path.join(Mix.Project.compile_path(), "Elixir.*.beam")),
          into: %{},
          do: read_module(path)

    components =
      for {module, %{attributes: attrs}} <- modules, kind = attrs[:domain_component], into: %{} do
        {module, %{kind: kind, hooked?: Keyword.has_key?(attrs, :domain_html_contract)}}
      end

    for {_owner, info} <- modules,
        target <- info.attributes[:domain_contract_action_targets] || [] do
      check_export!(target, modules, info.file)
    end

    targets =
      for {_, %{attributes: attrs}} <- modules,
          {module, _, _} = target <- declared_targets(attrs),
          Map.has_key?(modules, module),
          into: MapSet.new(),
          do: target

    if MapSet.size(targets) > 0 or map_size(components) > 0 or
         Enum.any?(modules, fn {_, info} -> info.attributes[:domain_implementation] end) do
      unless __MODULE__ in (get_in(Mix.Project.config(), [:elixirc_options, :tracers]) || []) do
        Mix.raise("add #{inspect(__MODULE__)} to the project's elixirc_options tracers")
      end

      for {module, info} <- modules, do: check_module(module, info, targets, components)
    end

    {:ok, []}
  end

  defp declared_targets(attrs) do
    actions =
      for declarations <- Keyword.get_values(attrs, :domain_actions),
          {_, {start, success}} <- declarations,
          target <- [start, success],
          do: target

    transitions = for {_, _, target} <- Keyword.get_values(attrs, :domain_transitions), do: target
    actions ++ transitions ++ (attrs[:domain_contract_action_targets] || [])
  end

  # An owned implementation may need its provider's schema while it compiles.
  # Check the final export table without adding a provider-to-implementation compile edge.
  defp check_export!({module, name, arity}, modules, file) do
    exported? =
      case modules do
        %{^module => info} ->
          Enum.any?(info.definitions, &match?({{^name, ^arity}, :def, _, _}, &1))

        _ ->
          Code.ensure_loaded?(module) and function_exported?(module, name, arity)
      end

    unless exported?,
      do:
        raise(CompileError,
          file: file,
          description: "undefined action target #{Exception.format_mfa(module, name, arity)}"
        )
  end

  # Calls made while evaluating a module body disappear from the compiled
  # function definitions. Keep those references for the build-time check.
  @doc false
  def trace({kind, meta, target, name, arity}, %{function: nil, module: caller} = env)
      when kind in [:remote_function, :imported_function] and is_atom(caller) and
             not is_nil(caller) and caller != target do
    unless meta[:domain_action_ref] do
      key = {__MODULE__, caller}
      calls = Process.get(key, %{})
      Process.put(key, Map.put_new(calls, {target, name, arity}, meta[:line] || env.line))
    end

    :ok
  end

  def trace({:on_module, _, _}, env) do
    calls = Process.delete({__MODULE__, env.module}) || %{}
    path = calls_path(env.file)
    File.mkdir_p!(Path.dirname(path))

    # A framework can emit additional BEAMs for this source using Module.create/3
    # without inheriting its tracers. Keep one receipt for the compilation unit.
    :global.trans({{__MODULE__, path}, self()}, fn ->
      source_calls =
        case File.read(path) do
          {:ok, bytes} -> :erlang.binary_to_term(bytes)
          {:error, :enoent} -> %{}
          {:error, reason} -> raise File.Error, reason: reason, action: "read", path: path
        end

      updated = Map.put(source_calls, env.module, calls)
      temporary = path <> ".tmp"
      File.write!(temporary, :erlang.term_to_binary(updated, [:compressed]))
      File.rename!(temporary, path)
    end)

    :ok
  end

  def trace(_, _), do: :ok

  defp calls_path(source) do
    key = :crypto.hash(:sha256, Path.expand(source)) |> Base.encode16(case: :lower)
    Path.join([Mix.Project.manifest_path(), "domain_contract", key])
  end

  defp read_module(path) do
    with {:ok, {module, [debug_info: {:debug_info_v1, backend, data}]}} <-
           :beam_lib.chunks(String.to_charlist(path), [:debug_info]),
         {:ok, info} <- backend.debug_info(:elixir_v1, module, data, []) do
      {module, info}
    else
      _ -> Mix.raise("domain action checks require Elixir debug info in #{path}")
    end
  end

  defp check_module(module, info, targets, components) do
    path = calls_path(info.file)
    source_calls = path |> File.read!() |> :erlang.binary_to_term()
    body_calls = Map.get(source_calls, module, %{})

    live_view? = Phoenix.LiveView in Keyword.get_values(info.attributes, :behaviour)
    attached = Keyword.get_values(info.attributes, :domain_html_hooks) |> Map.new()

    for {target, line} <- body_calls do
      check_call!(module, target, [], info.file, line, targets)
    end

    for {{name, arity}, kind, meta, clauses} <- info.definitions do
      if info.attributes[:domain_implementation] == true and kind in [:def, :defmacro] and
           (kind == :defmacro or not MapSet.member?(targets, {module, name, arity})) do
        raise CompileError,
          file: info.file,
          line: meta[:line],
          description: "undeclared public function #{Exception.format_mfa(module, name, arity)}"
      end

      check = fn {to, fun, arity} = target, position ->
        if live_view? and {fun, arity} in [html: 1, on_mount: 4] and
             match?(%{hooked?: true}, components[to]) and
             not Map.has_key?(attached, to) do
          raise CompileError,
            file: info.file,
            line: position[:line] || meta[:line],
            description: "declare attach_html for #{inspect(to)} in #{inspect(module)}"
        end

        check_call!(module, target, position, info.file, meta[:line], targets)
      end

      for {_, args, guards, body} <- clauses do
        Macro.prewalk([args, guards, body], fn
          {:&, position, [{:/, _, [{{:., _, [to, fun]}, _, []}, n]}]} when is_atom(to) ->
            check.({to, fun, n}, position)
            # Its nested AST describes the capture, not another zero-arity call.
            nil

          {{:., _, [mod, capture]}, position, [to, fun, arity]} = node
          when {mod, capture} in [{Function, :capture}, {:erlang, :make_fun}] and
                 is_atom(to) and is_atom(fun) and is_integer(arity) ->
            check.({to, fun, arity}, position)
            node

          {{:., _, [:erlang, :apply]}, position, [to, fun, arguments]} = node
          when is_atom(to) and is_atom(fun) and is_list(arguments) ->
            check.({to, fun, length(arguments)}, position)

            node

          {{:., _, [Phoenix.LiveView, send_update]}, position, arguments} = node
          when send_update in [:send_update, :send_update_after] ->
            recipient = Enum.at(arguments, if(send_update == :send_update, do: -2, else: -3))

            if match?(%{kind: :live}, components[recipient]) and
                 position[:domain_action_ref] != true do
              raise CompileError,
                file: info.file,
                line: position[:line] || meta[:line],
                description: "use a declared command to update #{inspect(recipient)}"
            end

            node

          {{:., _, [Phoenix.LiveView, :attach_hook]}, position, _} = node ->
            if Map.has_key?(components, module) and position[:domain_action_ref] != true do
              raise CompileError,
                file: info.file,
                line: position[:line] || meta[:line],
                description:
                  "declare transitions instead of attaching a hook in #{inspect(module)}"
            end

            node

          {{:., _, [to, fun]}, position, arguments} = node
          when is_atom(to) and is_list(arguments) ->
            check.({to, fun, length(arguments)}, position)

            node

          node ->
            node
        end)
      end
    end
  end

  defp check_call!(caller, {to, _, _} = target, meta, file, default_line, targets) do
    if caller != to and meta[:domain_action_ref] != true and MapSet.member?(targets, target) do
      {module, name, arity} = target

      raise CompileError,
        file: file,
        line: meta[:line] || default_line,
        description:
          "call to #{Exception.format_mfa(module, name, arity)} from #{inspect(caller)} bypasses its domain declaration"
    end
  end
end
