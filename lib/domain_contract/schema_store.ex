defmodule DomainContract.SchemaStore do
  @moduledoc "Immutable runtime schemas owned by current installations and prepared metadata."
  use GenServer

  def start_link(options) do
    case Process.whereis(__MODULE__) do
      nil ->
        GenServer.start_link(__MODULE__, options, name: __MODULE__)

      pid ->
        Process.link(pid)
        {:ok, pid}
    end
  end

  def retain(holder, schemas) when is_map(schemas),
    do: call({:retain, holder, schemas, :union}, :infinity)

  @doc "Retains an ordinary OTP application's compiled schemas for its owner's lifetime."
  def retain_application(holder, application) do
    schemas =
      application
      |> Application.spec(:modules)
      |> Enum.flat_map(fn module ->
        case DomainContract.Artifact.from_beam(File.read!(:code.which(module))) do
          {:ok, artifact} ->
            [artifact]

          {:error, :not_contract} ->
            []

          error ->
            raise ArgumentError,
                  "invalid installed contract #{inspect(module)}: #{inspect(error)}"
        end
      end)
      |> DomainContract.Schemas.index()

    retain(holder, schemas)
  end

  def replace(holder, schemas) when is_map(schemas),
    do: call({:retain, holder, schemas, :replace}, :infinity)

  @doc "Pins an already checked installation by identity without copying or rechecking definitions."
  def replace_ids(holder, ids), do: call({:replace_ids, holder, MapSet.new(ids)})

  def release(holder), do: call({:release, holder})
  def stats, do: call(:stats)

  def fetch(id) when is_binary(id), do: decode(record(id))

  defp record(id), do: :persistent_term.get({__MODULE__, id}, :missing)

  defp decode(:missing), do: {:error, {:invalid_contract, :expired_context}}
  defp decode({_module, _names, bytes}), do: {:ok, :erlang.binary_to_term(bytes)}
  defp decode(schema) when is_map(schema), do: {:ok, schema}

  def fetch!(id) when is_binary(id) do
    case fetch(id) do
      {:ok, schema} -> schema
      {:error, _reason} -> raise ArgumentError, "unavailable contract schema #{id}"
    end
  end

  def names(id, section), do: stored_names(record(id), section)

  @doc "Resolves a legacy grant by the caller's exact requirement, independently of the installed provider."
  def original_operations(id) do
    case names(id, "operations") do
      {:ok, _} = result -> result
      _ -> call({:original_operations, id})
    end
  end

  defp stored_names(:missing, _), do: {:error, {:invalid_contract, :expired_context}}
  defp stored_names({_module, names, _bytes}, section), do: {:ok, Map.fetch!(names, section)}
  defp stored_names(schema, section) when is_map(schema), do: {:ok, member_names(schema, section)}

  defp member_names(schema, section), do: Enum.map(schema[section] || [], & &1["name"])

  def available?(id), do: :persistent_term.get({__MODULE__, id}, :missing) != :missing

  def approved?(required, offered) when required == offered, do: true

  def approved?(required, offered),
    do: :persistent_term.get({__MODULE__, :link, required, offered}, false) != false

  @doc "Reads the original operation grant admitted for this provider generation."
  def admitted_operations(required, offered) do
    with {:ok, stored} <- admitted_record(required, offered),
         do: stored_names(stored, "operations")
  end

  @doc "Reads the admitted transport contract, including the caller's original value constraints."
  def admitted_schema(required, offered) do
    with {:ok, stored} <- admitted_record(required, offered), do: decode(stored)
  end

  defp admitted_record(revision, revision), do: {:ok, record(revision)}

  defp admitted_record(required, offered) do
    case :persistent_term.get({__MODULE__, :link, required, offered}, false) do
      true ->
        {:ok, record(required)}

      false ->
        if available?(required),
          do: {:error, {:invalid_contract, :provider_mismatch}},
          else: {:error, {:invalid_contract, :expired_context}}

      stored ->
        {:ok, stored}
    end
  end

  def approve(required, offered) do
    if approved?(required, offered) do
      :ok
    else
      with {:ok, provider} <- fetch(offered),
           {:ok, expected} <- fetch(required),
           :ok <- DomainContract.Compatibility.satisfies(provider, expected),
           do: call({:approve, required, offered})
    end
  end

  defp call(message, timeout \\ 5_000) do
    # Compilation and offline BEAM tooling also create bindings without starting applications.
    case Process.whereis(__MODULE__) do
      nil ->
        case GenServer.start(__MODULE__, [], name: __MODULE__) do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

      _ ->
        :ok
    end

    GenServer.call(__MODULE__, message, timeout)
  end

  @impl true
  def init(_),
    do:
      {:ok,
       %{
         holders: %{},
         monitors: %{},
         ids: MapSet.new(),
         links: MapSet.new(),
         legacy_operations: %{}
       }}

  @impl true
  def handle_call({:original_operations, id}, _from, state) do
    state = migrate_grants(state)

    result =
      case Map.fetch(state.legacy_operations, id) do
        {:ok, names} -> {:ok, names}
        :error -> retired_operations(id, state.links)
      end

    {:reply, result, state}
  end

  def handle_call({:approve, required, offered}, _from, state) do
    if MapSet.member?(state.ids, required) and MapSet.member?(state.ids, offered) do
      :persistent_term.put({__MODULE__, :link, required, offered}, record(required))
      {:reply, :ok, %{state | links: MapSet.put(state.links, {required, offered})}}
    else
      {:reply, {:error, {:invalid_contract, :expired_context}}, state}
    end
  end

  def handle_call({:retain, holder, schemas, mode}, _from, state) do
    fresh =
      Map.filter(schemas, fn {id, schema} ->
        case :persistent_term.get({__MODULE__, id}, :missing) do
          :missing ->
            true

          ^schema ->
            true

          {_owner, _names, bytes} ->
            if :erlang.binary_to_term(bytes) != schema,
              do: raise(ArgumentError, "conflicting runtime schema #{id}")

            false

          _ ->
            raise ArgumentError, "conflicting runtime schema #{id}"
        end
      end)

    Enum.each(fresh, fn {id, schema} ->
      names = Map.new(~w(operations commands notifications), &{&1, member_names(schema, &1)})

      :persistent_term.put(
        {__MODULE__, id},
        {schema["module"], names, :erlang.term_to_binary(schema, [:compressed])}
      )
    end)

    state = prepare_links(state, fresh, schemas)
    hold(state, holder, MapSet.new(Map.keys(schemas)), mode)
  end

  def handle_call({:replace_ids, holder, ids}, _from, state) do
    if MapSet.subset?(ids, state.ids),
      do: hold(state, holder, ids, :replace),
      else: {:reply, {:error, {:invalid_contract, :expired_context}}, state}
  end

  def handle_call({:release, holder}, _from, state) do
    holders = Map.delete(state.holders, holder)
    pid = if is_tuple(holder), do: elem(holder, 0), else: holder

    monitors =
      if Enum.any?(Map.keys(holders), fn retained ->
           retained == pid or (is_tuple(retained) and elem(retained, 0) == pid)
         end) do
        state.monitors
      else
        {monitor, monitors} = Map.pop(state.monitors, pid)
        if monitor, do: Process.demonitor(monitor, [:flush])
        monitors
      end

    {:reply, :ok,
     collect(%{
       state
       | holders: holders,
         monitors: monitors
     })}
  end

  def handle_call(:stats, _from, state),
    do: {:reply, %{definitions: MapSet.size(state.ids), holders: map_size(state.holders)}, state}

  @impl true
  def handle_info({:DOWN, monitor, :process, pid, _}, state) do
    case state.monitors[pid] do
      ^monitor ->
        holders =
          Map.reject(state.holders, fn {holder, _} ->
            holder == pid or (is_tuple(holder) and elem(holder, 0) == pid)
          end)

        {:noreply,
         collect(%{
           state
           | holders: holders,
             monitors: Map.delete(state.monitors, pid)
         })}

      _ ->
        {:noreply, state}
    end
  end

  # Check only pairs involving a newly registered revision of the same owner.
  # Invocation then needs just the admitted pair and its operation names.
  defp prepare_links(state, fresh, _schemas) when map_size(fresh) == 0, do: state

  defp prepare_links(state, fresh, schemas) do
    owners = MapSet.new(fresh, fn {_id, schema} -> schema["module"] end)

    relevant =
      for id <- MapSet.union(state.ids, MapSet.new(Map.keys(fresh))),
          owner = registered_owner(id),
          MapSet.member?(owners, owner),
          into: %{},
          do: {id, Map.get_lazy(schemas, id, fn -> fetch!(id) end)}

    by_owner = Enum.group_by(relevant, fn {_, schema} -> schema["module"] end)

    pairs =
      for {id, schema} <- fresh,
          {other, _} <- by_owner[schema["module"]],
          id != other,
          pair <- [{id, other}, {other, id}],
          into: MapSet.new(),
          do: pair

    links =
      Enum.reduce(pairs, state.links, fn {required, offered} = pair, links ->
        if DomainContract.Compatibility.satisfies(relevant[offered], relevant[required]) == :ok do
          :persistent_term.put({__MODULE__, :link, required, offered}, record(required))

          MapSet.put(links, pair)
        else
          links
        end
      end)

    %{state | links: links}
  end

  defp registered_owner(id) do
    case :persistent_term.get({__MODULE__, id}) do
      {owner, _operations, _bytes} -> owner
      schema -> schema["module"]
    end
  end

  defp hold(state, holder, ids, mode) do
    ids =
      if mode == :union,
        do: MapSet.union(Map.get(state.holders, holder, MapSet.new()), ids),
        else: ids

    pid = if is_tuple(holder), do: elem(holder, 0), else: holder

    monitors =
      if is_pid(pid) and not Map.has_key?(state.monitors, pid),
        do: Map.put(state.monitors, pid, Process.monitor(pid)),
        else: state.monitors

    state = %{
      state
      | holders: Map.put(state.holders, holder, ids),
        monitors: monitors,
        ids: MapSet.union(state.ids, ids)
    }

    {:reply, :ok, collect(state), :hibernate}
  end

  defp collect(state) do
    state = migrate_grants(state)
    used = state.holders |> Map.values() |> Enum.reduce(MapSet.new(), &MapSet.union/2)

    {retained, expired} =
      Enum.split_with(state.links, fn {_required, offered} ->
        MapSet.member?(used, offered)
      end)

    # On the first hot upgrade the running VM can still have boolean links.
    # Preserve their operation grants before collecting the retired definition.
    for {required, offered} <- retained,
        not MapSet.member?(used, required),
        MapSet.member?(state.ids, required),
        key = {__MODULE__, :link, required, offered},
        :persistent_term.get(key) == true do
      :persistent_term.put(key, record(required))
    end

    Enum.each(MapSet.difference(state.ids, used), &:persistent_term.erase({__MODULE__, &1}))

    Enum.each(expired, fn {required, offered} ->
      :persistent_term.erase({__MODULE__, :link, required, offered})
    end)

    %{state | ids: used, links: MapSet.new(retained)}
  end

  # A running pre-upgrade VM has contexts containing only schema IDs. Preserve
  # their small operation lists once, before retiring its original schemas.
  defp migrate_grants(%{legacy_operations: _} = state), do: state

  defp migrate_grants(state) do
    installed =
      Map.new(state.ids, fn id ->
        {:ok, names} = names(id, "operations")
        {id, names}
      end)

    operations =
      Enum.reduce(state.links, installed, fn {id, offered}, grants ->
        case :persistent_term.get({__MODULE__, :link, id, offered}, false) do
          {_module, sections, _bytes} -> Map.put_new(grants, id, sections["operations"])
          _ -> grants
        end
      end)

    Map.put(state, :legacy_operations, operations)
  end

  defp retired_operations(id, links) do
    Enum.find_value(links, {:error, {:invalid_contract, :expired_context}}, fn
      {^id, offered} ->
        case :persistent_term.get({__MODULE__, :link, id, offered}, false) do
          {_module, sections, _bytes} -> {:ok, sections["operations"]}
          _ -> nil
        end

      _ ->
        nil
    end)
  end
end
