defmodule Mix.Tasks.Domain.Export do
  @shortdoc "Exports compiled owner declarations or checks their saved bundle"
  @moduledoc """
  Reads the application's compiled BEAM attributes without starting providers.
  `--check` compares the complete bundle with priv/domain_contracts.json, or
  with the file selected by `--output`. `--no-compile` uses existing artifacts.
  Run in an owning application to regenerate its bundle with `--output`.
  """
  use Boundary, classify_to: DomainContract
  use Mix.Task

  @recursive true
  @impl true
  def run(args) do
    {options, [], []} =
      OptionParser.parse(args, strict: [output: :string, check: :boolean, no_compile: :boolean])

    unless options[:no_compile], do: Mix.Task.run("compile", ["--warnings-as-errors"])
    Mix.Project.with_build_lock(fn -> export(options) end)
  end

  defp export(options) do
    app = Mix.Project.config()[:app]
    ebin = Mix.Project.compile_path()

    {:ok, [{:application, ^app, properties}]} =
      :file.consult(to_charlist(Path.join(ebin, "#{app}.app")))

    bundle =
      properties
      |> Keyword.fetch!(:modules)
      |> Enum.sort()
      |> Enum.flat_map(&read_owner(ebin, &1))
      |> DomainContract.Schemas.bundle()

    cond do
      options[:check] ->
        path = options[:output] || "priv/domain_contracts.json"

        unless File.regular?(path) and Jason.decode!(File.read!(path)) == bundle do
          Mix.raise(
            "#{app}: stale domain export #{path}; run mix domain.export --output #{path} in the owning application"
          )
        end

      options[:output] ->
        File.write!(options[:output], DomainContract.Info.encode(bundle) <> "\n")

      true ->
        Mix.shell().info(DomainContract.Info.encode(bundle))
    end
  end

  defp read_owner(ebin, module) do
    bytes = File.read!(Path.join(ebin, "#{module}.beam"))

    case DomainContract.Artifact.from_beam(bytes) do
      {:ok, artifact} ->
        # Test support owners are isolated fixtures, outside the shipped application.
        {:ok, {^module, chunks}} = :beam_lib.chunks(bytes, [:compile_info])
        source = to_string(chunks[:compile_info][:source])
        if String.starts_with?(source, Path.expand("test/") <> "/"), do: [], else: [artifact]

      {:error, :not_contract} ->
        []

      error ->
        Mix.raise("invalid compiled contract: #{inspect({module, error})}")
    end
  end
end
